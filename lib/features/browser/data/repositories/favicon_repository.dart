import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:mechanix_browser/core/database/app_database.dart';
import 'package:mechanix_browser/core/services/bookmark_service.dart';
import 'package:mechanix_browser/core/services/database_service.dart';

/// Site icons, stored as Chromium does: each icon once (`favicons`), and the
/// icon each page shows (`icon_mapping`), keyed by page URL.
///
/// Icons live as long as their page is in history or bookmarked:
/// [deleteUnused] drops the rest after history or bookmarks shrink.
///
/// [revision] changes whenever icons change, so widgets showing them can
/// look again; lookups are cached in memory.
class FaviconRepository {
  FaviconRepository({
    AppDatabase? db,
    bool Function(String pageUrl)? isBookmarked,
  }) : _givenDb = db,
       _isBookmarked =
           isBookmarked ?? ((url) => BookmarkService.model.isBookmarked(url));

  final AppDatabase? _givenDb;

  /// Looked up on first use, so the repository can be made before the
  /// database is open.
  late final AppDatabase _db = _givenDb ?? DatabaseService.db;
  final bool Function(String pageUrl) _isBookmarked;

  /// Bumped after every change to stored icons.
  final ValueNotifier<int> revision = ValueNotifier(0);

  /// Page URL -> its icon's PNG (null: none stored), most recently used last.
  final _cache = <String, Uint8List?>{};
  static const _cacheSize = 200;

  /// The icon [pageUrl] shows, as PNG, or null if it has none.
  Future<Uint8List?> iconFor(String pageUrl) async {
    if (_cache.containsKey(pageUrl)) {
      final png = _cache.remove(pageUrl);
      return _cache[pageUrl] = png;
    }
    final query = _db.select(_db.favicons).join([
      innerJoin(
        _db.iconMappings,
        _db.iconMappings.iconId.equalsExp(_db.favicons.id),
      ),
    ])..where(_db.iconMappings.pageUrl.equals(pageUrl));
    final row = await query.getSingleOrNull();
    final png = row?.readTable(_db.favicons).image;
    _cache[pageUrl] = png;
    if (_cache.length > _cacheSize) _cache.remove(_cache.keys.first);
    return png;
  }

  /// When the icon at [iconUrl] was stored, or null if it isn't.
  Future<DateTime?> lastUpdated(String iconUrl) async {
    final row = await (_db.select(
      _db.favicons,
    )..where((f) => f.iconUrl.equals(iconUrl))).getSingleOrNull();
    return row == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(row.lastUpdated);
  }

  /// Makes [pageUrl], and the URLs in [alsoFor] (where its navigation
  /// started, before redirects), show the stored icon at [iconUrl]. False if
  /// that icon isn't stored.
  Future<bool> setPageIcon(
    String pageUrl,
    String iconUrl, {
    Iterable<String> alsoFor = const [],
  }) async {
    final done = await _db.transaction(() async {
      final icon = await (_db.select(
        _db.favicons,
      )..where((f) => f.iconUrl.equals(iconUrl))).getSingleOrNull();
      if (icon == null) return false;
      await _mapAll({pageUrl, ...alsoFor}, icon.id);
      return true;
    });
    if (done) _changed({pageUrl, ...alsoFor});
    return done;
  }

  /// Stores [png] as the icon at [iconUrl] (replacing it) and makes
  /// [pageUrl], and the URLs in [alsoFor], show it.
  Future<void> saveIcon({
    required String pageUrl,
    Iterable<String> alsoFor = const [],
    required String iconUrl,
    required Uint8List png,
    required int width,
    required int height,
    DateTime? now,
  }) async {
    await _db.transaction(() async {
      final iconId = await _db
          .into(_db.favicons)
          .insertReturning(
            FaviconsCompanion.insert(
              iconUrl: iconUrl,
              image: png,
              width: width,
              height: height,
              lastUpdated: (now ?? DateTime.now()).millisecondsSinceEpoch,
            ),
            onConflict: DoUpdate.withExcluded(
              (old, excluded) => FaviconsCompanion.custom(
                image: excluded.image,
                width: excluded.width,
                height: excluded.height,
                lastUpdated: excluded.lastUpdated,
              ),
              target: [_db.favicons.iconUrl],
            ),
          );
      await _mapAll({pageUrl, ...alsoFor}, iconId.id);
    });
    // Other pages may show the same icon.
    _cache.clear();
    revision.value++;
  }

  Future<void> _mapAll(Set<String> pageUrls, int iconId) async {
    for (final pageUrl in pageUrls) {
      await _db
          .into(_db.iconMappings)
          .insertOnConflictUpdate(
            IconMappingsCompanion.insert(pageUrl: pageUrl, iconId: iconId),
          );
    }
  }

  /// Deletes the icons of pages that are neither in history nor bookmarked.
  /// Returns how many pages lost their icon.
  Future<int> deleteUnused() async {
    final deleted = await _db.transaction(() async {
      final orphaned =
          await (_db.selectOnly(_db.iconMappings)
                ..addColumns([_db.iconMappings.pageUrl])
                ..where(
                  _db.iconMappings.pageUrl.isNotInQuery(
                    _db.selectOnly(_db.urls)..addColumns([_db.urls.url]),
                  ),
                ))
              .map((row) => row.read(_db.iconMappings.pageUrl)!)
              .get();
      final unused = [
        for (final url in orphaned)
          if (!_isBookmarked(url)) url,
      ];
      for (var start = 0; start < unused.length; start += _maxIdsPerStatement) {
        final chunk = unused.sublist(
          start,
          (start + _maxIdsPerStatement).clamp(0, unused.length),
        );
        await (_db.delete(
          _db.iconMappings,
        )..where((m) => m.pageUrl.isIn(chunk))).go();
      }
      // Icons no page shows any more.
      await (_db.delete(_db.favicons)..where(
            (f) => f.id.isNotInQuery(
              _db.selectOnly(_db.iconMappings)
                ..addColumns([_db.iconMappings.iconId]),
            ),
          ))
          .go();
      return unused.length;
    });
    if (deleted > 0) {
      _cache.clear();
      revision.value++;
    }
    return deleted;
  }

  /// SQLite limits how many `?` one statement may have; stay well below.
  static const _maxIdsPerStatement = 500;

  void _changed(Set<String> pageUrls) {
    pageUrls.forEach(_cache.remove);
    revision.value++;
  }
}
