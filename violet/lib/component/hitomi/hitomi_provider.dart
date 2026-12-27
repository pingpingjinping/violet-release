// This source code is a part of Project Violet.
// Copyright (C) 2020-2024. violet-team. Licensed under the Apache-2.0 License.

import 'dart:convert';

import 'package:image_size_getter/image_size_getter.dart';
import 'package:violet/component/hitomi/hitomi.dart';
import 'package:violet/component/image_provider.dart';
import 'package:violet/network/wrapper.dart' as http;
import 'package:violet/script/script_manager.dart';

class HitomiImageProvider extends VioletImageProvider {
  ImageList imageList;
  String id;
  final Future<String?> Function(String id) _getGalleryInfoRaw;
  Future<void>? _pendingAutomaticRefresh;
  Future<void>? _pendingHeightLoad;
  DateTime? _lastAutomaticRefresh;

  HitomiImageProvider(
    this.imageList,
    this.id, {
    Future<String?> Function(String id)? getGalleryInfoRaw,
  }) : _getGalleryInfoRaw =
           getGalleryInfoRaw ?? ScriptManager.getGalleryInfoRaw;

  @override
  Future<void> init() async {}

  @override
  Future<List<String>> getSmallImagesUrl() async {
    return imageList.smallThumbnails ?? [];
  }

  @override
  Future<String> getThumbnailUrl() async {
    return imageList.bigThumbnails[0];
  }

  @override
  Future<Map<String, String>> getHeader(int page) async {
    // return {
    //   "Referer": 'https://hitomi.la/reader/1234.html',
    //   'accept': HttpWrapper.accept,
    //   'user-agent': HttpWrapper.userAgent,
    // };

    return await ScriptManager.runHitomiGetHeaderContent(id);
  }

  @override
  Future<String> getImageUrl(int page) async {
    return imageList.urls[page];
  }

  @override
  bool canGetImageUrlSync() => true;

  @override
  String getImageUrlSync(int page) => imageList.urls[page];

  @override
  int length() {
    return imageList.urls.length;
  }

  List<double>? _heightCache;
  List<double>? _estimatedCache;

  @override
  Future<double> getEstimatedImageHeight(int page, double baseWidth) async {
    if (page < 0 || page >= imageList.urls.length) {
      return -1;
    }

    // Reuse exact page dimensions already parsed from galleryinfo instead of
    // fetching and decoding a separate thumbnail for every viewed page.
    final sizes = imageList.imageSizes;
    if (sizes != null && page < sizes.length) {
      final size = sizes[page];
      if (size != null && size.$1 > 0 && size.$2 > 0) {
        return size.$2 * baseWidth / size.$1;
      }
    }

    if (imageList.smallThumbnails == null ||
        imageList.smallThumbnails!.length <= page) {
      return -1;
    }

    if (_estimatedCache == null ||
        _estimatedCache!.length != imageList.smallThumbnails!.length) {
      _estimatedCache = List<double>.filled(
        imageList.smallThumbnails!.length,
        0,
      );
    } else if (_estimatedCache![page] != 0) {
      return _estimatedCache![page];
    }

    final header = await getHeader(page);
    final image = (await http.get(
      imageList.smallThumbnails![page],
      headers: header,
    )).bodyBytes;
    Size? thumbSize;

    try {
      thumbSize = ImageSizeGetter.getSize(MemoryInput(image));
    } catch (e) {
      thumbSize = null;
    }

    // w1:h1=w2:h2
    // w1h2=h1w2
    // h2=h1w2/w1
    return _estimatedCache![page] =
        thumbSize != null && thumbSize.width > 0 && thumbSize.height > 0
        ? thumbSize.height * baseWidth / thumbSize.width
        : -1;
  }

  /*
    https://ltn.gold-usergeneratedcontent.net/common.js의 get_gg함수는 30분에 한 번씩 호출된다.
    이에 따라 get_gg에 의해 로드되는 gg.js는 적어도 30분에 한 번씩 재구성됨을 
    추론할 수 있다.
   */
  @override
  bool isRefreshable() {
    return true;
  }

  @override
  Future<void> refresh() async {
    _replaceImageList(await HitomiManager.getImageList(id));
  }

