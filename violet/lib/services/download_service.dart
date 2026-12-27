import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:violet/services/download_archive.dart';
import 'package:violet/pages/common/toast.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:violet/component/hentai.dart';
import 'package:violet/component/downloadable.dart';
import 'package:violet/context/viewer_context.dart';
import 'package:flutter/services.dart';
import 'package:violet/database/query.dart';
import 'package:violet/database/user/download.dart';
import 'package:violet/database/user/user.dart';
import 'package:synchronized/synchronized.dart';
import 'package:violet/downloader/isolate_downloader.dart';
import 'package:violet/pages/download/download_routine.dart';
import 'package:violet/services/download_work_queue.dart';

class GalleryDownloadProgress extends ChangeNotifier {
  GalleryDownloadProgress(this.item);
  final DownloadItemModel item;
  final Lock metadataWrite = Lock();
  int extracted = 0, total = 0, completed = 0;
  double bytes = 0, bytesPerSecond = 0;
  bool cancelled = false;
  bool streamingExtraction = false;
  DownloadRoutine? routine;
  Future<void>? finished;

  void changed() => notifyListeners();
}

/// Owns downloads independently of page creation, scrolling and widget disposal.
class DownloadService {
  DownloadService._();
  static final instance = DownloadService._();
  static const _screen = MethodChannel('xyz.project.violet/downloadScreen');
  final changes = ValueNotifier<int>(0);
  final completed = ValueNotifier<DownloadItemModel?>(null);
  final stopped = ValueNotifier<DownloadItemModel?>(null);
  final failed = ValueNotifier<DownloadItemModel?>(null);
  final Map<int, GalleryDownloadProgress> _jobs = {};
  final Set<int> _checkingCompletedRecovery = <int>{};
  final Queue<GalleryDownloadProgress> _metadataPending = Queue();
  int _metadataActive = 0;
  bool _viewerListenerAttached = false;
  Future<void>? _initializing;
  final _submission = Lock();
  late final queue = DownloadWorkQueue(
    keepAwake: (enabled) async {
      if (Platform.isIOS || Platform.isAndroid) {
        await _screen.invokeMethod<void>('setKeepAwake', enabled);
      }
    },
  );

  Future<void> initialize() => _initializing ??= _initialize().catchError((
    Object error,
    StackTrace stack,
  ) {
    _initializing = null;
    Error.throwWithStackTrace(error, stack);
  });

  Future<void> _initialize() async {
    final downloader = await IsolateDownloader.getInstance();
    while (!downloader.isReady()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!_viewerListenerAttached) {
      _viewerListenerAttached = true;
      ViewerContext.onlineViewerActive.addListener(_handleOnlineViewerChanged);
    }
    await Download.getInstance();
    final prefs = await SharedPreferences.getInstance();
    queue.setMaxConcurrent(prefs.getInt('gallery_concurrent_downloads') ?? 2);
    final db = await CommonUserDatabase.getInstance();
    final items = (await db.query(
      'SELECT * FROM DownloadItem WHERE State BETWEEN 1 AND 4',
    )).map((row) => DownloadItemModel(result: row));
    for (final item in items) {
      if (item.state() == 1) {
        _start(item);
      } else if (item.state() >= 2 && item.state() <= 4) {
        // Interrupted work remains available for the existing retry/recovery menu.
        item.result = {...item.result, 'State': 6};
        await item.update();
      }
    }
  }

  void _handleOnlineViewerChanged() {
    if (!ViewerContext.hasActiveOnlineViewer) {
      _pumpMetadata();
    }
  }

  GalleryDownloadProgress? progress(int id) => _jobs[id];

  Future<void> setGalleryConcurrentDownloads(int count) async {
    await initialize();
    final next = count.clamp(1, 8);
    await (await SharedPreferences.getInstance()).setInt(
      'gallery_concurrent_downloads',
      next,
    );
    queue.setMaxConcurrent(next);
  }

  Future<List<DownloadItemModel>> items() async {
    await initialize();
    return (await (await Download.getInstance()).getDownloadItems())
        .map((item) => _jobs[item.id()]?.item ?? item)
        .toList();
  }

