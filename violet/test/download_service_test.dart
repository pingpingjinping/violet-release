import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:violet/component/downloadable.dart';
import 'package:violet/context/viewer_context.dart';
import 'package:violet/downloader/isolate_downloader.dart';
import 'package:violet/pages/viewer/viewer_controller.dart';
import 'package:violet/pages/viewer/viewer_page_provider.dart';
import 'package:violet/services/download_work_queue.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Work starts without a download page, runs two galleries and holds the screen until idle',
    () async {
      final wake = <bool>[];
      final first = Completer<void>();
      final second = Completer<void>();
      final firstStarted = Completer<void>();
      final secondStarted = Completer<void>();
      final thirdStarted = Completer<void>();
      final order = <int>[];
      final queue = DownloadWorkQueue(
        keepAwake: (value) async {
          wake.add(value);
        },
      );
      final a = queue.submit(1, () async {
        order.add(1);
        firstStarted.complete();
        await first.future;
      });
      final duplicate = queue.submit(1, () async {
        fail('duplicate gallery ran');
      });
      final b = queue.submit(2, () async {
        order.add(2);
        secondStarted.complete();
        await second.future;
      });
      final c = queue.submit(3, () async {
        order.add(3);
        thirdStarted.complete();
      });

      expect(duplicate, same(a));
      await Future.wait([firstStarted.future, secondStarted.future]);
      expect(order, [1, 2]);
      expect(queue.activeIds, {1, 2});
      expect(queue.pendingCount, 1);
      expect(wake, [true]);

      first.complete();
      await thirdStarted.future;
      expect(order, [1, 2, 3]);
      expect(queue.activeIds.contains(2), true);

      second.complete();
      await Future.wait([a, b, c]);
      await Future<void>.delayed(Duration.zero);
      expect(queue.totalCount, 0);
      expect(wake, [true, false]);
      queue.dispose();
    },
  );

  test(
    'Changing gallery concurrency starts pending work without cancelling active jobs',
    () async {
      final first = Completer<void>();
      final second = Completer<void>();
      final third = Completer<void>();
      final started = <int>[];
      final queue = DownloadWorkQueue(
        keepAwake: (_) async {},
        maxConcurrent: 1,
      );

      final a = queue.submit(1, () async {
        started.add(1);
        await first.future;
      });
      final b = queue.submit(2, () async {
        started.add(2);
        await second.future;
      });
      final c = queue.submit(3, () async {
        started.add(3);
        await third.future;
      });

      await Future<void>.delayed(Duration.zero);
      expect(started, [1]);
      expect(queue.pendingCount, 2);

      queue.setMaxConcurrent(3);
      await Future<void>.delayed(Duration.zero);
      expect(started, [1, 2, 3]);
      expect(queue.activeIds, {1, 2, 3});

      queue.setMaxConcurrent(1);
      expect(queue.activeIds.length, 3);
      first.complete();
      second.complete();
      third.complete();
      await Future.wait([a, b, c]);
      queue.dispose();
    },
  );

  test(
    'A failed gallery releases the screen and does not block the next gallery',
    () async {
      final wake = <bool>[];
      var secondRan = false;
      final queue = DownloadWorkQueue(
        keepAwake: (value) async {
          wake.add(value);
        },
      );
      final failed = queue.submit(1, () async {
        throw StateError('failed');
      });
      final checked = expectLater(failed, throwsStateError);
      final next = queue.submit(2, () async {
        secondRan = true;
      });
      await checked;
      await next;
      await Future<void>.delayed(Duration.zero);
      expect(secondRan, true);
      expect(wake, [true, false]);
      queue.dispose();
    },
  );

  test(
    'A request arriving while the screen lock releases is not lost',
    () async {
      final releasing = Completer<void>();
      final release = Completer<void>();
      var firstRelease = true, secondRan = false;
      final wake = <bool>[];
      final queue = DownloadWorkQueue(
        keepAwake: (value) async {
          wake.add(value);
          if (!value && firstRelease) {
            firstRelease = false;
            releasing.complete();
            await release.future;
          }
        },
      );
      await queue.submit(1, () async {});
      await releasing.future;
      final second = queue.submit(2, () async {
        secondRan = true;
      });
      release.complete();
      await second;
      await Future<void>.delayed(Duration.zero);
      expect(secondRan, true);
      expect(wake, [true, false, true, false]);
      queue.dispose();
    },
  );

  test(
    'A stalled screen-lock response cannot block queued downloads',
    () async {
      final wakePending = Completer<void>();
      final started = Completer<void>();
      final queue = DownloadWorkQueue(
        keepAwake: (enabled) =>
            enabled ? wakePending.future : Future<void>.value(),
        keepAwakeTimeout: const Duration(milliseconds: 10),
      );

      try {
        final download = queue.submit(1, () async {
          started.complete();
        });

        await started.future.timeout(const Duration(seconds: 1));
        await download;
        expect(queue.pendingCount, 0);
        expect(queue.totalCount, 0);
      } finally {
        wakePending.complete();
        queue.dispose();
      }
    },
  );

  test('Platform screen-lock errors do not prevent downloading', () async {
    var ran = false;
    final queue = DownloadWorkQueue(
      keepAwake: (_) async {
        throw StateError('platform');
      },
    );
    await queue.submit(1, () async {
      ran = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(ran, true);
    expect(queue.totalCount, 0);
    queue.dispose();
  });

  test(
    'Removing pending work completes immediately without waiting for active galleries',
    () async {
      final first = Completer<void>();
      final second = Completer<void>();
      final firstStarted = Completer<void>();
      final secondStarted = Completer<void>();
      var removedRan = false;
      final queue = DownloadWorkQueue(keepAwake: (_) async {});
      final activeA = queue.submit(1, () async {
        firstStarted.complete();
        await first.future;
      });
      final activeB = queue.submit(2, () async {
        secondStarted.complete();
        await second.future;
      });
      final pending = queue.submit(3, () async {
        removedRan = true;
      });

      await Future.wait([firstStarted.future, secondStarted.future]);
      expect(queue.cancelPending(3), true);
      await pending;
      expect(removedRan, false);
      expect(queue.contains(3), false);
      expect(queue.activeIds, {1, 2});

      first.complete();
      second.complete();
      await Future.wait([activeA, activeB]);
      await Future<void>.delayed(Duration.zero);
      queue.dispose();
    },
  );

  test(
    'Real downloader cancels queued files and retry byte counts start from zero',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'violet-download-test-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final firstRequest = Completer<void>();
      final release = Completer<void>();
      final requested = <String>[];
      final serving = server.listen((request) async {
        requested.add(request.uri.path);
        if (request.uri.path == '/slow') {
          firstRequest.complete();
          await release.future;
        }
        request.response.add(List<int>.filled(8192, 42));
        await request.response.close();
      });
      final downloader = IsolateDownloader();
      try {
        await downloader.init();
        while (!downloader.isReady()) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        downloader.changeThreadCount(1);
        final completed = Completer<void>();
        final first = DownloadTask(
          url: 'http://127.0.0.1:${server.port}/slow',
          downloadPath: '${root.path}/first',
          headers: {},
        );
        first.completeCallback = () {
          completed.complete();
        };
        final cancelled = DownloadTask(
          url: 'http://127.0.0.1:${server.port}/cancelled',
          downloadPath: '${root.path}/cancelled',
          headers: {},
        );
        downloader.appendTasks([first, cancelled]);
        await firstRequest.future;
        downloader.cancel(cancelled.taskId);
        expect(
          downloader.getStatus(cancelled.taskId).state,
          DownloadTaskState.cancel,
        );
        release.complete();
        await completed.future.timeout(const Duration(seconds: 10));
        expect(await File(first.downloadPath!).length(), 8192);
        final retryDone = Completer<void>();
        var received = 0.0;
        final retry = DownloadTask(
          url: 'http://127.0.0.1:${server.port}/retry',
          downloadPath: '${root.path}/retry',
          headers: {},
        );
        retry.accDownloadSize = 8192;
        retry.isSizeEnsued = true;
        retry.completeCallback = () {
          retryDone.complete();
        };
        retry.downloadCallback = (bytes) {
          received += bytes;
        };
        downloader.appendTask(retry);
        await retryDone.future.timeout(const Duration(seconds: 10));
        expect(received, 8192);
        expect(requested, ['/slow', '/retry']);
        expect(await File(cancelled.downloadPath!).exists(), false);
      } finally {
        if (!release.isCompleted) release.complete();
        downloader.close();
        await serving.cancel();
        await server.close(force: true);
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'Downloader throttles to 1 thread while online viewer is open and resumes queued work when closed',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'violet-viewer-throttle-test-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final started = <String>[];
      final headersSeen = <String, String?>{};
      final firstStarted = Completer<void>();
      final allStarted = Completer<void>();
      final release = Completer<void>();
      final serving = server.listen((request) async {
        started.add(request.uri.path);
        headersSeen[request.uri.path] = request.headers.value('x-task');
        if (started.length == 1 && !firstStarted.isCompleted) {
          firstStarted.complete();
        }
        if (started.length == 3 && !allStarted.isCompleted) {
          allStarted.complete();
        }
        await release.future;
        request.response.add(List<int>.filled(64, 7));
        await request.response.close();
      });

      final localViewer = _FakeViewerController(
        ViewerPageProvider(
          uris: const ['a'],
          useFileSystem: true,
          useProvider: false,
          id: 1,
          title: 'local',
        ),
      );
      final onlineViewerA = _FakeViewerController(
        ViewerPageProvider(
          uris: const ['a'],
          useFileSystem: false,
          useProvider: true,
          id: 2,
          title: 'online-a',
        ),
      );
      final onlineViewerB = _FakeViewerController(
        ViewerPageProvider(
          uris: const ['a'],
          useFileSystem: false,
          useProvider: true,
          id: 3,
          title: 'online-b',
        ),
      );

      final downloader = IsolateDownloader(syncWithViewerContext: true);
      try {
        await downloader.init();
        while (!downloader.isReady()) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        downloader.changeThreadCount(3);
        expect(downloader.configuredThreadCount, 3);
        expect(downloader.effectiveThreadCount, 3);

        // Local file viewer should not throttle downloads.
        ViewerContext.push(localViewer);
        expect(ViewerContext.hasActiveOnlineViewer, isFalse);
        expect(downloader.effectiveThreadCount, 3);

        // Opening an online viewer throttles effective concurrency to 1.
        ViewerContext.push(onlineViewerA);
        expect(ViewerContext.hasActiveOnlineViewer, isTrue);
        expect(downloader.isViewerThrottled, isTrue);
        expect(downloader.effectiveThreadCount, 1);

        // Updating settings while throttled preserves configured count.
        downloader.changeThreadCount(4);
        expect(downloader.configuredThreadCount, 4);
        expect(downloader.effectiveThreadCount, 1);

        final doneCount = <String>[];
        final allDone = Completer<void>();
        for (final name in ['one', 'two', 'three']) {
          final task = DownloadTask(
            url: 'http://127.0.0.1:${server.port}/$name',
            downloadPath: '${root.path}/$name',
            headers: {'x-task': name},
          );
          task.completeCallback = () {
            doneCount.add(name);
            if (doneCount.length == 3 && !allDone.isCompleted) {
              allDone.complete();
            }
          };
          downloader.appendTask(task);
        }

        await firstStarted.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(started, ['/one']);

        // Pushing a replacement online viewer and popping the old one keeps
        // throttling active until every online viewer closes.
        ViewerContext.push(onlineViewerB);
        ViewerContext.pop(onlineViewerA);
        expect(ViewerContext.hasActiveOnlineViewer, isTrue);
        expect(downloader.effectiveThreadCount, 1);

        // Closing the last online viewer restores full concurrency and
        // immediately starts the remaining queued tasks.
        ViewerContext.pop(onlineViewerB);
        expect(ViewerContext.hasActiveOnlineViewer, isFalse);
        expect(downloader.effectiveThreadCount, 4);

        await allStarted.future.timeout(const Duration(seconds: 5));
        expect(started.toSet(), {'/one', '/two', '/three'});

        release.complete();
        await allDone.future.timeout(const Duration(seconds: 5));
        expect(headersSeen, {'/one': 'one', '/two': 'two', '/three': 'three'});
      } finally {
        ViewerContext.pop(onlineViewerA);
        ViewerContext.pop(onlineViewerB);
        ViewerContext.pop(localViewer);
        if (!release.isCompleted) release.complete();
        downloader.close();
        await serving.cancel();
        await server.close(force: true);
        await root.delete(recursive: true);
      }
    },
  );
}

class _FakeViewerController extends Fake implements ViewerController {
  _FakeViewerController(this.provider);

  @override
  final ViewerPageProvider provider;
}
