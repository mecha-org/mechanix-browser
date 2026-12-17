import 'dart:ui' as ui;

import 'package:mechanix_browser/core/utils/app_logger.dart';
import 'package:mechanix_browser/features/browser/data/repositories/favicon_repository.dart';
import 'package:webview_cef/webview_cef.dart';

/// Downloads the image at [iconUrl] as a site icon, scaled down to at most
/// [maxSize] pixels: [WebViewController.downloadImage] in the app.
typedef FaviconDownloader =
    Future<WebviewImage?> Function(String iconUrl, {required int maxSize});

/// Fetches the icons pages report and stores the best one for each page in
/// [FaviconRepository].
class FaviconFetcher {
  FaviconFetcher(
    this._repository, {
    double Function()? devicePixelRatio,
    DateTime Function()? clock,
  }) : _devicePixelRatio = devicePixelRatio ?? _displayPixelRatio,
       _clock = clock ?? DateTime.now;

  final FaviconRepository _repository;
  final double Function() _devicePixelRatio;
  final DateTime Function() _clock;

  /// The size icons are shown at, in logical pixels; they are fetched for
  /// the display's scale.
  static const iconSize = 32;

  /// A page lists icons in document order; only the first few are tried.
  static const maxCandidates = 4;

  /// A stored icon is used as it is for this long, then fetched again.
  static const maxAge = Duration(days: 7);

  /// The latest request per [fetch] key: a page that reports icons again, or
  /// a tab that moves on, supersedes the older request.
  final _latest = <Object, int>{};

  /// Finds the icon for [pageUrl] among [iconUrls] (as the page reported
  /// them; its `/favicon.ico` when empty), downloads it with [download]
  /// unless a recent copy is stored, and stores it for the page and for the
  /// URLs in [alsoFor] (where the page's navigation started, before
  /// redirects).
  ///
  /// [key] identifies the requester, usually the tab.
  Future<void> fetch({
    required Object key,
    required String pageUrl,
    Iterable<String> alsoFor = const [],
    required List<String> iconUrls,
    required FaviconDownloader download,
  }) async {
    final request = (_latest[key] ?? 0) + 1;
    _latest[key] = request;
    bool superseded() => _latest[key] != request;

    final candidates = faviconCandidates(pageUrl, iconUrls);
    if (candidates.isEmpty) return;

    try {
      // The icon chosen for this site before, if it's recent.
      for (final iconUrl in candidates) {
        final updated = await _repository.lastUpdated(iconUrl);
        if (updated != null && _clock().difference(updated) < maxAge) {
          if (!superseded()) {
            await _repository.setPageIcon(pageUrl, iconUrl, alsoFor: alsoFor);
          }
          return;
        }
      }

      final wanted = (iconSize * _devicePixelRatio()).round();
      ({String url, WebviewImage image})? best;
      for (final iconUrl in candidates) {
        final image = await download(iconUrl, maxSize: wanted);
        if (superseded()) return;
        if (image == null) continue;
        if (best == null || image.width > best.image.width) {
          best = (url: iconUrl, image: image);
        }
        if (image.width >= wanted) break;
      }
      if (best == null || superseded()) return;
      await _repository.saveIcon(
        pageUrl: pageUrl,
        alsoFor: alsoFor,
        iconUrl: best.url,
        png: best.image.png,
        width: best.image.width,
        height: best.image.height,
        now: _clock(),
      );
    } catch (e, stack) {
      AppLogger.e(
        'Error fetching the icon of $pageUrl',
        error: e,
        stack: stack,
      );
    }
  }

  /// Drops [key]'s pending request, e.g. when its tab closes.
  void cancel(Object key) => _latest.remove(key);

  static double _displayPixelRatio() {
    final views = ui.PlatformDispatcher.instance.views;
    return views.isEmpty ? 1.0 : views.first.devicePixelRatio;
  }
}

/// The icon URLs worth trying for [pageUrl], best first: the page's own
/// ([iconUrls], web and `data:` URLs only, without repeats), else the site's
/// `/favicon.ico`.
List<String> faviconCandidates(String pageUrl, List<String> iconUrls) {
  final candidates = <String>[];
  for (final url in iconUrls) {
    final uri = Uri.tryParse(url);
    if (uri == null || !const {'http', 'https', 'data'}.contains(uri.scheme)) {
      continue;
    }
    if (!candidates.contains(url)) candidates.add(url);
    if (candidates.length == FaviconFetcher.maxCandidates) break;
  }
  if (candidates.isNotEmpty) return candidates;

  final page = Uri.tryParse(pageUrl);
  if (page == null ||
      !const {'http', 'https'}.contains(page.scheme) ||
      page.host.isEmpty) {
    return const [];
  }
  return [
    Uri(
      scheme: page.scheme,
      host: page.host,
      port: page.hasPort ? page.port : null,
      path: '/favicon.ico',
    ).toString(),
  ];
}
