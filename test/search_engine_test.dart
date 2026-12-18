import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mechanix_browser/core/routes/app_routes.dart';
import 'package:mechanix_browser/core/services/preferences.dart';
import 'package:mechanix_browser/core/utils/app_theme.dart';
import 'package:mechanix_browser/features/browser/bloc/browser_bloc.dart';
import 'package:mechanix_browser/features/browser/bloc/search_engine/search_engine_cubit.dart';
import 'package:mechanix_browser/features/browser/data/models/browser_tab.dart';
import 'package:mechanix_browser/features/browser/data/search/search_engine.dart';
import 'package:mechanix_browser/features/browser/presentation/screen/settings_screen.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/bottom_bar/browser_search_input.dart';
import 'package:mechanix_browser/l10n/app_localizations.dart';
import 'package:webview_cef/webview_cef.dart';

final duckDuckGo = SearchEngine.byId('duckduckgo');

BrowserTab tab({required bool isHomePage}) => BrowserTab(
  id: 't1',
  controller: WebViewController(const MethodChannel('test'), 1),
  currentUrl: isHomePage ? '' : 'https://a.example/',
  title: '',
  isHomePage: isHomePage,
  isLoading: false,
);

/// A bloc with one normal tab, without going through BrowserInitialized
/// (which needs the app's storage services and CEF). Not closed in tests:
/// close() shuts down CEF, which isn't running.
class SeededBrowserBloc extends BrowserBloc {
  SeededBrowserBloc({required bool isHomePage, super.searchEngineCubit}) {
    // ignore: invalid_use_of_visible_for_testing_member
    emit(
      const BrowserState.initial().copyWith(
        isInitialized: true,
        normalTabs: [tab(isHomePage: isHomePage)],
      ),
    );
  }
}

void main() {
  late Directory dir;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('search_engine_test');
    file = File('${dir.path}/Preferences');
  });
  tearDown(() => dir.delete(recursive: true));

  group('SearchEngine', () {
    test('puts the encoded terms in the template', () {
      expect(
        SearchEngine.google.searchUrl('flutter webview'),
        'https://www.google.com/search?q=flutter+webview',
      );
      expect(
        duckDuckGo.searchUrl('a&b=c ü'),
        'https://duckduckgo.com/?q=a%26b%3Dc+%C3%BC',
      );
    });

    test('an unknown or missing id gives the fallback', () {
      expect(SearchEngine.byId(null), SearchEngine.fallback);
      expect(SearchEngine.byId('gone'), SearchEngine.fallback);
      expect(duckDuckGo.id, 'duckduckgo');
    });
  });

  group('Preferences', () {
    test('a missing or damaged file gives the defaults', () async {
      expect((await Preferences.load(file)).getString('k'), isNull);

      await file.writeAsString('{not json');
      expect((await Preferences.load(file)).getString('k'), isNull);
    });

    test('a value survives a reload', () async {
      final prefs = await Preferences.load(file);
      prefs.setString('k', 'v');
      await prefs.flush();

      expect(jsonDecode(await file.readAsString()), {'k': 'v'});
      expect((await Preferences.load(file)).getString('k'), 'v');
    });
  });

  group('SearchEngineCubit', () {
    test('starts with the saved engine and saves a new choice', () async {
      await file.writeAsString('{"default_search_provider": "bing"}');
      final prefs = await Preferences.load(file);
      final cubit = SearchEngineCubit(prefs);
      addTearDown(cubit.close);
      expect(cubit.state.id, 'bing');

      cubit.select(duckDuckGo);
      await prefs.flush();

      expect(cubit.state, duckDuckGo);
      expect(
        (await Preferences.load(file)).getString(SearchEngineCubit.prefKey),
        'duckduckgo',
      );
    });
  });

  test('a typed search uses the chosen engine', () async {
    final cubit = SearchEngineCubit()..select(duckDuckGo);
    addTearDown(cubit.close);
    final bloc = SeededBrowserBloc(isHomePage: true, searchEngineCubit: cubit);

    bloc.add(const BrowserUrlLoadRequested('drift database'));

    final state = await bloc.stream.firstWhere((s) => s.currentUrl.isNotEmpty);
    expect(state.currentUrl, 'https://duckduckgo.com/?q=drift+database');
  });

  group('address bar icon', () {
    late FocusNode focusNode;

    Future<void> pump(WidgetTester tester, {required bool isHomePage}) async {
      final cubit = SearchEngineCubit()..select(duckDuckGo);
      addTearDown(cubit.close);
      focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      await tester.pumpWidget(
        MultiBlocProvider(
          providers: [
            BlocProvider<BrowserBloc>.value(
              value: SeededBrowserBloc(isHomePage: isHomePage),
            ),
            BlocProvider<SearchEngineCubit>.value(value: cubit),
          ],
          child: MaterialApp(
            theme: AppTheme.dark,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: BrowserSearchInput(
                focusNode: focusNode,
                controller: TextEditingController(),
                onChanged: (_) {},
                onSubmitted: (_) {},
              ),
            ),
          ),
        ),
      );
    }

    final engineIcon = find.image(AssetImage(duckDuckGo.iconAsset));

    testWidgets('shows the engine on the home page', (tester) async {
      await pump(tester, isHomePage: true);
      expect(engineIcon, findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsNothing);
    });

    testWidgets('shows the lock on a page, the engine while editing', (
      tester,
    ) async {
      await pump(tester, isHomePage: false);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);
      expect(engineIcon, findsNothing);

      focusNode.requestFocus();
      await tester.pump();
      expect(engineIcon, findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsNothing);
    });
  });

  testWidgets('choosing an engine in Settings applies and shows it', (
    tester,
  ) async {
    final cubit = SearchEngineCubit();
    addTearDown(cubit.close);
    await tester.pumpWidget(
      BlocProvider<SearchEngineCubit>.value(
        value: cubit,
        child: MaterialApp(
          theme: AppTheme.dark,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const SettingsScreen(),
          onGenerateRoute: AppRoutes.onGenerateRoute,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Google'), findsOneWidget);

    await tester.tap(find.text('Search engine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('DuckDuckGo'));
    await tester.pumpAndSettle();
    expect(cubit.state, duckDuckGo);

    await tester.tap(find.byIcon(Icons.arrow_back_ios_new));
    await tester.pumpAndSettle();
    expect(find.text('DuckDuckGo'), findsOneWidget);
  });
}
