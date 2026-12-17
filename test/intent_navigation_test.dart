import 'package:flutter_test/flutter_test.dart';
import 'package:mechanix_browser/core/services/external_app_resolver.dart';
import 'package:mechanix_browser/features/browser/bloc/browser_bloc.dart';
import 'package:webview_cef/webview_cef.dart';

class _Controller extends Fake implements WebViewController {
  final loaded = <String>[];

  @override
  bool get value => true;

  @override
  Future<void> loadUrl(String url) async => loaded.add(url);
}

class _Resolver implements ExternalAppResolver {
  final ExternalApp? app;
  final bool opens;
  final opened = <String>[];

  _Resolver({this.app, this.opens = true});

  @override
  Future<ExternalApp?> find(WebviewIntentRequest request) async => app;

  @override
  Future<bool> open(ExternalApp app, WebviewIntentRequest request) async {
    opened.add(app.id);
    return opens;
  }
}

const _maps = ExternalApp(id: 'com.google.android.apps.maps', name: 'Maps');

WebviewIntentRequest _intent({
  bool userGesture = true,
  String fallbackUrl = 'https://www.google.com/maps',
}) => WebviewIntentRequest(
  url: 'intent://www.google.com/maps#Intent;scheme=https;end',
  package: 'com.google.android.apps.maps',
  fallbackUrl: fallbackUrl,
  userGesture: userGesture,
);

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  test('with no app, the fallback page loads without a prompt', () async {
    final controller = _Controller();
    final bloc = BrowserBloc();
    bloc.add(
      BrowserIntentNavigated(
        tabId: 't',
        controller: controller,
        request: _intent(),
      ),
    );
    await _settle();
    expect(bloc.state.appPrompt, isNull);
    expect(controller.loaded, ['https://www.google.com/maps']);
  });

  test('a tapped intent with an app asks before navigating', () async {
    final controller = _Controller();
    final bloc = BrowserBloc(appResolver: _Resolver(app: _maps));
    bloc.add(
      BrowserIntentNavigated(
        tabId: 't',
        controller: controller,
        request: _intent(),
      ),
    );
    await _settle();
    expect(bloc.state.appPrompt?.app.name, 'Maps');
    expect(controller.loaded, isEmpty);
  });

  test('an intent from a redirect never asks, even with an app', () async {
    final controller = _Controller();
    final bloc = BrowserBloc(appResolver: _Resolver(app: _maps));
    bloc.add(
      BrowserIntentNavigated(
        tabId: 't',
        controller: controller,
        request: _intent(userGesture: false),
      ),
    );
    await _settle();
    expect(bloc.state.appPrompt, isNull);
    expect(controller.loaded, ['https://www.google.com/maps']);
  });

  test('"Open app" opens the app and stays on the page', () async {
    final controller = _Controller();
    final resolver = _Resolver(app: _maps);
    final bloc = BrowserBloc(appResolver: resolver);
    bloc.add(
      BrowserIntentNavigated(
        tabId: 't',
        controller: controller,
        request: _intent(),
      ),
    );
    await _settle();
    bloc.add(const BrowserAppPromptDecided(openApp: true));
    await _settle();
    expect(resolver.opened, ['com.google.android.apps.maps']);
    expect(bloc.state.appPrompt, isNull);
    expect(controller.loaded, isEmpty);
  });

  test('"Continue in browser", or an app that fails to open, loads the web '
      'page', () async {
    for (final (openApp, opens) in [(false, true), (true, false)]) {
      final controller = _Controller();
      final bloc = BrowserBloc(
        appResolver: _Resolver(app: _maps, opens: opens),
      );
      bloc.add(
        BrowserIntentNavigated(
          tabId: 't',
          controller: controller,
          request: _intent(),
        ),
      );
      await _settle();
      bloc.add(BrowserAppPromptDecided(openApp: openApp));
      await _settle();
      expect(bloc.state.appPrompt, isNull);
      expect(controller.loaded, ['https://www.google.com/maps']);
    }
  });

  test('with no web page to fall back to, the tab stays put', () async {
    final controller = _Controller();
    final bloc = BrowserBloc();
    bloc.add(
      BrowserIntentNavigated(
        tabId: 't',
        controller: controller,
        request: _intent(fallbackUrl: ''),
      ),
    );
    await _settle();
    expect(controller.loaded, isEmpty);
  });

  test(
    'the fallback page cannot bounce the tab back into the intent',
    () async {
      final controller = _Controller();
      final bloc = BrowserBloc();
      for (var i = 0; i < 2; i++) {
        bloc.add(
          BrowserIntentNavigated(
            tabId: 't',
            controller: controller,
            request: _intent(userGesture: false),
          ),
        );
        await _settle();
      }
      expect(controller.loaded, ['https://www.google.com/maps']);
    },
  );

  test('a tapped intent on the fallback page is still followed', () async {
    final controller = _Controller();
    final bloc = BrowserBloc();
    for (final userGesture in [false, true]) {
      bloc.add(
        BrowserIntentNavigated(
          tabId: 't',
          controller: controller,
          request: _intent(userGesture: userGesture),
        ),
      );
      await _settle();
    }
    expect(controller.loaded, [
      'https://www.google.com/maps',
      'https://www.google.com/maps',
    ]);
  });
}
