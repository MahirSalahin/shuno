// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

/// Streams a YouTube `googlevideo.com` audio URL in bounded HTTP byte-range chunks.
///
/// YouTube rejects `HEAD`, open-ended `GET`, and >1 MB `Range` requests on mobile
/// InnerTube adaptive streams with HTTP 403. This source reuses a keep-alive
/// [HttpClient], forwards bytes immediately as they arrive for fast seeks, and
/// cancels in-flight upstream requests as soon as the player disconnects.
class ChunkedYouTubeAudioSource extends StreamAudioSource {
  ChunkedYouTubeAudioSource({
    required this.url,
    required this.totalBytes,
    this.contentType = 'audio/mp4',
    this.chunkSize = 960 * 1024,
    HttpClient? httpClient,
    super.tag,
  }) : _httpClient = httpClient ??
            (HttpClient()..connectionTimeout = const Duration(seconds: 15));

  final Uri url;
  final int totalBytes;
  final String contentType;
  final int chunkSize;
  final HttpClient _httpClient;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final effectiveStart = (start ?? 0).clamp(0, totalBytes);
    final effectiveEnd = (end ?? totalBytes).clamp(effectiveStart, totalBytes);
    final requestedLength = effectiveEnd - effectiveStart;

    return StreamAudioResponse(
      rangeRequestsSupported: true,
      sourceLength: totalBytes,
      contentLength: requestedLength,
      offset: effectiveStart,
      contentType: contentType,
      stream: _createChunkedStream(effectiveStart, effectiveEnd),
    );
  }

  Stream<List<int>> _createChunkedStream(int start, int end) {
    final controller = StreamController<List<int>>();
    var cancelled = false;
    StreamSubscription<List<int>>? activeSub;

    controller.onCancel = () async {
      cancelled = true;
      await activeSub?.cancel();
      activeSub = null;
    };

    controller.onListen = () async {
      try {
        var pos = start;
        var emptyReads = 0;

        while (pos < end && !cancelled) {
          final chunkEnd = math.min(pos + chunkSize, end) - 1;
          final posBefore = pos;

          await _fetchAndForwardChunk(
            start: pos,
            end: chunkEnd,
            isCancelled: () => cancelled,
            onSubscription: (sub) => activeSub = sub,
            onData: (data) {
              pos += data.length;
              if (!controller.isClosed) {
                controller.add(data);
              }
            },
          );

          if (cancelled) break;

          if (pos == posBefore) {
            emptyReads++;
            if (emptyReads >= 3) {
              throw HttpException(
                'Upstream closed without delivering bytes for $pos-$chunkEnd',
                uri: url,
              );
            }
          } else {
            emptyReads = 0;
          }
        }
      } catch (e, st) {
        if (!cancelled) {
          if (kDebugMode) {
            debugPrint('ChunkedYouTubeAudioSource error: $e');
          }
          if (!controller.isClosed) {
            controller.addError(e, st);
          }
        }
      } finally {
        activeSub = null;
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    };

    return controller.stream;
  }

  Future<void> _fetchAndForwardChunk({
    required int start,
    required int end,
    required bool Function() isCancelled,
    required void Function(StreamSubscription<List<int>>? sub) onSubscription,
    required void Function(List<int> data) onData,
  }) async {
    Object? lastError;

    for (var attempt = 1; attempt <= 3; attempt++) {
      if (isCancelled()) return;

      try {
        final req = await _httpClient
            .getUrl(url)
            .timeout(const Duration(seconds: 15));
        if (isCancelled()) {
          req.abort();
          return;
        }

        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
        final res = await req.close().timeout(const Duration(seconds: 15));
        if (isCancelled()) {
          unawaited(res.drain<void>());
          return;
        }

        if (res.statusCode == 206 || res.statusCode == 200) {
          final completer = Completer<void>();
          Object? streamError;

          final sub = res.timeout(const Duration(seconds: 15)).listen(
            (data) {
              if (!isCancelled() && data.isNotEmpty) {
                onData(data);
              }
            },
            onError: (Object e, StackTrace _) {
              streamError = e;
              if (!completer.isCompleted) completer.complete();
            },
            onDone: () {
              if (!completer.isCompleted) completer.complete();
            },
            cancelOnError: true,
          );
          onSubscription(sub);

          await completer.future;
          onSubscription(null);

          if (isCancelled()) return;
          if (streamError != null) {
            throw streamError!;
          }
          return;
        }

        await res.drain<void>();
        lastError = HttpException(
          'Upstream returned status ${res.statusCode} for bytes=$start-$end',
          uri: url,
        );
        if (res.statusCode == 403 || res.statusCode == 404) {
          throw lastError;
        }
      } catch (e) {
        if (isCancelled()) return;
        lastError = e;
        if (e is HttpException &&
            (e.message.contains('status 403') ||
                e.message.contains('status 404'))) {
          rethrow;
        }
      }

      if (attempt < 3 && !isCancelled()) {
        await Future.delayed(Duration(milliseconds: 200 * attempt));
      }
    }

    throw lastError ??
        HttpException('Failed to fetch audio chunk $start-$end', uri: url);
  }
}
