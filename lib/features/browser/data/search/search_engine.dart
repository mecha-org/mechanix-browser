/// A search engine the address bar can send queries to. Like Chromium's
/// TemplateURL, [urlTemplate] holds a `{searchTerms}` placeholder.
class SearchEngine {
  final String id;
  final String name;
  final String urlTemplate;

  /// Bundled icon, so it shows offline and before the site was ever visited.
  final String iconAsset;

  const SearchEngine({
    required this.id,
    required this.name,
    required this.urlTemplate,
    required this.iconAsset,
  });

  /// The results page for [terms]. Spaces become `+`, as in Chromium.
  String searchUrl(String terms) => urlTemplate.replaceFirst(
    '{searchTerms}',
    Uri.encodeQueryComponent(terms),
  );

  static const google = SearchEngine(
    id: 'google',
    name: 'Google',
    urlTemplate: 'https://www.google.com/search?q={searchTerms}',
    iconAsset: 'assets/images/search_engines/google.png',
  );

  /// The engines the user can choose from (Chromium's prepopulated list).
  static const all = [
    google,
    SearchEngine(
      id: 'duckduckgo',
      name: 'DuckDuckGo',
      urlTemplate: 'https://duckduckgo.com/?q={searchTerms}',
      iconAsset: 'assets/images/search_engines/duckduckgo.png',
    ),
    SearchEngine(
      id: 'bing',
      name: 'Bing',
      urlTemplate: 'https://www.bing.com/search?q={searchTerms}',
      iconAsset: 'assets/images/search_engines/bing.png',
    ),
    SearchEngine(
      id: 'brave',
      name: 'Brave Search',
      urlTemplate: 'https://search.brave.com/search?q={searchTerms}',
      iconAsset: 'assets/images/search_engines/brave.png',
    ),
    SearchEngine(
      id: 'ecosia',
      name: 'Ecosia',
      urlTemplate: 'https://www.ecosia.org/search?q={searchTerms}',
      iconAsset: 'assets/images/search_engines/ecosia.png',
    ),
  ];

  static const fallback = google;

  /// The engine with [id], or [fallback] when [id] is null or unknown.
  static SearchEngine byId(String? id) =>
      all.firstWhere((engine) => engine.id == id, orElse: () => fallback);
}
