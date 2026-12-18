import 'dart:async';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/core/services/external_app_resolver.dart';
import 'package:mechanix_browser/core/services/favicon_fetcher.dart';
import 'package:mechanix_browser/core/utils/app_logger.dart';
import 'package:mechanix_browser/core/utils/constants.dart';
import 'package:mechanix_browser/core/utils/helpers.dart';
import 'package:mechanix_browser/features/browser/bloc/download/browser_download.dart';
import 'package:mechanix_browser/features/browser/bloc/download/download_bloc.dart';
import 'package:mechanix_browser/features/browser/bloc/permission/permission_bloc.dart';
import 'package:mechanix_browser/features/browser/bloc/search_engine/search_engine_cubit.dart';
import 'package:mechanix_browser/features/browser/data/models/bookmark.dart';
import 'package:mechanix_browser/features/browser/data/models/browser_error_info.dart';
import 'package:mechanix_browser/features/browser/data/models/browser_history.dart';
import 'package:mechanix_browser/features/browser/data/models/browser_tab.dart';
import 'package:mechanix_browser/features/browser/data/models/page_transition.dart';
import 'package:mechanix_browser/features/browser/data/models/tab_entity.dart';
import 'package:mechanix_browser/features/browser/data/repositories/bookmark_repository.dart';
import 'package:mechanix_browser/features/browser/data/repositories/favicon_repository.dart';
import 'package:mechanix_browser/features/browser/data/repositories/history_repository.dart';
import 'package:mechanix_browser/features/browser/data/repositories/history_repository_impl.dart';
import 'package:mechanix_browser/features/browser/data/repositories/tab_repository.dart';
import 'package:mechanix_browser/features/browser/data/search/search_engine.dart';
import 'package:webview_cef/webview_cef.dart';

part 'browser_event.dart';
part 'browser_state.dart';

class BrowserBloc extends Bloc<BrowserEvent, BrowserState> {
  final DownloadBloc? downloadBloc;

  /// Receives camera/mic/location/... requests from every tab's webview.
  final PermissionBloc? permissionBloc;

  /// The default search engine; Google when not given.
  final SearchEngineCubit? searchEngineCubit;

  /// Finds apps for the `intent:` links pages send.
  final ExternalAppResolver appResolver;

  /// Repository managing local browser history persistency.
  HistoryRepository? _historyRepository;

  /// How the next URL change in a tab was started, set when the user starts a
  /// navigation (typed URL, bookmark, reload, back/forward). A URL change
  /// without one is a link click or a redirect.
  final _pendingTransitions = <String, PageTransition>{};

  /// The URLs each tab's current user navigation was asked to load (as
  /// typed or saved, and fixed up), before any redirects. Like Chromium, a
  /// page's icon is also stored for them, so a favorite saved as
  /// `google.com` shows the icon of `https://www.google.com/`.
  final _navigationStarts = <String, List<String>>{};

  /// The last history visit recorded in each tab.
  final _lastVisits = <String, _TabVisit>{};

  /// A URL change this soon after the previous one in the same tab, not
  /// started by the user, is treated as a redirect.
  static const _redirectWindow = Duration(milliseconds: 1500);

  /// Guards against slower, older search results replacing newer ones.
  int _searchGeneration = 0;

  /// Repository managing local bookmarks persistency.
  BookmarkRepository? _bookmarkRepository;

  /// Repository managing local tabs persistency.
  TabRepository? _tabRepository;

  /// Site icons of visited and bookmarked pages.
  FaviconRepository? _faviconRepository;

  /// Fetches the icons normal tabs report into [_faviconRepository].
  FaviconFetcher? _faviconFetcher;

  /// The newest tab list not yet handed to [_tabRepository], and the write in
  /// progress, if any. See [_persistTabs].
  List<TabEntity>? _pendingTabsSnapshot;
  Future<void>? _tabsWrite;

  /// Local incremental counter for unique tab ID generation.
  int _tabIdCounter = 0;

  Timer? _hideTimer;
  bool _isInteracting = false;

  /// Tabs whose page currently allows pull-to-refresh, as reported by the
  /// page script for the touch in progress. Read at gesture time, so it is a
  /// plain set rather than state (no rebuilds on every touch).
  final Set<String> _pullToRefreshTabs = {};

  /// Whether a downward pull on [tabId]'s page may refresh it.
  bool canPullToRefresh(String tabId) => _pullToRefreshTabs.contains(tabId);

  /// webview_cef's JS channels deliver the page's value JSON-encoded, so
  /// `ScrollChannel('atTop')` arrives as `"atTop"`. Returns the plain string.
  static String _channelMessage(String raw) {
    try {
      final value = jsonDecode(raw);
      if (value is String) return value;
    } on FormatException {
      // Not JSON: use it as is.
    }
    return raw;
  }

  static const Duration bottomBarAutoHideDuration =
      AppConstants.bottomBarAutoHideDuration;

  /// Hides the bottom bar after [bottomBarAutoHideDuration], unless the user
  /// is interacting with it. The home page always keeps it.
  void _scheduleAutoHideTimer() {
    _cancelAutoHideTimer();
    if (_isInteracting || _onHomePage) return;
    _hideTimer = Timer(bottomBarAutoHideDuration, () {
      if (_onHomePage) return;
      add(const BrowserBottomBarVisibilityChanged(false));
    });
  }

  bool get _onHomePage => state.activeTab?.isHomePage ?? false;