  Future<bool> isActiveDownload(String url) async {
    await initialize();
    return _hasActiveDownload(url);
  }

  Future<bool> enqueue(String url, {QueryResult? queryResult}) async {
    await initialize();
    return _submission.synchronized(() async {
      if (await _hasActiveDownload(url)) return false;

      // Store preview metadata in the original INSERT. An extra awaited
      // UPDATE after creating State 1 could leave an orphaned queued entry
      // if that update stalls or fails before _start() is called.
      final title = queryResult?.title().toString().trim();
      final previewThumbnail = queryResult?.thumbnail();
      final item = await (await Download.getInstance()).createNew(
        url,
        info: title != null && title.isNotEmpty
            ? '[${queryResult!.id()}] $title'
            : null,
        thumbnail: previewThumbnail is String && previewThumbnail.isNotEmpty
            ? previewThumbnail
            : null,
      );
      item.download = true;
      item.queryResult = queryResult;
      _start(item);
      changes.value++;
      return true;
    });
  }

  Future<bool> _hasActiveDownload(String url) async {
    final escapedUrl = url.replaceAll("'", "''");
    final db = await CommonUserDatabase.getInstance();
    final rows = await db.query(
      "SELECT 1 FROM DownloadItem "
      "WHERE URL='$escapedUrl' AND State BETWEEN 1 AND 4 LIMIT 1",
    );
    return rows.isNotEmpty;
  }

  void retry(DownloadItemModel item, {bool recover = false}) {
    final id = item.id();
    if (queue.contains(id) || _checkingCompletedRecovery.contains(id)) return;

    // Completed items only have ZIP entry references; their loose page files
    // were intentionally deleted. Do not reset them to Pending and try to
    // extract/download every image again when Recovery is pressed.
    if (recover && item.state() == 0) {
      _checkingCompletedRecovery.add(id);
      unawaited(
        _checkCompletedRecovery(
          item,
        ).whenComplete(() => _checkingCompletedRecovery.remove(id)),
      );
      return;
    }

    item.result = {...item.result, 'State': 1};
    _start(item, recover: recover, isRetry: true);
    changes.value++;
  }

  Future<void> _checkCompletedRecovery(DownloadItemModel item) async {
    try {
      final intact = await DownloadArchive.isComplete(item.rawFiles());
      if (intact) {
        showToast(
          level: ToastLevel.check,
          message: '완료된 ZIP이 정상입니다. 다시 다운로드하지 않았습니다.',
        );
      } else {
        // A corrupt/missing ZIP cannot be reconstructed from the removed loose
        // originals. Do not silently start a complete redownload or destroy
        // existing archive references; Retry is the explicit fallback.
        showToast(
          level: ToastLevel.warning,
          message: 'ZIP이 없거나 손상되었습니다. 전체 재다운로드는 다시 시도를 사용하세요.',
        );
      }
    } catch (error) {
      debugPrint('Completed ZIP Recovery verification failed: $error');
      showToast(
        level: ToastLevel.warning,
        message: 'ZIP 확인에 실패했습니다. 다시 시도를 사용하세요.',
      );
    }
  }

  void _start(
    DownloadItemModel item, {
    bool recover = false,
    bool isRetry = false,
  }) {
    if (queue.contains(item.id())) return;
    final job = GalleryDownloadProgress(item);
    _jobs[item.id()] = job;
    job.finished = queue.submit(item.id(), () => _run(job, recover, isRetry));
    _metadataPending.add(job);
    _pumpMetadata();
    // Failures are stored in the item, so callers do not need to await completion.
    unawaited(
      job.finished!.catchError((Object error) {
        debugPrint('Download failed: $error');
      }),
    );
  }

  /// Resolve titles and covers without waiting for a gallery download slot.
  /// Metadata requests are limited independently of image downloads.
  void _pumpMetadata() {
    if (ViewerContext.hasActiveOnlineViewer) return;
    while (_metadataActive < 2 && _metadataPending.isNotEmpty) {
      final job = _metadataPending.removeFirst();
      _metadataActive++;
      unawaited(
        _primeMetadata(job).whenComplete(() {
          _metadataActive--;
          _pumpMetadata();
        }),
      );
    }
  }

