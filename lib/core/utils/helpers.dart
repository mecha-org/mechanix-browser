/// Normalizes a URL for consistent comparison by standardizing scheme/host casing and stripping trailing slashes.
String normalizeUrl(String url) {
  final parsed = Uri.tryParse(url.trim());
  if (parsed == null) {
    return url.trim().replaceAll(RegExp(r'/$'), '').toLowerCase();
  }
  return parsed.toString().replaceAll(RegExp(r'/$'), '').toLowerCase();
}

/// Schemes whose URLs have no host part but can still be opened directly.
const _hostlessSchemes = {'about', 'data', 'file', 'view-source'};

/// Whether [input] is a complete URL that can be loaded as is, rather than a
/// bare host to complete with a scheme or a search query.
///
/// Unlike [Uri.isAbsolute], this accepts URLs with a `#fragment`. It rejects
/// `host:port` input such as `localhost:8765/page`, which [Uri] parses as the
/// scheme `localhost`.
bool isCompleteUrl(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null || !uri.hasScheme) return false;
  return uri.host.isNotEmpty || _hostlessSchemes.contains(uri.scheme);
}
