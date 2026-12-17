import 'package:webview_cef/webview_cef.dart';

/// An installed app that can open an intent, as found by an
/// [ExternalAppResolver].
class ExternalApp {
  /// Resolver-specific id, e.g. an Android package name.
  final String id;

  /// Name shown to the user, e.g. "Google Maps".
  final String name;

  const ExternalApp({required this.id, required this.name});
}

/// Finds and opens apps for the `intent:` links pages send, so the browser
/// can offer "Open in app" before continuing on the web.
abstract interface class ExternalAppResolver {
  /// The app that would open [request], or null when none is installed.
  Future<ExternalApp?> find(WebviewIntentRequest request);

  /// Opens [request] in [app]. Returns false when it could not.
  Future<bool> open(ExternalApp app, WebviewIntentRequest request);
}

/// The resolver for devices that run no Android apps: nothing is ever
/// found, so intents always continue on the web.
class NoExternalAppResolver implements ExternalAppResolver {
  const NoExternalAppResolver();

  @override
  Future<ExternalApp?> find(WebviewIntentRequest request) async => null;

  @override
  Future<bool> open(ExternalApp app, WebviewIntentRequest request) async =>
      false;
}