  void _cancelAutoHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = null;
  }

  /// Gets the [WebViewController] associated with the active tab.
  WebViewController get controller {
    final tab = state.activeTab;
    if (tab != null) return tab.controller;
    throw StateError("No active tab controller available.");
  }

  /// Initializes a new instance of [BrowserBloc] and registers the event handlers.
  BrowserBloc({
    this.downloadBloc,
    this.permissionBloc,
    this.searchEngineCubit,
    this.appResolver = const NoExternalAppResolver(),
    this._historyRepository,
    this._tabRepository,
    this._bookmarkRepository,
    this._faviconRepository,
  }) : super(BrowserState.initial()) {
    on<BrowserInitialized>(_onInitialized);
    on<BrowserUrlLoadRequested>(_onUrlLoadRequested);
    on<BrowserGoBackRequested>(_onGoBack);
    on<BrowserGoForwardRequested>(_onGoForward);
    on<BrowserReloadRequested>(_onReload);
    on<BrowserDesktopSiteToggled>(_onDesktopSiteToggled);
    on<BrowserGoHomeRequested>(_onGoHome);
    on<BrowserUrlChanged>(_onUrlChanged);
    on<BrowserTitleChanged>(_onTitleChanged);
    on<BrowserSearchQueryChanged>(_onSearchQueryChanged);
    on<BrowserHistoryItemDeleted>(_onHistoryItemDeleted);
    on<BrowserNewTabRequested>(_onNewTabRequested);
    on<BrowserCloseTabRequested>(_onCloseTab);
    on<BrowserSwitchTabRequested>(_onSwitchTab);
    on<BrowserCloseAllTabsRequested>(_onCloseAllTabs);
    on<BrowserLoadStarted>(_onLoadStarted);
    on<BrowserLoadEnded>(_onLoadEnded);
    on<BrowserBookmarkAdded>(_onBookmarkAdded);
    on<BrowserBookmarkRemoved>(_onBookmarkRemoved);
    on<BrowserBookmarkToggled>(_onBookmarkToggled);
    on<BrowserDevToolsRequested>(_onDevTools);
    on<BrowserHistoryClearRequested>(_onHistoryClearRequested);
    on<BrowserModeChanged>(_onBrowserModeChanged);
    on<BrowserTabSwitcherOpened>(_onTabSwitcherOpened);
    on<BrowserTabSwitcherModeToggled>(_onTabSwitcherModeToggled);
    on<BrowserBottomBarVisibilityChanged>(_onBottomBarVisibilityChanged);
    on<BrowserWasHiddenRequested>(_onWasHidden);
    on<BrowserLoadErrorOccurred>(_onLoadErrorOccurred);
    on<BrowserIntentNavigated>(_onIntentNavigated);
    on<BrowserAppPromptDecided>(_onAppPromptDecided);
  }

  /// Tabs showing a page loaded as an intent's web fallback, until the user
  /// starts another navigation in them. Like Chrome, an intent such a page
  /// fires on its own is not followed: Google Maps' fallback page carries the
  /// same app redirect, which would bounce the tab between page and intent.
  final _intentFallbackTabs = <String>{};

  /// Like Chrome on Android: an installed app is offered only when a tap
  /// started the navigation (pages also redirect to intents on load);
  /// otherwise, or with no app, the tab continues on the web.
  Future<void> _onIntentNavigated(
    BrowserIntentNavigated event,
    Emitter<BrowserState> emit,
  ) async {
    final request = event.request;
    AppLogger.i('Intent navigation: $request');
    if (!request.userGesture && _intentFallbackTabs.contains(event.tabId)) {
      return;
    }
    if (request.userGesture) {
      final app = await appResolver.find(request);
      if (app != null) {
        emit(
          state.copyWith(
            appPrompt: AppPrompt(
              tabId: event.tabId,
              controller: event.controller,
              request: request,
              app: app,
            ),
          ),
        );
        return;
      }
    }
    await _continueIntentOnWeb(event.tabId, event.controller, request);
  }

  Future<void> _onAppPromptDecided(
    BrowserAppPromptDecided event,
    Emitter<BrowserState> emit,
  ) async {
    final prompt = state.appPrompt;
    if (prompt == null) return;
    emit(state.copyWith(clearAppPrompt: true));
    if (event.openApp && await appResolver.open(prompt.app, prompt.request)) {
      return;
    }
    await _continueIntentOnWeb(prompt.tabId, prompt.controller, prompt.request);
  }

  /// Loads the intent's web page. With none, the tab stays where it is.
  Future<void> _continueIntentOnWeb(
    String tabId,
    WebViewController controller,
    WebviewIntentRequest request,
  ) async {
    if (request.fallbackUrl.isEmpty || !controller.value) return;
    _intentFallbackTabs.add(tabId);
    await controller.loadUrl(request.fallbackUrl);
  }

  /// Ids of tabs whose browser is being created.
  final _startingBrowsers = <String>{};

  /// Creates the browser of tab [tabId] on [url], then shows it if the tab
  /// is active by then.
  Future<void> _startBrowser(
    String tabId,
    WebViewController controller,
    String url, {
    required bool isPrivate,
  }) async {
    _startingBrowsers.add(tabId);
    try {
      await controller.initialize(url, isPrivate: isPrivate);
    } catch (e, stackTrace) {
      AppLogger.e('Error creating browser', error: e, stack: stackTrace);
    } finally {
      _startingBrowsers.remove(tabId);
    }
    final activeTab = state.activeTab;
    if (activeTab != null && activeTab.id == tabId) {
      await _activateBrowser(activeTab);
    }
  }

  /// Opens [url] in [tab], creating its browser first if it has none yet.
  Future<void> _navigate(BrowserTab tab, String url) async {
    final controller = tab.controller;
    if (controller.value) {
      await controller.loadUrl(url);
    } else if (_startingBrowsers.contains(tab.id)) {
      // Still being created on an earlier URL: go to this one once it exists.
      await controller.ready;
      if (controller.value) await controller.loadUrl(url);
    } else {
      await _startBrowser(tab.id, controller, url, isPrivate: tab.isPrivate);
    }
  }

  /// Focuses and shows the browser of [tab], which has just become the active
  /// tab. A tab with a page but no browser yet (restored, not opened since
  /// start-up) gets one; a tab on the home page keeps having none.
  Future<void> _activateBrowser(BrowserTab tab) async {
    final controller = tab.controller;
    if (controller.value) {
      if (state.activeTab?.id != tab.id) return;
      await controller.setClientFocus(true);
      await controller.wasHidden(false);
    } else if (!tab.isHomePage &&
        tab.currentUrl.isNotEmpty &&
        !_startingBrowsers.contains(tab.id)) {
      // _startBrowser activates it once created.
      unawaited(
        _startBrowser(
          tab.id,
          controller,
          tab.currentUrl,
          isPrivate: tab.isPrivate,
        ),
      );
    }
  }

  /// Creates a new tab instance with the specified [initialUrl].
  /// Sets up Javascript inject user scripts, instantiates a new CEF webview controller,
  /// attaches event listeners, and initializes the loading of the URL.
  BrowserTab _createNewTab(
    String initialUrl, {
    bool isPrivate = false,
    String? id,
    bool load = true,
  }) {
    final injectUserScripts = InjectUserScripts();
    injectUserScripts.add(
      UserScript(
        "console.log('injectScript_in_LoadStart')",
        ScriptInjectTime.LOAD_START,
      ),
    );
    injectUserScripts.add(
      UserScript(
        "console.log('injectScript_in_LoadEnd')",
        ScriptInjectTime.LOAD_END,
      ),
    );

    final controller = WebviewManager().createWebView(
      loading: const Align(
        alignment: Alignment.topCenter,
        child: CircularProgressIndicator(),
      ),
      injectUserScripts: injectUserScripts,
    );

    final tabId =
        id ?? 'tab_${DateTime.now().millisecondsSinceEpoch}_${_tabIdCounter++}';
    final listener = _createEventListenerForTab(
      tabId,
      controller,
      isPrivate: isPrivate,
    );
    controller.setWebviewListener(listener);
    // A tab on the home page gets its browser only when it first navigates
    // (see _navigate): the home page is drawn by Flutter, and a browser per
    // new tab costs memory and start-up time for a page nobody sees.
    if (load && initialUrl != AppConstants.homepageUrl) {
      unawaited(
        _startBrowser(tabId, controller, initialUrl, isPrivate: isPrivate),
      );
    }

    return BrowserTab(
      id: tabId,
      controller: controller,
      currentUrl: initialUrl == AppConstants.homepageUrl ? '' : initialUrl,
      title: '',
      isHomePage: initialUrl == AppConstants.homepageUrl,
      isLoading: false,
      isPrivate: isPrivate,
    );
  }

  /// Creates and configures a [WebviewEventsListener] for the specified tab ID.
  /// Sets up javascript communication channels and propagates load states, title, and url events to the bloc.
  WebviewEventsListener _createEventListenerForTab(
    String tabId,
    WebViewController controller, {
    bool isPrivate = false,
  }) {
    // Defined once per tab, registered on URL change and again at load end
    // (see onLoadEnd).
    final Set<JavascriptChannel> jsChannels = {
      JavascriptChannel(
        name: 'Print',
        onMessageReceived: (JavascriptMessage message) {
          AppLogger.i(message.message);
          controller.sendJavaScriptChannelCallBack(
            false,
            "{'code':'200','message':'print succeed!'}",
            message.callbackId,
            message.frameId,
          );
        },
      ),
      JavascriptChannel(
        name: 'ScrollChannel',
        onMessageReceived: (JavascriptMessage message) {
          final msg = _channelMessage(message.message);
          switch (msg) {
            case 'atTop':
              add(const BrowserBottomBarVisibilityChanged(true));
            case 'pull:on':
              _pullToRefreshTabs.add(tabId);
            case 'pull:off':
              _pullToRefreshTabs.remove(tabId);
          }
        },
      ),
    };

    return WebviewEventsListener(
      onPermissionRequest: (c, request) {
        permissionBloc?.add(
          PermissionRequested(
            tabId: tabId,
            controller: c,
            request: request,
            isPrivate: isPrivate,
          ),
        );
      },
      onIntentNavigation: (c, request) {
        add(
          BrowserIntentNavigated(tabId: tabId, controller: c, request: request),
        );
      },
      onPermissionDismissed: (c, requestId, isMedia) {
        permissionBloc?.add(
          PermissionDismissed(
            controller: c,
            requestId: requestId,
            isMedia: isMedia,
          ),
        );
      },
      onTitleChanged: (t) {
        add(BrowserTitleChanged(tabId: tabId, title: t));
      },
      onFaviconUrlChanged: (iconUrls) {
        // Like history, private tabs leave no icons behind.
        if (!isPrivate) _fetchFavicon(tabId, controller, iconUrls);
      },
      onUrlChanged: (url) {
        add(BrowserUrlChanged(tabId: tabId, url: url));
        controller.setJavaScriptChannels(jsChannels);
        controller.executeJavaScript("function abc(e){return 'abc:'+ e}");
        controller
            .evaluateJavascript("abc('test')")
            .then((value) => AppLogger.i(value));
      },
      onLoadStart: (c, url) {
        AppLogger.i("onLoadStart => $url");
        _pullToRefreshTabs.remove(tabId);
        add(BrowserLoadStarted(tabId: tabId));
      },
      onLoadError: (c, errorCode, errorText, failedUrl, isMainFrame) {
        add(
          BrowserLoadErrorOccurred(
            tabId: tabId,
            errorCode: errorCode,
            errorText: errorText,
            failedUrl: failedUrl,
            isMainFrame: isMainFrame,
          ),
        );
      },
      onLoadEnd: (c, url) {
        add(BrowserLoadEnded(tabId: tabId));

        // Registering the channels on URL change can run before the new
        // page's JS context exists, leaving ScrollChannel undefined. Register
        // again now; CEF runs this before the script below.
        c.setJavaScriptChannels(jsChannels);
        c.executeJavaScript('''
          (function() {
            // onLoadEnd fires per frame load; add the listeners only once.
            if (window.__mxScrollScript) return;
            window.__mxScrollScript = true;
            // Never let a missing channel abort the script.
            function post(m) {
              if (typeof ScrollChannel === 'function') ScrollChannel(m);
            }

            let lastScrollY = window.scrollY;
            let atTop = lastScrollY === 0;

            if (atTop) {
              post('atTop');
            }

            window.addEventListener('scroll', () => {
              const currentScrollY = window.scrollY;
              if (currentScrollY === 0 && !atTop) {
                atTop = true;
                post('atTop');
              } else if (currentScrollY > 0 && atTop) {
                atTop = false;
                post('leftTop');
              }
            }, {passive: true});

            // Pull-to-refresh: decide once per touch whether a downward pull
            // may refresh, and tell the browser only when that changes.
            let canPull = false;
            function setPull(value) {
              if (value === canPull) return;
              canPull = value;
              post(value ? 'pull:on' : 'pull:off');
            }
            function blocksPull(el) {
              const root = document.scrollingElement || document.documentElement;
              if (root.scrollTop > 0) return true;
              const rootStyle = getComputedStyle(root).overscrollBehaviorY;
              if (rootStyle === 'none' || rootStyle === 'contain') return true;
              for (; el && el !== root && el.nodeType === 1; el = el.parentElement) {
                if (el.tagName === 'IFRAME') return true;
                // Only scrolled elements matter, so check scrollTop before
                // the (costlier) computed style.
                if (el.scrollTop > 0) {
                  const oy = getComputedStyle(el).overflowY;
                  if (oy === 'auto' || oy === 'scroll') return true;
                }
              }
              return false;
            }
            window.addEventListener('touchstart', (e) => {
              setPull(e.touches.length === 1 && !blocksPull(e.target));
            }, {passive: true});
            // A page that handles the drag itself (maps, its own
            // pull-to-refresh) cancels it: no refresh then.
            window.addEventListener('touchmove', (e) => {
              if (canPull && e.defaultPrevented) setPull(false);
            }, {passive: true});
          })();
        ''');
      },
      onBeforeDownload:
          (
            c,
            downloadId,
            url,
            suggestedName,
            contentDisposition,
            mimeType,
            totalBytes,
          ) {
            downloadBloc?.add(
              DownloadBeforeStarted(
                controller: c,
                downloadId: downloadId,
                url: url,
                suggestedName: suggestedName,
                contentDisposition: contentDisposition,
                mimeType: mimeType,
                totalBytes: totalBytes,
                isPrivate: isPrivate,
              ),
            );
          },
      onDownloadUpdated:
          (
            c,
            downloadId,
            url,
            fullPath,
            receivedBytes,
            totalBytes,
            currentSpeed,
            percentComplete,
            isInProgress,
            isComplete,
            isCanceled,
            isInterrupted,
            interruptReason,
          ) {
            downloadBloc?.add(
              DownloadUpdatedEvent(
                controller: c,
                downloadId: downloadId,
                url: url,
                fullPath: fullPath,
                receivedBytes: receivedBytes,
                totalBytes: totalBytes,
                currentSpeed: currentSpeed,
                percentComplete: percentComplete,
                isInProgress: isInProgress,
                isComplete: isComplete,
                isCanceled: isCanceled,
                isInterrupted: isInterrupted,
                interruptReason: interruptReason,
              ),
            );
          },
    );
  }

  /// Handler for the [BrowserInitialized] event.
  /// Asynchronously initializes database repositories (history, bookmarks)
  /// and the global CEF Webview manager instance, and sets up the first home tab.
  Future<void> _onInitialized(
    BrowserInitialized event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      _historyRepository ??= HistoryRepositoryImpl();
      _bookmarkRepository ??= BookmarkRepository();
      _tabRepository ??= TabRepository();
      _faviconRepository ??= FaviconRepository();
      _faviconFetcher ??= FaviconFetcher(_faviconRepository!);

      await WebviewManager().initialize(
        userAgent: AppConstants.defaultUserAgent,
      );

      final allSavedTabs = await _tabRepository!.getAllTabs();
      final history = await _historyRepository!.getHistory(
        limit: AppConstants.maxHistorySuggestions,
      );

      // No awaits from here to the emit below: a tab opened meanwhile (e.g.
      // a URL passed on the command line) must not be lost.
      final startupTabs = List<BrowserTab>.from(state.normalTabs);
      // Such a tab may already have been saved; restoring it as well would
      // open it twice, with the same id.
      final startupIds = {for (final tab in startupTabs) tab.id};
      final savedTabs = [
        for (final tab in allSavedTabs)
          if (!startupIds.contains(tab.tabId)) tab,
      ];
      final List<BrowserTab> tabs = [];

      int activeTabIndex = -1;

      if (savedTabs.isEmpty) {
        tabs.add(_createNewTab(AppConstants.homepageUrl));
        activeTabIndex = 0;
      } else {
        for (final tabEntity in savedTabs) {
          final tab = _createNewTab(
            tabEntity.url.isEmpty ? AppConstants.homepageUrl : tabEntity.url,
            id: tabEntity.tabId,
            load: tabEntity.isActive,
          );

          tabs.add(tab);
          if (tabEntity.isActive) {
            activeTabIndex = tabs.length - 1;
          }
        }
        if (activeTabIndex < 0) activeTabIndex = 0;
      }

      if (startupTabs.isNotEmpty) {
        tabs.addAll(startupTabs);
        activeTabIndex = tabs.length - 1;
      }

      // Ensure activeTabIndex is valid
      if (activeTabIndex < 0) activeTabIndex = 0;

      final favorites = _bookmarkRepository!.getFavorites();
      final bookmarks = _bookmarkRepository!.getBookmarks();

      emit(
        state.copyWith(
          isInitialized: true,
          normalTabs: tabs,
          activeNormalTabIndex: activeTabIndex,
          privateTabs: const [],
          activePrivateTabIndex: -1,
          mode: BrowserMode.normal,
          tabSwitcherMode: BrowserMode.normal,
          favorites: favorites,
          bookmarks: bookmarks,
          searchResults: history,
          isCurrentUrlBookmarked: false,
        ),
      );
      // Expiry writes; keep it off the startup path.
      unawaited(_expireOldHistory());
    } catch (e) {
      AppLogger.i("Webview initialization error: $e");
    }
  }

  /// Reloads bookmarks and favorites list from repository and updates the current active page bookmark status.
  void _refreshFullBookmarksAndFavorites(Emitter<BrowserState> emit) {
    if (_bookmarkRepository == null) return;

    final favorites = _bookmarkRepository!.getFavorites();
    final bookmarks = _bookmarkRepository!.getBookmarks();
    final isBookmarked =
        state.currentUrl.isNotEmpty &&
        bookmarks.any(
          (b) =>
              b.url.trim().toLowerCase() ==
              state.currentUrl.trim().toLowerCase(),
        );

    emit(
      state.copyWith(
        favorites: favorites,
        bookmarks: bookmarks,
        isCurrentUrlBookmarked: isBookmarked,
      ),
    );
  }

  /// Evaluates and updates the bookmark status indicator of the current page.
  void _updateCurrentPageBookmarkStatus(
    Emitter<BrowserState> emit, {
    String? targetUrl,
  }) {
    final currentUrl = (targetUrl ?? state.currentUrl).trim();
    if (currentUrl.isEmpty) {
      emit(state.copyWith(isCurrentUrlBookmarked: false));
      return;
    }

    final isBookmarked = state.bookmarks.any(
      (b) => b.url.trim().toLowerCase() == currentUrl.toLowerCase(),
    );

    emit(state.copyWith(isCurrentUrlBookmarked: isBookmarked));
  }

  /// Handler to add or update a bookmark entry in the repository.
  Future<void> _onBookmarkAdded(
    BrowserBookmarkAdded event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      if (_bookmarkRepository == null) return;

      final url = event.url.trim();
      final bookmark = Bookmark.create(
        // Stored as it would load: `mecha.so` as `https://mecha.so`.
        url: _fixupTypedUrl(url) ?? url,
        title: event.label != null && event.label!.isNotEmpty
            ? event.label!.trim()
            : null,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        type: event.type,
      );

      _bookmarkRepository!.addOrUpdate(bookmark);
      _refreshFullBookmarksAndFavorites(emit);
    } catch (e, stackTrace) {
      AppLogger.e("Error adding bookmark", error: e, stack: stackTrace);
    }
  }

  /// Handler to remove a bookmark by its ID from the repository.
  Future<void> _onBookmarkRemoved(
    BrowserBookmarkRemoved event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      if (_bookmarkRepository == null) return;

      _bookmarkRepository!.remove(event.id);
      _refreshFullBookmarksAndFavorites(emit);
      unawaited(_deleteUnusedFavicons());
    } catch (e, stackTrace) {
      AppLogger.e("Error removing bookmark", error: e, stack: stackTrace);
    }
  }

  /// Handler to toggle the bookmark status of the specified URL.
  Future<void> _onBookmarkToggled(
    BrowserBookmarkToggled event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      if (_bookmarkRepository == null) return;

      final url = event.url.trim();
      if (url.isEmpty) return;

      final isAlreadyBookmarked = _bookmarkRepository!.isBookmarked(url);
      if (isAlreadyBookmarked) {
        _bookmarkRepository!.removeByUrlAndType(url, BookmarkType.bookmark);
        unawaited(_deleteUnusedFavicons());
      } else {
        final bookmark = Bookmark.create(
          url: url,
          title: event.title?.trim().isNotEmpty == true
              ? event.title!.trim()
              : null,
          timestamp: DateTime.now().millisecondsSinceEpoch,
          type: BookmarkType.bookmark,
        );
        _bookmarkRepository!.addOrUpdate(bookmark);
      }

      _refreshFullBookmarksAndFavorites(emit);
    } catch (e, stackTrace) {
      AppLogger.e("Error toggling bookmark", error: e, stack: stackTrace);
    }
  }

  /// Handler to spawn a new browser tab with an optional [initialUrl].
  /// Safely unfocuses the current tab and manages tab list and active index updates.
  Future<void> _onNewTabRequested(
    BrowserNewTabRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      if (!state.isInitialized) {
        await WebviewManager().initialize(
          userAgent: AppConstants.defaultUserAgent,
        );
      }
      final oldTab = state.activeTab;
      if (oldTab != null) {
        if (oldTab.controller.value) {
          await oldTab.controller.setClientFocus(false);
          await oldTab.controller.wasHidden(true);
          await oldTab.controller.executeJavaScript(
            "document.dispatchEvent(new Event('visibilitychange'))",
          );
        }
      }

      final newTab = _createNewTab(
        event.initialUrl ?? AppConstants.homepageUrl,
        isPrivate: event.isPrivate,
      );

      final isPrivate = event.isPrivate;
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
      final updatedTabs = List<BrowserTab>.from(tabsList)..add(newTab);
      final newActiveIndex = updatedTabs.length - 1;

      _cancelAutoHideTimer();

      if (isPrivate) {
        emit(
          state.copyWith(
            mode: BrowserMode.private,
            tabSwitcherMode: BrowserMode.private,
            privateTabs: updatedTabs,
            activePrivateTabIndex: newActiveIndex,
            isBottomBarVisible: true,
          ),
        );
      } else {
        emit(
          state.copyWith(
            mode: BrowserMode.normal,
            tabSwitcherMode: BrowserMode.normal,
            normalTabs: updatedTabs,
            activeNormalTabIndex: newActiveIndex,
            isBottomBarVisible: true,
          ),
        );
        _persistTabs();
      }

      // A loading tab keeps the bar up; the auto-hide starts when it ends.
      if (!newTab.isLoading) {
        _scheduleAutoHideTimer();
      }

      _updateCurrentPageBookmarkStatus(emit, targetUrl: newTab.currentUrl);
      // No browser to show yet: a home-page tab has none, and one opened on a
      // URL is shown by _startBrowser once created.
    } catch (e, stackTrace) {
      AppLogger.e("Error opening new tab", error: e, stack: stackTrace);
    }
  }

  /// Handler to close a specific browser tab specified by unique tab ID.
  Future<void> _onCloseTab(
    BrowserCloseTabRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final tabId = event.tabId;
      final isPrivate = state.privateTabs.any((t) => t.id == tabId);
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
      final activeIndex = isPrivate
          ? state.activePrivateTabIndex
          : state.activeNormalTabIndex;

      final index = tabsList.indexWhere((t) => t.id == tabId);
      if (index == -1) return;
      final tabToClose = tabsList[index];
      _pullToRefreshTabs.remove(tabId);
      _intentFallbackTabs.remove(tabId);
      _faviconFetcher?.cancel(tabId);
      _navigationStarts.remove(tabId);
      if (state.appPrompt?.tabId == tabId) {
        emit(state.copyWith(clearAppPrompt: true));
      }

      /// If only one tab remains in that list
      if (tabsList.length == 1) {
        final activeTab = tabsList[index];
        if (isPrivate) {
          // For private tabs, closing the last one makes the collection empty and displays the private home splash page.
          unawaited(_disposeOrDeferController(activeTab.controller));
          emit(
            state.copyWith(privateTabs: const [], activePrivateTabIndex: -1),
          );
          if (state.mode == BrowserMode.private) {
            _updateCurrentPageBookmarkStatus(emit, targetUrl: '');
          }
        } else {
          // Normal tabs preserve the single home tab resetting behavior.
          final updatedTab = activeTab.copyWith(
            isHomePage: true,
            currentUrl: '',
            title: '',
          );
          emit(
            state.copyWith(normalTabs: [updatedTab], activeNormalTabIndex: 0),
          );
          if (state.mode == BrowserMode.normal) {
            _updateCurrentPageBookmarkStatus(emit, targetUrl: '');
          }
          _persistTabs();
          if (activeTab.controller.value) {
            await activeTab.controller.loadUrl(AppConstants.homepageUrl);
          }
        }
        return;
      }

      unawaited(_disposeOrDeferController(tabToClose.controller));

      final updatedTabs = List<BrowserTab>.from(tabsList)..removeAt(index);

      /// find new active index
      int newActiveIndex = activeIndex;
      if (index == activeIndex) {
        if (newActiveIndex >= updatedTabs.length) {
          newActiveIndex = updatedTabs.length - 1;
        }
      } else if (index < activeIndex) {
        newActiveIndex = activeIndex - 1;
      }

      if (isPrivate) {
        emit(
          state.copyWith(
            privateTabs: updatedTabs,
            activePrivateTabIndex: newActiveIndex,
          ),
        );
      } else {
        emit(
          state.copyWith(
            normalTabs: updatedTabs,
            activeNormalTabIndex: newActiveIndex,
          ),
        );
        _persistTabs();
      }

      final currentTargetTabs = isPrivate
          ? state.privateTabs
          : state.normalTabs;
      if (newActiveIndex >= 0 && newActiveIndex < currentTargetTabs.length) {
        final newActiveTab = currentTargetTabs[newActiveIndex];
        if (state.mode ==
            (isPrivate ? BrowserMode.private : BrowserMode.normal)) {
          _updateCurrentPageBookmarkStatus(
            emit,
            targetUrl: newActiveTab.currentUrl,
          );
        }

        await _activateBrowser(newActiveTab);
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error closing tab", error: e, stack: stackTrace);
    }
  }

  /// Handler to switch the current view/focus to another tab specified by tab ID.
  Future<void> _onSwitchTab(
    BrowserSwitchTabRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final tabId = event.tabId;
      final isPrivate = state.privateTabs.any((t) => t.id == tabId);
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
      final activeIndex = isPrivate
          ? state.activePrivateTabIndex
          : state.activeNormalTabIndex;

      final index = tabsList.indexWhere((t) => t.id == tabId);
      if (index == -1) return;

      final targetMode = isPrivate ? BrowserMode.private : BrowserMode.normal;
      final oldTab = state.activeTab;
      final newTab = tabsList[index];

      if (state.mode == targetMode && activeIndex == index) return;

      if (oldTab != null) {
        if (oldTab.controller.value) {
          await oldTab.controller.setClientFocus(false);
          await oldTab.controller.wasHidden(true);
          await oldTab.controller.executeJavaScript(
            "document.dispatchEvent(new Event('visibilitychange'))",
          );
        }
      }

      _cancelAutoHideTimer();

      if (isPrivate) {
        emit(
          state.copyWith(
            mode: targetMode,
            activePrivateTabIndex: index,
            tabSwitcherMode: targetMode,
            isBottomBarVisible: true,
          ),
        );
      } else {
        emit(
          state.copyWith(
            mode: targetMode,
            activeNormalTabIndex: index,
            tabSwitcherMode: targetMode,
            isBottomBarVisible: true,
          ),
        );
      }

      // A loading tab keeps the bar up; the auto-hide starts when it ends.
      if (!newTab.isLoading) {
        _scheduleAutoHideTimer();
      }

      _updateCurrentPageBookmarkStatus(emit, targetUrl: newTab.currentUrl);

      await _activateBrowser(newTab);
    } catch (e, stackTrace) {
      AppLogger.e("Error switching tab", error: e, stack: stackTrace);
    }
  }

  /// Handler to dispose of all existing tabs of the active switcher mode.
  Future<void> _onCloseAllTabs(
    BrowserCloseAllTabsRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final isPrivate = state.tabSwitcherMode == BrowserMode.private;
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;

      for (final tab in tabsList) {
        _pullToRefreshTabs.remove(tab.id);
        try {
          unawaited(_disposeOrDeferController(tab.controller));
        } catch (e, stackTrace) {
          AppLogger.e("Error closing controller", error: e, stack: stackTrace);
        }
      }

      if (isPrivate) {
        emit(state.copyWith(privateTabs: const [], activePrivateTabIndex: -1));
        _updateCurrentPageBookmarkStatus(emit, targetUrl: '');
      } else {
        final firstTab = _createNewTab(AppConstants.homepageUrl);
        emit(state.copyWith(normalTabs: [firstTab], activeNormalTabIndex: 0));
        _updateCurrentPageBookmarkStatus(emit, targetUrl: '');
        _persistTabs();
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error closing tabs", error: e, stack: stackTrace);
    }
  }

  /// Safely disposes of a tab's controller or defers disposal until active downloads finish.
  Future<void> _disposeOrDeferController(WebViewController controller) async {
    if (!controller.value) return;

    final hasActiveDownload =
        downloadBloc?.state.downloads.any(
          (d) =>
              (d.status == DownloadStatus.downloading ||
                  d.status == DownloadStatus.pending) &&
              downloadBloc?.isControllerActive(controller) == true,
        ) ??
        false;

    if (hasActiveDownload) {
      AppLogger.i(
        '[BrowserBloc] Tab closed during active download. Hiding webview (wasHidden=true) and deferring dispose until download finishes.',
      );
      try {
        await controller.setClientFocus(false);
        await controller.wasHidden(true);
      } catch (e) {
        AppLogger.e('Error setting wasHidden on background download tab: $e');
      }
      downloadBloc?.registerPendingDisposeController(controller);
    } else {
      await controller.dispose();
    }
  }

  /// Saves the current normal tabs, without waiting.
  ///
  /// Each call snapshots the whole list, so only the newest snapshot matters:
  /// one write runs at a time, and snapshots taken meanwhile collapse into a
  /// single follow-up write.
  void _persistTabs() {
    if (_tabRepository == null) return;

    final tabsToSave = <TabEntity>[];
    for (int i = 0; i < state.normalTabs.length; i++) {
      final tab = state.normalTabs[i];
      tabsToSave.add(
        TabEntity(
          tabId: tab.id,
          tabIndex: i,
          url: tab.isHomePage ? '' : tab.currentUrl,
          title: tab.title,
          isActive: i == state.activeNormalTabIndex,
        ),
      );
    }
    _pendingTabsSnapshot = tabsToSave;
    _tabsWrite ??= _writePendingTabs();
  }

  /// Completes once the latest tab list has been saved.
  Future<void> flushPendingWrites() async => _tabsWrite;

  /// Writes pending tab lists one at a time; only the newest is written.
  Future<void> _writePendingTabs() async {
    while (_pendingTabsSnapshot != null) {
      final tabs = _pendingTabsSnapshot!;
      _pendingTabsSnapshot = null;
      try {
        await _tabRepository!.saveTabs(tabs);
      } catch (e, stackTrace) {
        AppLogger.e('Error saving tabs', error: e, stack: stackTrace);
      }
    }
    _tabsWrite = null;
  }

  /// Handler to load a new URL in the active tab.
  /// Parses the input string as a URL or executes a search engine query if not a valid URL.
  Future<void> _onUrlLoadRequested(
    BrowserUrlLoadRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      if (!state.isInitialized || state.activeTab == null) return;

      final requested = event.url.trim();
      if (requested.isEmpty) return;

      var transition = event.transition;

      /// check uri is correct or search
      var finalUrl = _fixupTypedUrl(requested);
      if (finalUrl == null) {
        finalUrl = (searchEngineCubit?.state ?? SearchEngine.fallback)
            .searchUrl(requested);
        transition = PageTransition.generated;
      }

      final activeTab = state.activeTab!;
      _beginNavigation(
        activeTab.id,
        transition,
        startUrls: transition == PageTransition.generated
            ? const []
            : {requested, finalUrl}.toList(),
      );
      final updatedTab = activeTab.copyWith(
        isHomePage: false,
        currentUrl: finalUrl,
      );

      final isPrivate = activeTab.isPrivate;
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
      final activeIndex = isPrivate
          ? state.activePrivateTabIndex
          : state.activeNormalTabIndex;

      final updatedTabs = List<BrowserTab>.from(tabsList);
      updatedTabs[activeIndex] = updatedTab;

      if (isPrivate) {
        emit(state.copyWith(privateTabs: updatedTabs, searchResults: []));
      } else {
        emit(state.copyWith(normalTabs: updatedTabs, searchResults: []));
        _updateCurrentPageBookmarkStatus(emit, targetUrl: finalUrl);
        _persistTabs();
      }

      await _navigate(activeTab, finalUrl);
    } catch (e, stackTrace) {
      AppLogger.e("Error loading URL", error: e, stack: stackTrace);
    }
  }

  Future<void> _onGoBack(
    BrowserGoBackRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null && activeTab.controller.value) {
        _beginNavigation(activeTab.id, PageTransition.link);
        await activeTab.controller.goBack();
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error going back", error: e, stack: stackTrace);
    }
  }

  Future<void> _onGoForward(
    BrowserGoForwardRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null && activeTab.controller.value) {
        _beginNavigation(activeTab.id, PageTransition.link);
        await activeTab.controller.goForward();
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error going forward", error: e, stack: stackTrace);
    }
  }

  Future<void> _onReload(
    BrowserReloadRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null && activeTab.controller.value) {
        _beginNavigation(activeTab.id, PageTransition.reload);
        await activeTab.controller.reload();
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error reloading tab", error: e, stack: stackTrace);
    }
  }

  /// Switches the active tab between the mobile and the desktop site; the
  /// webview loads the page again with the new user agent.
  Future<void> _onDesktopSiteToggled(
    BrowserDesktopSiteToggled event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab == null ||
          activeTab.isHomePage ||
          !activeTab.controller.value) {
        return;
      }
      final desktop = !activeTab.isDesktopSite;
      _beginNavigation(activeTab.id, PageTransition.reload);
      await activeTab.controller.setDesktopMode(desktop);

      var isPrivate = false;
      var index = state.normalTabs.indexWhere((t) => t.id == activeTab.id);
      if (index == -1) {
        index = state.privateTabs.indexWhere((t) => t.id == activeTab.id);
        isPrivate = true;
      }
      if (index == -1) return;
      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
      final updatedTabs = List<BrowserTab>.from(tabsList);
      updatedTabs[index] = tabsList[index].copyWith(isDesktopSite: desktop);
      emit(
        isPrivate
            ? state.copyWith(privateTabs: updatedTabs)
            : state.copyWith(normalTabs: updatedTabs),
      );
    } catch (e, stackTrace) {
      AppLogger.e("Error switching desktop site", error: e, stack: stackTrace);
    }
  }

  Future<void> _onDevTools(
    BrowserDevToolsRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null && activeTab.controller.value) {
        await activeTab.controller.openDevTools();
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error opening dev tools", error: e, stack: stackTrace);
    }
  }

  Future<void> _onGoHome(
    BrowserGoHomeRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null) {
        final updatedTab = activeTab.copyWith(isHomePage: true, currentUrl: '');

        final isPrivate = activeTab.isPrivate;
        final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
        final activeIndex = isPrivate
            ? state.activePrivateTabIndex
            : state.activeNormalTabIndex;

        final updatedTabs = List<BrowserTab>.from(tabsList);
        updatedTabs[activeIndex] = updatedTab;

        if (isPrivate) {
          emit(
            state.copyWith(privateTabs: updatedTabs, isBottomBarVisible: true),
          );
        } else {
          emit(
            state.copyWith(normalTabs: updatedTabs, isBottomBarVisible: true),
          );
          _persistTabs();
        }

        _scheduleAutoHideTimer();
        _updateCurrentPageBookmarkStatus(emit, targetUrl: '');
        if (activeTab.controller.value) {
          await activeTab.controller.loadUrl(AppConstants.homepageUrl);
        }
      }
    } catch (e, stackTrace) {
      AppLogger.e("Error navigating home", error: e, stack: stackTrace);
    }
  }

  /// Handler triggered when a tab's URL changes.
  /// Updates the tab's state, checks if the new URL is bookmarked and records
  /// a history visit.
  Future<void> _onUrlChanged(
    BrowserUrlChanged event,
    Emitter<BrowserState> emit,
  ) async {
    final pendingTransition = _pendingTransitions.remove(event.tabId);
    if (pendingTransition != null) _intentFallbackTabs.remove(event.tabId);
    int index = state.normalTabs.indexWhere((t) => t.id == event.tabId);
    bool isPrivate = false;
    if (index == -1) {
      index = state.privateTabs.indexWhere((t) => t.id == event.tabId);
      isPrivate = true;
    }
    if (index == -1) return;

    final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
    final activeIndex = isPrivate
        ? state.activePrivateTabIndex
        : state.activeNormalTabIndex;

    final isHome = event.url == AppConstants.homepageUrl || event.url.isEmpty;
    final wasHome = tabsList[index].isHomePage;
    final updatedTab = tabsList[index].copyWith(
      isHomePage: isHome,
      currentUrl: isHome ? '' : event.url,
    );

    final updatedTabs = List<BrowserTab>.from(tabsList);
    updatedTabs[index] = updatedTab;

    if (isPrivate) {
      emit(state.copyWith(privateTabs: updatedTabs));
    } else {
      emit(state.copyWith(normalTabs: updatedTabs));
      _persistTabs();
    }

    final isActive =
        state.mode == (isPrivate ? BrowserMode.private : BrowserMode.normal) &&
        index == activeIndex;

    // The home page always shows the bottom bar. Leaving it for a page keeps
    // the bar up while the page loads (see _onLoadStarted).
    if (isActive && isHome && !wasHome) {
      _cancelAutoHideTimer();
      if (!state.isBottomBarVisible) {
        emit(state.copyWith(isBottomBarVisible: true));
      }
    }

    if (isActive) {
      _updateCurrentPageBookmarkStatus(
        emit,
        targetUrl: isHome ? '' : event.url,
      );
    }

    // Save URL changes to browser history only if NOT private and not a load error
    if (!isPrivate &&
        _historyRepository != null &&
        !isHome &&
        updatedTab.errorInfo == null) {
      if (!isCompleteUrl(event.url)) {
        AppLogger.i(
          'Skipping history save for invalid/incorrect URL: ${event.url}',
        );
        return;
      }
      if (pendingTransition == null && !_isRedirectSoon(event.tabId)) {
        _navigationStarts.remove(event.tabId);
      }
      await _recordVisit(event.tabId, event.url, pendingTransition);
    }
  }

  /// Whether a URL change in [tabId] now, not started by the user, is a
  /// redirect of the previous one (see [_recordVisit]).
  bool _isRedirectSoon(String tabId) {
    final previous = _lastVisits[tabId];
    return previous != null &&
        DateTime.now().difference(previous.time) < _redirectWindow;
  }

  /// Records a history visit to [url] in [tabId].
  ///
  /// [pendingTransition] is set when the user started the navigation. Without
  /// one, a change within [_redirectWindow] of the tab's previous visit is a
  /// redirect: it links to that visit, which then drops out of the history
  /// list.
  Future<void> _recordVisit(
    String tabId,
    String url,
    PageTransition? pendingTransition,
  ) async {
    // Update the tab's bookkeeping before the first await: URL changes are
    // handled concurrently, and a redirect must see the visit before it.
    final now = DateTime.now();
    final previous = _lastVisits[tabId];
    final soon =
        previous != null && now.difference(previous.time) < _redirectWindow;
    if (pendingTransition == null && soon && previous.url == url) {
      return; // The same URL reported twice.
    }
    final isRedirect = pendingTransition == null && soon;
    final transition =
        pendingTransition ??
        (isRedirect ? PageTransition.redirect : PageTransition.link);
    final visitId = Completer<int?>();
    _lastVisits[tabId] = (url: url, time: now, id: visitId.future);

    try {
      final fromVisit = isRedirect ? await previous.id : null;
      final id = await _historyRepository!.addVisit(
        url,
        transition: transition,
        fromVisit: fromVisit,
        time: now,
      );
      visitId.complete(id);
      AppLogger.i('Recorded ${transition.name} visit to $url');
    } catch (e, stackTrace) {
      visitId.complete(null);
      AppLogger.e('Error saving history visit', error: e, stack: stackTrace);
    }
  }

  /// Records that the user started a navigation in [tabId]: how (for
  /// history) and from which URLs (for icons).
  void _beginNavigation(
    String tabId,
    PageTransition transition, {
    List<String> startUrls = const [],
  }) {
    _pendingTransitions[tabId] = transition;
    if (startUrls.isEmpty) {
      _navigationStarts.remove(tabId);
    } else {
      _navigationStarts[tabId] = startUrls;
    }
  }

  /// [input] as a web URL: as is when complete, with the default scheme when
  /// it looks like a host (`mecha.so`), else null (a search).
  static String? _fixupTypedUrl(String input) {
    if (isCompleteUrl(input)) return input;
    if (input.contains('.') && !input.contains(' ')) {
      return '${AppConstants.defaultScheme}$input';
    }
    return null;
  }

  /// Stores the icon the page in normal tab [tabId] reports.
  void _fetchFavicon(
    String tabId,
    WebViewController controller,
    List<String> iconUrls,
  ) {
    final fetcher = _faviconFetcher;
    final tab = state.normalTabs.where((t) => t.id == tabId).firstOrNull;
    if (fetcher == null ||
        tab == null ||
        tab.isHomePage ||
        tab.errorInfo != null ||
        tab.currentUrl.isEmpty) {
      return;
    }
    unawaited(
      fetcher.fetch(
        key: tabId,
        pageUrl: tab.currentUrl,
        alsoFor: _navigationStarts[tabId] ?? const [],
        iconUrls: iconUrls,
        download: (iconUrl, {required maxSize}) => controller.downloadImage(
          iconUrl,
          isFavicon: true,
          maxSize: maxSize,
        ),
      ),
    );
  }

  /// Drops the icons of pages no longer in history or bookmarks.
  Future<void> _deleteUnusedFavicons() async {
    try {
      await _faviconRepository?.deleteUnused();
    } catch (e, stackTrace) {
      AppLogger.e('Error deleting unused icons', error: e, stack: stackTrace);
    }
  }

  /// Deletes visits older than [AppConstants.historyRetention].
  Future<void> _expireOldHistory() async {
    try {
      final cutoff = DateTime.now().subtract(AppConstants.historyRetention);
      final expired = await _historyRepository!.expireVisitsBefore(cutoff);
      if (expired > 0) AppLogger.i('Expired $expired old history visits');
      await _deleteUnusedFavicons();
    } catch (e, stackTrace) {
      AppLogger.e('Error expiring history', error: e, stack: stackTrace);
    }
  }

  /// Handler triggered when a tab's document title changes.
  Future<void> _onTitleChanged(
    BrowserTitleChanged event,
    Emitter<BrowserState> emit,
  ) async {
    int index = state.normalTabs.indexWhere((t) => t.id == event.tabId);
    bool isPrivate = false;
    if (index == -1) {
      index = state.privateTabs.indexWhere((t) => t.id == event.tabId);
      isPrivate = true;
    }
    if (index == -1) return;

    final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
    final updatedTab = tabsList[index].copyWith(title: event.title);

    final updatedTabs = List<BrowserTab>.from(tabsList);
    updatedTabs[index] = updatedTab;

    if (isPrivate) {
      emit(state.copyWith(privateTabs: updatedTabs));
    } else {
      emit(state.copyWith(normalTabs: updatedTabs));
    }

    // Store the title on the URL this tab last visited, only if NOT private
    final visit = _lastVisits[event.tabId];
    if (!isPrivate &&
        _historyRepository != null &&
        event.title.isNotEmpty &&
        visit != null &&
        visit.url == updatedTab.currentUrl) {
      try {
        // The URL's history row exists once its visit has been stored.
        if (await visit.id == null) return;
        await _historyRepository!.setTitle(visit.url, event.title);
        // The address bar reloads suggestions when it gains focus, so only
        // refresh them here while it's in use.
        if (_isInteracting) {
          emit(
            state.copyWith(
              searchResults: await _historyRepository!.getHistory(
                limit: AppConstants.maxHistorySuggestions,
              ),
            ),
          );
        }
      } catch (e, stackTrace) {
        AppLogger.e(
          'Error updating history title',
          error: e,
          stack: stackTrace,
        );
      }
    }
  }

  void _onLoadStarted(BrowserLoadStarted event, Emitter<BrowserState> emit) {
    int index = state.normalTabs.indexWhere((t) => t.id == event.tabId);
    bool isPrivate = false;
    if (index == -1) {
      index = state.privateTabs.indexWhere((t) => t.id == event.tabId);
      isPrivate = true;
    }
    if (index == -1) return;

    final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
    // clear error on load start
    final updatedTab = tabsList[index].copyWith(
      isLoading: true,
      clearErrorInfo: true,
    );
    final updatedTabs = List<BrowserTab>.from(tabsList);
    updatedTabs[index] = updatedTab;

    // The active tab shows the bottom bar while it loads, with the address
    // and the loading bar; it hides again after the load (_onLoadEnded).
    final isActive = state.activeTab?.id == event.tabId;
    if (isActive) {
      _cancelAutoHideTimer();
    }
    if (isPrivate) {
      emit(
        state.copyWith(
          privateTabs: updatedTabs,
          isBottomBarVisible: isActive ? true : null,
        ),
      );
    } else {
      emit(
        state.copyWith(
          normalTabs: updatedTabs,
          isBottomBarVisible: isActive ? true : null,
        ),
      );
    }
  }

  void _onLoadEnded(BrowserLoadEnded event, Emitter<BrowserState> emit) {
    int index = state.normalTabs.indexWhere((t) => t.id == event.tabId);
    bool isPrivate = false;
    if (index == -1) {
      index = state.privateTabs.indexWhere((t) => t.id == event.tabId);
      isPrivate = true;
    }
    if (index == -1) return;

    final tabsList = isPrivate ? state.privateTabs : state.normalTabs;
    final updatedTab = tabsList[index].copyWith(isLoading: false);
    final updatedTabs = List<BrowserTab>.from(tabsList);
    updatedTabs[index] = updatedTab;

    if (isPrivate) {
      emit(state.copyWith(privateTabs: updatedTabs));
    } else {
      emit(state.copyWith(normalTabs: updatedTabs));
      _persistTabs();
    }

    if (state.activeTab?.id == event.tabId) {
      _scheduleAutoHideTimer();
    }
  }

  /// Handler to clear all browser history entries from persistent storage.
  Future<void> _onHistoryClearRequested(
    BrowserHistoryClearRequested event,
    Emitter<BrowserState> emit,
  ) async {
    if (_historyRepository != null) {
      _searchGeneration++; // drop any search still running
      await _historyRepository!.clearHistory();
      emit(state.copyWith(searchResults: const []));
    }
  }

  /// Handler triggered when the search/URL query changes.
  /// Filters the history entries matching the query and updates search results.
  Future<void> _onSearchQueryChanged(
    BrowserSearchQueryChanged event,
    Emitter<BrowserState> emit,
  ) async {
    if (_historyRepository == null) return;
    await _emitSearchResults(
      event.query,
      emit,
      debounce: AppConstants.searchDebounce,
    );
  }

  /// Handler to delete a specific history item and refresh the search result lists.
  Future<void> _onHistoryItemDeleted(
    BrowserHistoryItemDeleted event,
    Emitter<BrowserState> emit,
  ) async {
    if (_historyRepository == null) return;
    try {
      await _historyRepository!.deleteVisit(event.item.id);
    } catch (e, stackTrace) {
      AppLogger.e('Error deleting history item', error: e, stack: stackTrace);
    }
    await _emitSearchResults(event.currentQuery, emit);
  }

  /// Emits all history for a blank [query], otherwise the matching entries
  /// with one per URL. Results of an older query are dropped if a newer one
  /// was started meanwhile; with [debounce], the query only runs if no newer
  /// one arrives within that time (one query per pause in typing).
  Future<void> _emitSearchResults(
    String query,
    Emitter<BrowserState> emit, {
    Duration debounce = Duration.zero,
  }) async {
    final generation = ++_searchGeneration;
    if (debounce > Duration.zero) {
      await Future<void>.delayed(debounce);
      if (generation != _searchGeneration) return;
    }
    try {
      final List<BrowserHistory> results;
      if (query.trim().isEmpty) {
        results = await _historyRepository!.getHistory(
          limit: AppConstants.maxHistorySuggestions,
        );
      } else {
        // One suggestion per URL, from the newest matching visits.
        final seenUrls = <String>{};
        results = [
          for (final item in await _historyRepository!.searchHistory(
            query,
            limit: AppConstants.maxHistorySuggestions * 5,
          ))
            if (seenUrls.add(item.url.trim().toLowerCase())) item,
        ].take(AppConstants.maxHistorySuggestions).toList();
      }
      if (generation == _searchGeneration) {
        emit(state.copyWith(searchResults: results));
      }
    } catch (e, stackTrace) {
      AppLogger.e('Error searching history', error: e, stack: stackTrace);
    }
  }

  Future<void> _onBrowserModeChanged(
    BrowserModeChanged event,
    Emitter<BrowserState> emit,
  ) async {
    if (state.mode == event.mode) return;

    final oldTab = state.activeTab;
    emit(state.copyWith(mode: event.mode));

    final newTab = state.activeTab;

    if (oldTab != null && oldTab.controller.value) {
      await oldTab.controller.setClientFocus(false);
      await oldTab.controller.wasHidden(true);
      await oldTab.controller.executeJavaScript(
        "document.dispatchEvent(new Event('visibilitychange'))",
      );
    }

    _updateCurrentPageBookmarkStatus(emit);

    if (newTab != null) await _activateBrowser(newTab);
  }

  void _onTabSwitcherOpened(
    BrowserTabSwitcherOpened event,
    Emitter<BrowserState> emit,
  ) {
    emit(state.copyWith(tabSwitcherMode: state.mode));
  }

  void _onTabSwitcherModeToggled(
    BrowserTabSwitcherModeToggled event,
    Emitter<BrowserState> emit,
  ) {
    final nextMode = state.tabSwitcherMode == BrowserMode.normal
        ? BrowserMode.private
        : BrowserMode.normal;
    emit(state.copyWith(tabSwitcherMode: nextMode));
  }

  void _onBottomBarVisibilityChanged(
    BrowserBottomBarVisibilityChanged event,
    Emitter<BrowserState> emit,
  ) {
    if (event.isInteracting != null) {
      _isInteracting = event.isInteracting!;
    }
    if (event.isVisible) {
      if (!state.isBottomBarVisible) {
        emit(state.copyWith(isBottomBarVisible: true));
      }
      if (_isInteracting) {
        _cancelAutoHideTimer();
      } else {
        _scheduleAutoHideTimer();
      }
    } else {
      _isInteracting = false;
      _cancelAutoHideTimer();
      if (state.isBottomBarVisible) {
        emit(state.copyWith(isBottomBarVisible: false));
      }
    }
  }

  /// Sets the hidden state and client focus of the active webview tab controller.
  Future<void> _onWasHidden(
    BrowserWasHiddenRequested event,
    Emitter<BrowserState> emit,
  ) async {
    try {
      final activeTab = state.activeTab;
      if (activeTab != null && activeTab.controller.value) {
        await activeTab.controller.wasHidden(event.isHidden);
        await activeTab.controller.setClientFocus(!event.isHidden);
      }
    } catch (e, stackTrace) {
      AppLogger.w("Error setting wasHidden state: $e $stackTrace");
    }
  }

  /// Updates the target tab state with error details for main frame navigation failures.
  void _onLoadErrorOccurred(
    BrowserLoadErrorOccurred event,
    Emitter<BrowserState> emit,
  ) {
    try {
      // Only handle main frame navigation errors and ignore ERR_ABORTED (-3)
      if (!event.isMainFrame || event.errorCode == -3) {
        return;
      }

      // Search for tab index in normal and private tab lists
      int index = state.normalTabs.indexWhere((t) => t.id == event.tabId);
      bool isPrivate = false;
      if (index == -1) {
        index = state.privateTabs.indexWhere((t) => t.id == event.tabId);
        isPrivate = true;
      }
      if (index == -1) return;

      final tabsList = isPrivate ? state.privateTabs : state.normalTabs;

      final errorInfo = BrowserErrorInfo(
        errorCode: event.errorCode,
        errorText: event.errorText,
        failedUrl: event.failedUrl,
      );

      // Update tab with error details and clear loading flag
      final updatedTab = tabsList[index].copyWith(
        errorInfo: errorInfo,
        currentUrl: event.failedUrl,
        isLoading: false,
      );

      final updatedTabs = List<BrowserTab>.from(tabsList);
      updatedTabs[index] = updatedTab;

      if (isPrivate) {
        emit(state.copyWith(privateTabs: updatedTabs));
      } else {
        emit(state.copyWith(normalTabs: updatedTabs));
      }
    } catch (e, stackTrace) {
      AppLogger.w("Error loading URL: $e $stackTrace");
    }
  }

  /// Keeps [permissionBloc] in step with tab lifetimes: drops prompts and
  /// per-visit decisions of closed tabs. Done here so every path that removes
  /// tabs is covered.
  @override
  void onChange(Change<BrowserState> change) {
    super.onChange(change);
    final permissions = permissionBloc;
    if (permissions == null) return;
    final before = change.currentState;
    final after = change.nextState;
    if (identical(before.normalTabs, after.normalTabs) &&
        identical(before.privateTabs, after.privateTabs)) {
      return;
    }
    final remaining = {
      for (final t in after.normalTabs) t.controller,
      for (final t in after.privateTabs) t.controller,
    };
    for (final t in [...before.normalTabs, ...before.privateTabs]) {
      if (!remaining.contains(t.controller)) {
        permissions.add(PermissionControllerDisposed(t.controller));
      }
    }
  }

  /// Clean up and dispose of CEF webviews, repositories, and resources.
  @override
  Future<void> close() async {
    _cancelAutoHideTimer();
    for (final tab in state.normalTabs) {
      tab.controller.dispose();
    }
    for (final tab in state.privateTabs) {
      tab.controller.dispose();
    }
    await WebviewManager().quit();
    await flushPendingWrites();
    return super.close();
  }
}

/// A history visit recorded in a tab; [id] completes with the visit id once
/// stored, or null if storing it failed.
typedef _TabVisit = ({String url, DateTime time, Future<int?> id});
