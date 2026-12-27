import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:violet/component/hitomi/hitomi.dart';
import 'package:violet/component/hitomi/hitomi_provider.dart';
import 'package:violet/pages/viewer/image/online_image_placeholder.dart';
import 'package:violet/script/script_manager.dart';

void main() {
  test('known page height survives network image remount', () {
    expect(
      onlineImagePlaceholderHeight(cachedHeight: 1800, estimatedHeight: 300),
      1800,
    );
  });

  test('held scrolling height wins until the gesture ends', () {
    expect(
      onlineImagePlaceholderHeight(
        heldHeight: 300,
        cachedHeight: 1800,
        estimatedHeight: 1000,
      ),
      300,
    );
  });

  test('estimate is used before any real image height is available', () {
    expect(
      onlineImagePlaceholderHeight(cachedHeight: 0, estimatedHeight: 1250),
      1250,
    );
  });

  test('unseen page uses nearby known heights when available', () {
    final known = [0.0, 900.0, 0.0, 1100.0, 1200.0, 0.0];
    expect(nearestKnownImageHeight(heights: known, index: 2), 1100);
    expect(
      onlineImagePlaceholderHeight(
        cachedHeight: 0,
        estimatedHeight: 0,
        neighborHeight: 1100,
      ),
      1100,
    );
  });

  test('no known neighboring pages leaves the normal 300px fallback', () {
    expect(nearestKnownImageHeight(heights: [0, 0, 0], index: 1), isNull);
    expect(
      onlineImagePlaceholderHeight(cachedHeight: 0, estimatedHeight: 0),
      300,
    );
  });

  test('invalid heights fall back to a finite placeholder', () {
    expect(
      onlineImagePlaceholderHeight(
        heldHeight: double.nan,
        cachedHeight: double.infinity,
        estimatedHeight: -1,
      ),
      300,
    );
  });

  test(
    'HitomiImageResolver parses per-page dimensions alongside URLs and skips empty hashes',
    () {
      const ggText = '''
var gg = {
  m: function(g) {
    var o = 0;
    switch (g) {
      case 42: o = 1; break;
    }
    return o;
  },
  b: '123456/'
};
''';
      const galleryJs = '''
var galleryinfo = {
  "id": "999",
  "title": "A; title with; semicolons",
  "language": "korean",
  "files": [
    {"hash": "0123456789abcdef0123456789abcdef", "width": 1000, "height": 1500},
    {"hash": "", "width": 999, "height": 999},
    {"hash": "fedcba9876543210fedcba9876543210", "width": 800, "height": 1200},
    {"hash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "width": 0, "height": 1000}
  ]
};
''';

      final parsed = HitomiImageResolver.parseImageList(
        ggText: ggText,
        galleryJs: galleryJs,
      );
      expect(parsed.urls.length, 3);
      expect(parsed.imageSizes, [(1000, 1500), (800, 1200), null]);
    },
  );

  test(
    'HitomiImageProvider uses cached imageSizes without extra galleryinfo or thumbnail lookups',
    () async {
      var rawInfoCalls = 0;
      final provider = HitomiImageProvider(
        const ImageList(
          urls: ['https://example.test/0.webp', 'https://example.test/1.webp'],
          bigThumbnails: ['https://example.test/b0.webp'],
          smallThumbnails: null,
          imageSizes: [(1000, 1500), (800, 1000)],
        ),
        '999',
        getGalleryInfoRaw: (_) async {
          rawInfoCalls++;
          return null;
        },
      );

      expect(await provider.getEstimatedImageHeight(0, 400), 600);
      expect(await provider.getEstimatedImageHeight(1, 400), 500);
      expect(await provider.getOriginalImageHeight(0), 1500);
      expect(await provider.getOriginalImageHeight(1), 1000);
      expect(await provider.getEstimatedImageHeight(2, 400), -1);
      expect(await provider.getOriginalImageHeight(-1), -1);
      expect(rawInfoCalls, 0);
    },
  );

  test(
    'HitomiImageProvider fallback parses galleryinfo once for concurrent pages and keeps per-page heights',
    () async {
      var rawInfoCalls = 0;
      final gate = Completer<String?>();
      final provider = HitomiImageProvider(
        const ImageList(
          urls: [
            'https://example.test/0.webp',
            'https://example.test/1.webp',
            'https://example.test/2.webp',
          ],
          bigThumbnails: ['https://example.test/b0.webp'],
        ),
        '999',
        getGalleryInfoRaw: (_) {
          rawInfoCalls++;
          return gate.future;
        },
      );

      final pending = Future.wait([
        provider.getOriginalImageHeight(0),
        provider.getOriginalImageHeight(1),
        provider.getOriginalImageHeight(2),
      ]);
      gate.complete('''
var galleryinfo = {
  "title": "Test; title",
  "files": [
    {"hash": "aaa", "height": 1100},
    {"hash": "", "height": 9999},
    {"hash": "bbb", "height": 1400},
    {"hash": "ccc", "height": 1800}
  ]
};
''');

      expect(await pending, [1100.0, 1400.0, 1800.0]);
      // Subsequent lookups hit the in-memory cache without re-fetching.
      expect(await provider.getOriginalImageHeight(0), 1100.0);
      expect(await provider.getOriginalImageHeight(2), 1800.0);
      expect(rawInfoCalls, 1);
    },
  );
}