  Future<String> refreshImageUrlForAutomaticRetry(
    int page,
    String oldUrl,
  ) async {
    if (imageList.urls[page] != oldUrl) return imageList.urls[page];

    // Several pages can fail on the same stale routing data. Share a recent
    // gallery lookup rather than fetching gg.js separately for every page.
    final pending = _pendingAutomaticRefresh;
    final last = _lastAutomaticRefresh;
    if (pending != null) {
      await pending;
    } else if (last == null ||
        DateTime.now().difference(last) >= const Duration(seconds: 5)) {
      await (_pendingAutomaticRefresh = _refreshForCurrentPageCount()
          .whenComplete(() {
            _pendingAutomaticRefresh = null;
            _lastAutomaticRefresh = DateTime.now();
          }));
    }
    return imageList.urls[page];
  }

  Future<void> _refreshForCurrentPageCount() async {
    final next = await HitomiManager.getImageList(
      id,
    ).timeout(const Duration(seconds: 8));
    // The open viewer keeps its original page indices for the whole session.
    if (next.urls.length != imageList.urls.length) {
      throw StateError('Hitomi page count changed during recovery for $id');
    }
    _replaceImageList(next);
  }

  void _replaceImageList(ImageList next) {
    if (next.urls.isEmpty || next.bigThumbnails.isEmpty) {
      throw StateError('Hitomi image list refresh returned empty for $id');
    }

    // Replace the cached list only after a complete refresh succeeds.
    // Otherwise a transient network failure would leave this provider at
    // 0 pages until the whole app is restarted.
    imageList = next;
    _heightCache = null;
    _estimatedCache = null;
    _pendingHeightLoad = null;
  }

  @override
  Future<void> refreshPartial(List<bool> target) async {
    if (imageList.urls.length != target.length) {
      await refresh();
      return;
    }

    final turls = await HitomiManager.getImageList(id);
    if (turls.urls.isEmpty || turls.bigThumbnails.isEmpty) {
      throw StateError('Hitomi partial refresh returned empty for $id');
    }
    if (turls.urls.length != imageList.urls.length) {
      await refresh();
      return;
    }

    for (var i = 0; i < turls.urls.length; i++) {
      if (target[i]) imageList.urls[i] = turls.urls[i];
    }
  }

  @override
  Future<double> getOriginalImageHeight(int page) async {
    if (page < 0 || page >= imageList.urls.length) {
      return -1;
    }

    final sizes = imageList.imageSizes;
    if (sizes != null && page < sizes.length) {
      final size = sizes[page];
      if (size != null && size.$2 > 0) {
        return size.$2.toDouble();
      }
    }

    final pageCount = imageList.urls.length;
    if (_heightCache != null && _heightCache!.length == pageCount) {
      return _heightCache![page];
    }

    await (_pendingHeightLoad ??= _loadOriginalHeights(pageCount).whenComplete(
      () {
        _pendingHeightLoad = null;
      },
    ));
    if (_heightCache == null || page >= _heightCache!.length) {
      return -1;
    }
    return _heightCache![page];
  }

  Future<void> _loadOriginalHeights(int pageCount) async {
    final heights = List<double>.filled(pageCount, -1);
    final info = await _getGalleryInfoRaw(id);
    if (info == null) {
      _heightCache = heights;
      return;
    }

    try {
      final content = info
          .replaceFirst('var galleryinfo = ', '')
          .replaceFirst(RegExp(r';\s*$'), '');
      final json = jsonDecode(content);
      final files = json is Map<String, dynamic> ? json['files'] : null;
      if (files is List) {
        var index = 0;
        for (final file in files) {
          if (file is! Map) continue;
          final hash = file['hash'];
          if (hash is String && hash.isEmpty) continue;
          if (index >= pageCount) break;
          final height = file['height'];
          final parsed = height is num
              ? height.toDouble()
              : height is String
              ? double.tryParse(height.trim())
              : null;
          if (parsed != null && parsed > 0) {
            heights[index] = parsed;
          }
          index++;
        }
      }
    } catch (_) {
      // Leave unknown heights at -1 instead of failing viewer layout.
    }
    _heightCache = heights;
  }
}