  bool _canUpdatePendingMetadata(GalleryDownloadProgress job) {
    return !job.cancelled &&
        _jobs[job.item.id()] == job &&
        job.item.state() == 1 &&
        !queue.activeIds.contains(job.item.id());
  }

  Future<void> _savePendingMetadata(
    GalleryDownloadProgress job,
    Map<String, dynamic> fields,
  ) async {
    if (fields.isEmpty) return;
    await job.metadataWrite.synchronized(() async {
      if (!_canUpdatePendingMetadata(job)) return;
      job.item.result = {...job.item.result, ...fields};
      await job.item.update();
      job.changed();
      changes.value++;
    });
  }

  Future<void> _primeMetadata(GalleryDownloadProgress job) async {
    if (!_canUpdatePendingMetadata(job)) return;
    try {
      final item = job.item;
      final search = item.queryResult == null
          ? await HentaiManager.idSearch(item.url())
          : null;
      var target = item.queryResult;
      if (target == null && search != null && search.results.isNotEmpty) {
        target = search.results.first;
      }
      if (target == null || !_canUpdatePendingMetadata(job)) return;
      item.queryResult = target;

      final title = target.title().toString().trim();
      if (title.isNotEmpty && (item.info() == null || item.info()!.isEmpty)) {
        await _savePendingMetadata(job, {'Info': '[${target.id()}] $title'});
      }

      if (!_canUpdatePendingMetadata(job) || item.thumbnailHeader() != null) {
        return;
      }

      // Reuse the app's existing provider for the cover and its HTTP headers,
      // without expanding all page download URLs ahead of the queue.
      try {
        final provider = await HentaiManager.getImageProvider(target);
        await provider.init();
        final thumbnail = await provider.getThumbnailUrl();
        if (thumbnail.isEmpty || !_canUpdatePendingMetadata(job)) return;
        final headers = await provider.getHeader(0);
        await _savePendingMetadata(job, {
          'Thumbnail': thumbnail,
          'ThumbnailHeader': jsonEncode(headers),
        });
      } catch (_) {
        final cached = target.thumbnail();
        if (cached is String && cached.isNotEmpty) {
          await _savePendingMetadata(job, {'Thumbnail': cached});
        }
      }
    } catch (error) {
      debugPrint('Could not prefetch queued gallery metadata: $error');
    }
  }

