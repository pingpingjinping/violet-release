import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:extended_image/extended_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:violet/component/eh/eh_provider.dart';
import 'package:violet/component/hitomi/hitomi_provider.dart';
import 'package:violet/component/image_provider.dart';

/// Network image retries are separate from page URL/header retries.
///
/// Hitomi previously used 100 bounded retries. The recursive failed-state
/// reload was removed to prevent an unbounded loop and stays disabled.
/// E-Hentai and ExHentai share a smaller, gentler retry budget.
({int retries, Duration interval}) onlineImageRetryPolicy(
  VioletImageProvider? provider,
) {
  if (provider is HitomiImageProvider) {
    return (retries: 100, interval: const Duration(milliseconds: 300));
  }
  if (provider is EHentaiImageProvider) {
    return (retries: 6, interval: const Duration(milliseconds: 500));
  }
  return (retries: 2, interval: const Duration(milliseconds: 300));
}

const _defaultRequestTimeout = Duration(seconds: 15);
const _defaultReceiveTimeout = Duration(seconds: 30);
const _defaultNotFoundRetryDelay = Duration(milliseconds: 50);

void _configureSharedImageHttpClient() {
  if (kIsWeb || debugNetworkImageHttpClientProvider != null) return;
  final client = ExtendedNetworkImageProvider.httpClient;
  if (client is HttpClient) {
    client.connectionTimeout ??= _defaultRequestTimeout;
  }
}

ImageProvider<Object> onlineViewerImageProvider(
  VioletImageProvider? provider,
  String url, {
  Map<String, String>? headers,
  bool cache = true,
  int? retries,
  Duration? interval,
  Duration? requestTimeout,
  Duration? receiveTimeout,
  Duration? notFoundRetryDelay,
}) {
  _configureSharedImageHttpClient();
  final policy = onlineImageRetryPolicy(provider);
  final retryCount = retries ?? policy.retries;
  final retryInterval = interval ?? policy.interval;
  final effectiveRequestTimeout = requestTimeout ?? _defaultRequestTimeout;
  final effectiveReceiveTimeout = receiveTimeout ?? _defaultReceiveTimeout;
  if (provider is HitomiImageProvider) {
    return _HitomiViewerImageProvider(
      url,
      headers: headers,
      cache: cache,
      retries: retryCount,
      interval: retryInterval,
      requestTimeout: effectiveRequestTimeout,
      receiveTimeout: effectiveReceiveTimeout,
      notFoundRetryDelay: notFoundRetryDelay ?? _defaultNotFoundRetryDelay,
    );
  }
  return ExtendedNetworkImageProvider(
    url,
    headers: headers,
    cache: cache,
    retries: retryCount,
    timeRetry: retryInterval,
    timeLimit: effectiveReceiveTimeout,
  );
}

