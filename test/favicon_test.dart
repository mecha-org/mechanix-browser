import 'dart:async';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mechanix_browser/core/database/app_database.dart';
import 'package:mechanix_browser/core/services/favicon_fetcher.dart';
import 'package:mechanix_browser/features/browser/data/repositories/favicon_repository.dart';
import 'package:mechanix_browser/features/browser/data/repositories/history_repository_impl.dart';
import 'package:mechanix_browser/features/browser/presentation/widgets/site_icon.dart';
import 'package:webview_cef/webview_cef.dart';

/// A 1x1 transparent PNG.
final pixel = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

Uint8List png(int tag) => Uint8List.fromList([...pixel, tag]);

void main() {
  late AppDatabase db;
  late HistoryRepositoryImpl history;
  late Set<String> bookmarked;
  late FaviconRepository icons;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    history = HistoryRepositoryImpl(db: db);
    bookmarked = {};
    icons = FaviconRepository(db: db, isBookmarked: bookmarked.contains);
  });
  tearDown(() => db.close());

  Future<void> save(String page, String icon, {int tag = 1}) => icons.saveIcon(
    pageUrl: page,
    iconUrl: icon,
    png: png(tag),
    width: 64,
    height: 64,
  );

  group('FaviconRepository', () {
    test('stores an icon once and maps pages to it', () async {
      await save('https://a.example/1', 'https://a.example/icon.png');
      expect(
        await icons.setPageIcon(
          'https://a.example/2',
          'https://a.example/icon.png',
        ),
        isTrue,
      );
      expect(await icons.iconFor('https://a.example/1'), png(1));
      expect(await icons.iconFor('https://a.example/2'), png(1));
      expect(await db.select(db.favicons).get(), hasLength(1));
      expect(await icons.iconFor('https://b.example/'), isNull);
      expect(
        await icons.setPageIcon('https://b.example/', 'https://b/none.png'),
        isFalse,
      );
    });

    test('a newer download replaces the image for every page', () async {
      await save('https://a.example/1', 'https://a.example/icon.png');
      await icons.setPageIcon(
        'https://a.example/2',
        'https://a.example/icon.png',
      );
      await icons.iconFor('https://a.example/2'); // cached
      await save('https://a.example/1', 'https://a.example/icon.png', tag: 2);
      expect(await icons.iconFor('https://a.example/2'), png(2));
    });

    test('changes bump the revision', () async {
      final before = icons.revision.value;
      await save('https://a.example/', 'https://a.example/icon.png');
      expect(icons.revision.value, greaterThan(before));
    });

    test('icons outlive history only for bookmarked pages', () async {
      await history.addVisit('https://kept.example/');
      await save('https://kept.example/', 'https://kept.example/i.png');
      await save('https://gone.example/', 'https://gone.example/i.png');
      await save('https://saved.example/', 'https://saved.example/i.png');
      bookmarked.add('https://saved.example/');

      expect(await icons.deleteUnused(), 1);
      expect(await icons.iconFor('https://gone.example/'), isNull);
      expect(await icons.iconFor('https://kept.example/'), isNotNull);
      expect(await icons.iconFor('https://saved.example/'), isNotNull);
      expect(
        (await db.select(db.favicons).get()).map((f) => f.iconUrl),
        unorderedEquals([
          'https://kept.example/i.png',
          'https://saved.example/i.png',
        ]),
      );

      // Clearing history leaves only the bookmarked page's icon.
      await history.clearHistory();
      await icons.deleteUnused();
      expect(await icons.iconFor('https://kept.example/'), isNull);
      expect(await icons.iconFor('https://saved.example/'), isNotNull);
    });
  });

  group('faviconCandidates', () {
    test('keeps web and data URLs in order, without repeats, at most 4', () {
      expect(
        faviconCandidates('https://a.example/p', [
          'https://a.example/1.png',
          'javascript:alert(1)',
          'https://a.example/1.png',
          'data:image/png;base64,AAAA',
          'https://a.example/2.png',
          'https://a.example/3.png',
          'https://a.example/4.png',
        ]),
        [
          'https://a.example/1.png',
          'data:image/png;base64,AAAA',
          'https://a.example/2.png',
          'https://a.example/3.png',
        ],
      );
    });

    test("falls back to the site's /favicon.ico", () {
      expect(faviconCandidates('https://a.example:8080/p?q=1#f', []), [
        'https://a.example:8080/favicon.ico',
      ]);
      expect(faviconCandidates('about:blank', []), isEmpty);
    });
  });

  group('FaviconFetcher', () {
    late DateTime now;
    late FaviconFetcher fetcher;
    late List<String> downloads;

    setUp(() {
      now = DateTime(2026, 12, 17);
      fetcher = FaviconFetcher(
        icons,
        devicePixelRatio: () => 2,
        clock: () => now,
      );
      downloads = [];
    });

    /// Serves [sizes] (icon URL -> width), or nothing for other URLs.
    FaviconDownloader serve(Map<String, int> sizes) =>
        (url, {required maxSize}) async {
          downloads.add(url);
          expect(maxSize, 64); // 32 logical pixels at 2x
          final width = sizes[url];
          return width == null
              ? null
              : WebviewImage(png: png(width), width: width, height: width);
        };

    test('keeps the largest icon, stopping once one is big enough', () async {
      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://a.example/',
        iconUrls: [
          'https://a/16.png',
          'https://a/broken',
          'https://a/64.png',
          'https://a/32.png',
        ],
        download: serve({
          'https://a/16.png': 16,
          'https://a/64.png': 64,
          'https://a/32.png': 32,
        }),
      );
      expect(downloads, [
        'https://a/16.png',
        'https://a/broken',
        'https://a/64.png',
      ]);
      expect(await icons.iconFor('https://a.example/'), png(64));
    });

    test('also stores the icon for where the navigation started', () async {
      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://www.google.com/',
        alsoFor: ['google.com', 'https://google.com'],
        iconUrls: ['https://www.google.com/i.png'],
        download: serve({'https://www.google.com/i.png': 64}),
      );
      for (final url in [
        'https://www.google.com/',
        'google.com',
        'https://google.com',
      ]) {
        expect(await icons.iconFor(url), png(64), reason: url);
      }

      // A recent icon is reused for new start URLs too.
      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://www.google.com/',
        alsoFor: ['www.google.com'],
        iconUrls: ['https://www.google.com/i.png'],
        download: serve({}),
      );
      expect(await icons.iconFor('www.google.com'), png(64));
    });

    test('reuses a recent icon without downloading', () async {
      await save('https://a.example/1', 'https://a/i.png');
      final row = await db.select(db.favicons).getSingle();
      now = DateTime.fromMillisecondsSinceEpoch(
        row.lastUpdated,
      ).add(const Duration(days: 1));

      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://a.example/2',
        iconUrls: ['https://a/i.png'],
        download: serve({'https://a/i.png': 64}),
      );
      expect(downloads, isEmpty);
      expect(await icons.iconFor('https://a.example/2'), png(1));
    });

    test('fetches an icon again once it is old', () async {
      await save('https://a.example/', 'https://a/i.png');
      final row = await db.select(db.favicons).getSingle();
      now = DateTime.fromMillisecondsSinceEpoch(
        row.lastUpdated,
      ).add(FaviconFetcher.maxAge);

      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://a.example/',
        iconUrls: ['https://a/i.png'],
        download: serve({'https://a/i.png': 64}),
      );
      expect(downloads, ['https://a/i.png']);
      expect(await icons.iconFor('https://a.example/'), png(64));
    });

    test('a newer request in the same tab wins', () async {
      final firstDownload = Completer<WebviewImage?>();
      final first = fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://old.example/',
        iconUrls: ['https://old/i.png'],
        download: (url, {required maxSize}) => firstDownload.future,
      );
      await fetcher.fetch(
        key: 'tab',
        pageUrl: 'https://new.example/',
        iconUrls: ['https://new/i.png'],
        download: serve({'https://new/i.png': 64}),
      );
      firstDownload.complete(WebviewImage(png: png(9), width: 64, height: 64));
      await first;
      expect(await icons.iconFor('https://old.example/'), isNull);
      expect(await icons.iconFor('https://new.example/'), png(64));
    });
  });

  group('SiteIcon', () {
    Widget host(String pageUrl) => RepositoryProvider.value(
      value: icons,
      child: MaterialApp(
        home: SiteIcon(pageUrl: pageUrl, size: 24, fallback: const Text('A')),
      ),
    );

    testWidgets('shows the fallback until the icon arrives', (tester) async {
      await tester.pumpWidget(host('https://a.example/'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.text('A'), findsOneWidget);
      expect(find.byType(Image), findsNothing);

      await tester.runAsync(
        () => save('https://a.example/', 'https://a.example/i.png'),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('A'), findsNothing);
    });
  });
}