  Future<void> _run(
    GalleryDownloadProgress job,
    bool recover,
    bool isRetry,
  ) async {
    if (job.cancelled) return;
    final routine = DownloadRoutine(
      job.item,
      job.changed,
      job.changed,
      shouldCancel: () => job.cancelled,
    );
    job.routine = routine;
    final clock = Stopwatch()..start();
    var lastTime = 0;
    var lastBytes = 0.0;
    final timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final now = clock.elapsedMilliseconds;
      final elapsed = now - lastTime;
      if (elapsed > 0)
        job.bytesPerSecond = (job.bytes - lastBytes) * 1000 / elapsed;
      lastBytes = job.bytes;
      lastTime = now;
      job.changed();
    });
    try {
      await job.metadataWrite.synchronized(() async {
        // Metadata prefetch may have updated the pending item's fields.
        routine.result = Map<String, dynamic>.from(job.item.result);
        await job.item.update();
        await routine.selectExtractor();
      });
      // Fresh downloads overlap address extraction with image downloads.
      // Explicit Retry preserves full extraction; Recovery uses saved paths.
      final streamFresh =
          !recover &&
          !isRetry &&
          (job.item.files() == null || job.item.files()!.isEmpty);
      job.streamingExtraction = streamFresh;
      var pendingStreamingDownloads = 0;
      final downloader = streamFresh
          ? await IsolateDownloader.getInstance()
          : null;
      var startedDownload = false;

      void complete() => job.completed++;
      void bytes(double value) => job.bytes += value;
      void error(String message) => job.completed++;
      Future<void> wait() async {
        while (!job.cancelled && job.completed < job.total) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      // Cancellation removes isolate tasks without calling their completion
      // callbacks. Never wait forever for a cancelled streaming download.
      Future<void> waitForStreamingDownloads() async {
        while (!job.cancelled && pendingStreamingDownloads > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      Future<void> enqueueAsExtracted(DownloadTask task) async {
        if (job.cancelled) return;
        final path = task.downloadPath!;
        final existing = File(path);
        if (await existing.exists() && await existing.length() >= 5) {
          job.completed++;
          return;
        }
        pendingStreamingDownloads++;
        task.startCallback = () {};
        task.sizeCallback = (_) {};
        task.downloadCallback = bytes;
        task.completeCallback = () {
          complete();
          pendingStreamingDownloads--;
        };
        task.errorCallback = (message) {
          error(message);
          pendingStreamingDownloads--;
        };
        downloader!.appendTask(task);
        routine.submittedTaskIds.add(task.taskId);
        if (!startedDownload) {
          startedDownload = true;
          await routine.setDownloading();
        }
      }

      await routine.createTasks(
        recover: recover,
        onTask: streamFresh ? enqueueAsExtracted : null,
        progressCallback: (current, total) async {
          job.extracted = current;
          job.total = total;
        },
      );
      job.streamingExtraction = false;
      if (job.cancelled) return;
      if (job.item.state() >= 5) {
        if (streamFresh) await waitForStreamingDownloads();
        return;
      }
      if (await routine.checkNothingToDownload()) return;
      await routine.extractFilePath();
      job.total = routine.tasks!.length;
      if (streamFresh) {
        // Do not mark a gallery complete before extraction and every
        // already-submitted image download have both finished.
        await waitForStreamingDownloads();
      } else {
        job.completed = 0;
      }

      // Reuse valid files on all paths. Streaming starts downloads during
      // extraction; Recovery resolves only missing URLs before this check.
      final missing = await routine.checkDownloadFiles();
      if (job.cancelled) return;
      job.completed = job.total - missing.length;
      if (missing.isNotEmpty) {
        await routine.retryInvalidDownloadFiles(
          missing,
          completeCallback: complete,
          downloadCallback: bytes,
          errorCallback: error,
        );
        await wait();
      }
      for (var attempt = 0; attempt < 2 && !job.cancelled; attempt++) {
        final invalid = await routine.checkDownloadFiles();
        if (job.cancelled) return;
        if (invalid.isEmpty) break;
        job.completed = job.total - invalid.length;
        await routine.retryInvalidDownloadFiles(
          invalid,
          completeCallback: complete,
          downloadCallback: bytes,
          errorCallback: error,
        );
        await wait();
      }
      if (job.cancelled) return;
      if ((await routine.checkDownloadFiles()).isNotEmpty) {
        await routine.setFailed('일부 페이지를 받지 못했습니다. 재시도하면 누락된 페이지를 받습니다.');
      } else {
        await routine.setDownloadComplete();
        if (!job.cancelled) completed.value = job.item;
      }
    } catch (error) {
      if (!job.cancelled) await routine.setFailed(error.toString());
    } finally {
      timer.cancel();
      clock.stop();
      job.routine = null;
      job.bytesPerSecond = 0;
      job.changed();

      if (!job.cancelled) {
        final state = job.item.state();
        if (state == 6) {
          stopped.value = job.item;
        } else if (state == 5) {
          failed.value = job.item;
        }
      }

      changes.value++;
    }
  }

  Future<void> delete(DownloadItemModel item) async {
    final job = _jobs[item.id()];
    if (job != null && queue.contains(item.id())) {
      job.cancelled = true;
      queue.cancelPending(item.id());
      final taskIds = job.routine?.submittedTaskIds;
      if (taskIds != null) {
        final downloader = await IsolateDownloader.getInstance();
        for (final id in taskIds) {
          downloader.cancel(id);
        }
      }
      await job.finished;
    }
    if (item.state() == 0) {
      await DownloadArchive.deleteSources(item.rawFiles());
    }
    await item.delete();
    _jobs.remove(item.id());
    await (await Download.getInstance()).refresh();
    changes.value++;
  }
}