// ExtendedNetworkImageProvider discards HTTP errors before the widget can
// distinguish a 404 or transient overload (503/429) from other failures.
// Handle statuses, backoff, and timeouts directly during the GET.
class _HitomiViewerImageProvider
    extends ImageProvider<_HitomiViewerImageProvider>
    with ExtendedImageProvider<_HitomiViewerImageProvider> {
  static const _notFoundRetries = 20;
  static const _transientStatusRetries = 6;
  static const _timeoutRetries = 3;
  static const _maxTransientBackoff = Duration(seconds: 2);

  const _HitomiViewerImageProvider(
    this.url, {
    required this.headers,
    required this.cache,
    required this.retries,
    required this.interval,
    required this.requestTimeout,
    required this.receiveTimeout,
    required this.notFoundRetryDelay,
  });

  final String url;
  final Map<String, String>? headers;
  final bool cache;
  final int retries;
  final Duration interval;
  final Duration requestTimeout;
  final Duration receiveTimeout;
  final Duration notFoundRetryDelay;

  static bool _isTransientHttpStatus(int statusCode) =>
      statusCode == HttpStatus.tooManyRequests ||
      statusCode == HttpStatus.internalServerError ||
      statusCode == HttpStatus.badGateway ||
      statusCode == HttpStatus.serviceUnavailable ||
      statusCode == HttpStatus.gatewayTimeout;

  Duration _transientBackoff(int attempt) {
    final scaled = Duration(milliseconds: interval.inMilliseconds * attempt);
    return scaled > _maxTransientBackoff ? _maxTransientBackoff : scaled;
  }

  @override
  bool get cacheRawData => false;

  @override
  String? get imageCacheName => null;

  @override
  Future<_HitomiViewerImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _HitomiViewerImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final chunks = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: key._load(decode, chunks),
      scale: 1,
      debugLabel: url,
      chunkEvents: chunks.stream,
    );
  }

  Future<ui.Codec> _load(
    ImageDecoderCallback decode,
    StreamController<ImageChunkEvent> chunks,
  ) async {
    try {
      File? cached;
      if (cache) {
        try {
          final temp = await getTemporaryDirectory();
          cached = File(
            path.join(temp.path, cacheImageFolderName, keyToMd5(url)),
          );
          if (await cached.exists()) {
            return await instantiateImageCodec(
              await cached.readAsBytes(),
              decode,
            );
          }
        } catch (_) {
          // Try the network when the disk cache is unavailable or unreadable.
        }
      }
      final bytes = await _fetchBytes(Uri.base.resolve(url), chunks);
      final codec = await instantiateImageCodec(bytes, decode);
      if (cached != null) {
        try {
          await cached.parent.create(recursive: true);
          await cached.writeAsBytes(bytes);
        } catch (_) {
          // Keep rendering if the disk cache cannot be written.
        }
      }
      return codec;
    } finally {
      unawaited(chunks.close());
    }
  }

  Future<Uint8List> _fetchBytes(
    Uri uri,
    StreamController<ImageChunkEvent> chunks,
  ) async {
    final client = ExtendedNetworkImageProvider.httpClient as HttpClient;
    var notFoundRetries = 0;
    var transientStatusRetries = 0;
    var timeoutRetries = 0;
    var transportRetries = 0;

    while (true) {
      HttpClientRequest? request;
      try {
        request = await client.getUrl(uri).timeout(requestTimeout);
        headers?.forEach(request.headers.set);
        final response = await request.close().timeout(requestTimeout);
        final statusCode = response.statusCode;

        if (statusCode == HttpStatus.notFound) {
          await response.drain<void>();
          if (notFoundRetries >= _notFoundRetries) {
            throw NetworkImageLoadException(statusCode: statusCode, uri: uri);
          }
          notFoundRetries++;
          if (notFoundRetryDelay > Duration.zero) {
            await Future<void>.delayed(notFoundRetryDelay);
          }
          continue;
        }

        if (_isTransientHttpStatus(statusCode)) {
          await response.drain<void>();
          if (transientStatusRetries >= _transientStatusRetries) {
            throw NetworkImageLoadException(statusCode: statusCode, uri: uri);
          }
          transientStatusRetries++;
          await Future<void>.delayed(_transientBackoff(transientStatusRetries));
          continue;
        }

        if (statusCode != HttpStatus.ok) {
          await response.drain<void>();
          throw NetworkImageLoadException(statusCode: statusCode, uri: uri);
        }

        final bytes = await consolidateHttpClientResponseBytes(
          response,
          onBytesReceived: (received, total) {
            chunks.add(
              ImageChunkEvent(
                cumulativeBytesLoaded: received,
                expectedTotalBytes: total,
              ),
            );
          },
        ).timeout(receiveTimeout);
        if (bytes.isEmpty) {
          throw StateError('Empty image response for $uri.');
        }
        return bytes;
      } on NetworkImageLoadException {
        rethrow;
      } on TimeoutException {
        _safeAbort(request);
        if (timeoutRetries >= _timeoutRetries || transportRetries >= retries) {
          rethrow;
        }
        timeoutRetries++;
        transportRetries++;
        await Future<void>.delayed(interval);
      } catch (_) {
        _safeAbort(request);
        if (transportRetries >= retries) rethrow;
        transportRetries++;
        await Future<void>.delayed(interval);
      }
    }
  }

  static void _safeAbort(HttpClientRequest? request) {
    if (request == null) return;
    try {
      request.abort();
    } catch (_) {
      // Ignore abort errors on already-closed or test-fake requests.
    }
  }

  @override
  bool operator ==(Object other) =>
      other is _HitomiViewerImageProvider &&
      url == other.url &&
      mapEquals(headers, other.headers) &&
      cache == other.cache &&
      retries == other.retries &&
      interval == other.interval &&
      requestTimeout == other.requestTimeout &&
      receiveTimeout == other.receiveTimeout;

  @override
  int get hashCode => Object.hash(
    url,
    cache,
    retries,
    interval,
    requestTimeout,
    receiveTimeout,
  );
}
