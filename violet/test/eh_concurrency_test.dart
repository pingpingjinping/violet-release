import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:violet/component/eh/eh_provider.dart';
import 'package:violet/component/ordered_extraction.dart';
import 'package:violet/network/wrapper.dart' as net;
import 'package:violet/settings/settings.dart';
import 'package:violet/thread/semaphore.dart';

void main() {
  test('bounded extraction delivers in order', () async {
    final requests = List.generate(4, (_) => Completer<int>());
    final started = <int>[];
    final delivered = <int>[];

    final finished = processOrderedBatches<int>(
      total: 4,
      concurrency: () => 2,
      fetch: (index) {
        started.add(index);
        return requests[index].future;
      },
      deliver: (value) async => delivered.add(value),
    );
    expect(started, [0, 1]);

    requests[1].complete(1);
    await Future<void>.delayed(Duration.zero);
    expect(delivered, isEmpty);

    requests[0].complete(0);
    await Future<void>.delayed(Duration.zero);
    expect(delivered, [0, 1]);
    expect(started, [0, 1, 2, 3]);

    requests[3].complete(3);
    requests[2].complete(2);
    await finished;
    expect(delivered, [0, 1, 2, 3]);
  });

  test('semaphore resizing preserves limits', () async {
    final semaphore = Semaphore(maxCount: 1);
    final first = await semaphore.acquire();
    final secondFuture = semaphore.acquire();

    semaphore.setMaxCount(2);
    final second = await secondFuture;

    semaphore.setMaxCount(1);
    var thirdStarted = false;
    final thirdFuture = semaphore.acquire().then((permit) {
      thirdStarted = true;
      return permit;
    });

    first();
    await Future<void>.delayed(Duration.zero);
    expect(thirdStarted, isFalse);

    second();
    final third = await thirdFuture;
    expect(thirdStarted, isTrue);
    third();
  });

  test(
    'semaphore serves urgent waiters first and preserves FIFO order',
    () async {
      final semaphore = Semaphore(maxCount: 1);
      final order = <String>[];
      final initial = await semaphore.acquire();

      Future<void> enqueue(String label, Priority priority) async {
        final release = await semaphore.acquire(priority);
        order.add(label);
        release();
      }

      final waiters = [
        enqueue('normal-1', Priority.normal),
        enqueue('normal-2', Priority.normal),
        enqueue('urgent-1', Priority.urgent),
        enqueue('urgent-2', Priority.urgent),
      ];

      initial();
      await Future.wait(waiters);
      expect(order, ['urgent-1', 'urgent-2', 'normal-1', 'normal-2']);
    },
  );

  test(
    'HttpWrapper reuses one EH client and prioritizes urgent viewer requests',
    () async {
      await Settings.exHentaiHttpConcurrency.setValue(1);
      await Settings.eHentaiHttpConcurrency.setValue(4);
      await Settings.ignoreTimeout.setValue(false);
      net.HttpWrapper.resetClientsForTesting();

      var createdClients = 0;
      var inFlight = 0;
      var maxInFlight = 0;
      final started = <String>[];
      final firstStarted = Completer<void>();
      final releaseFirst = Completer<void>();

      final client = _FakeHttpClient((uri) async {
        inFlight++;
        if (inFlight > maxInFlight) maxInFlight = inFlight;
        started.add(uri.path);
        try {
          if (uri.path == '/s/dl-1') {
            firstStarted.complete();
            await releaseFirst.future;
          }
          return http.Response('ok:${uri.path}', 200);
        } finally {
          inFlight--;
        }
      });

      net.HttpWrapper.debugClientFactory = (_) async {
        createdClients++;
        return client;
      };

      try {
        final dl1 = net.get(
          'https://exhentai.org/s/dl-1',
          priority: Priority.normal,
        );
        await firstStarted.future;

        final dl2 = net.get(
          'https://exhentai.org/s/dl-2',
          priority: Priority.normal,
        );
        final viewer = net.get(
          'https://exhentai.org/s/viewer-1',
          priority: Priority.urgent,
        );
        await Future<void>.delayed(Duration.zero);

        releaseFirst.complete();
        final responses = await Future.wait([dl1, dl2, viewer]);
        expect(responses.map((r) => r.body).toList(), [
          'ok:/s/dl-1',
          'ok:/s/dl-2',
          'ok:/s/viewer-1',
        ]);
        expect(started, ['/s/dl-1', '/s/viewer-1', '/s/dl-2']);
        expect(maxInFlight, 1);
        expect(createdClients, 1);
      } finally {
        if (!releaseFirst.isCompleted) releaseFirst.complete();
        net.HttpWrapper.resetClientsForTesting();
      }
    },
  );

  test(
    'HttpWrapper enforces timeout on plain GET requests such as gg.js',
    () async {
      await Settings.ignoreTimeout.setValue(false);
      net.HttpWrapper.resetClientsForTesting();
      net.HttpWrapper.debugPlainGet = (_, {headers}) =>
          Completer<http.Response>().future;

      try {
        await expectLater(
          net.get(
            'https://ltn.gold-usergeneratedcontent.net/gg.js',
            timeout: const Duration(milliseconds: 20),
          ),
          throwsA(isA<TimeoutException>()),
        );
      } finally {
        net.HttpWrapper.resetClientsForTesting();
      }
    },
  );

  test('EH/EX retries refresh only the target image page', () async {
    await Settings.downloadEhRawImage.setValue(false);
    for (final host in ['e-hentai.org', 'exhentai.org']) {
      final calls = <(String, bool)>[];
      final firstPage = 'https://$host/s/abc/123-1';
      final secondPage = 'https://$host/s/def/123-2';
      var failRefresh = false;
      final provider = EHentaiImageProvider(
        count: 2,
        thumbnail: '',
        pagesUrl: ['https://$host/g/123/token/?p=0'],
        isEHentai: host == 'e-hentai.org',
        imagesPerPage: 2,
        requestImagePage: (url, {required bypassCache}) async {
          calls.add((url, bypassCache));
          if (failRefresh && bypassCache) throw StateError('lookup failed');
          final imageUrl = bypassCache ? 'fresh' : 'cached';
          return '<div id="i1"><div id="i3"><a><img src="$imageUrl"></a>'
              '</div></div>';
        },
      );
      await provider.init();
      provider.urls
        ..[0] = firstPage
        ..[1] = secondPage;

      expect(await provider.getImageUrl(0), 'cached');
      expect(await provider.getImageUrl(0), 'cached');
      expect(await provider.getImageUrl(1), 'cached');

      final fresh = provider.getImageUrlForRetry(0);
      expect(identical(fresh, provider.getImageUrlForRetry(0)), isTrue);
      expect(await fresh, 'fresh');
      expect(await provider.getImageUrl(0), 'fresh');
      expect(await provider.getImageUrl(1), 'cached');

      failRefresh = true;
      await expectLater(provider.getImageUrlForRetry(0), throwsStateError);
      expect(await provider.getImageUrl(0), 'fresh');
      expect(calls, [
        (firstPage, false),
        (secondPage, false),
        (firstPage, true),
        (firstPage, true),
      ]);
    }
  });

  test('EHentaiImageProvider forwards request priorities cleanly', () async {
    await Settings.downloadEhRawImage.setValue(false);
    final priorities = <Priority>[];
    final provider = EHentaiImageProvider(
      count: 2,
      thumbnail: '',
      pagesUrl: ['https://exhentai.org/g/123/token/?p=0'],
      isEHentai: false,
      imagesPerPage: 2,
      requestImagePageWithPriority:
          (url, {required bypassCache, required priority}) async {
            priorities.add(priority);
            return '<div id="i1"><div id="i3"><a><img src="https://img/$url"></a>'
                '</div></div>';
          },
    );
    await provider.init();
    provider.urls
      ..[0] = 'https://exhentai.org/s/a/123-1'
      ..[1] = 'https://exhentai.org/s/b/123-2';

    await provider.getImageUrl(0);
    await provider.getImageUrl(1, priority: Priority.urgent);
    await provider.getImageUrlForRetry(0, priority: Priority.urgent);

    expect(priorities, [Priority.normal, Priority.urgent, Priority.urgent]);
  });
}

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this._onGet);

  final Future<http.Response> Function(Uri url) _onGet;

  @override
  Future<http.Response> get(Uri url, {Map<String, String>? headers}) =>
      _onGet(url);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    throw UnimplementedError();
  }
}
