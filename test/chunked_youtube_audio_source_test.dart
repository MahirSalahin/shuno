import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shuno/services/chunked_youtube_audio_source.dart';

void main() {
  group('ChunkedYouTubeAudioSource', () {
    late HttpServer server;
    late Uri audioUri;
    late Uint8List payload;
    final List<String> receivedRanges = [];

    setUp(() async {
      receivedRanges.clear();
      // 1.3 MB synthetic audio payload (spans 3 x 512 KB chunks)
      const totalSize = 1350 * 1024;
      payload = Uint8List.fromList(
        List<int>.generate(totalSize, (i) => i % 251),
      );

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        // Simulate YouTube's current behavior: reject HEAD and non-bounded GETs with 403
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        if (req.method == 'HEAD' || rangeHeader == null) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }

        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rangeHeader);
        if (match == null) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }

        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        final length = end - start + 1;
        // Simulate YouTube's >1 MB range rejection
        if (length > 1024 * 1024) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }

        receivedRanges.add(rangeHeader);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
        req.response.contentLength = length;
        req.response.add(payload.sublist(start, end + 1));
        await req.response.close();
      });

      audioUri = Uri.parse('http://127.0.0.1:${server.port}/audio');
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('streams entire file in bounded <=960KB Range chunks when start/end omitted', () async {
      final source = ChunkedYouTubeAudioSource(
        url: audioUri,
        totalBytes: payload.length,
        contentType: 'audio/mp4',
      );

      final response = await source.request();
      expect(response.sourceLength, payload.length);
      expect(response.contentLength, payload.length);
      expect(response.offset, 0);
      expect(response.contentType, 'audio/mp4');

      final collected = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        collected.add(chunk);
      }

      expect(collected.toBytes(), equals(payload));
      expect(receivedRanges, hasLength(2));
      expect(receivedRanges[0], 'bytes=0-${960 * 1024 - 1}');
      expect(receivedRanges[1], 'bytes=${960 * 1024}-${payload.length - 1}');
    });

    test('streams exact sub-range when player seeks', () async {
      final source = ChunkedYouTubeAudioSource(
        url: audioUri,
        totalBytes: payload.length,
        contentType: 'audio/mp4',
      );

      const start = 400 * 1024;
      const end = 1100 * 1024;
      final response = await source.request(start, end);
      expect(response.offset, start);
      expect(response.contentLength, end - start);

      final collected = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        collected.add(chunk);
      }

      expect(collected.toBytes(), equals(payload.sublist(start, end)));
      expect(receivedRanges, hasLength(1));
    });

    test('cancelling mid-stream stops subsequent chunk fetches immediately', () async {
      final source = ChunkedYouTubeAudioSource(
        url: audioUri,
        totalBytes: payload.length,
        contentType: 'audio/mp4',
        chunkSize: 256 * 1024,
      );

      final response = await source.request();
      late final StreamSubscription<List<int>> sub;
      final cancelled = Completer<void>();
      sub = response.stream.listen((_) async {
        if (!cancelled.isCompleted) {
          await sub.cancel();
          cancelled.complete();
        }
      });
      await cancelled.future;
      await Future.delayed(const Duration(milliseconds: 50));

      expect(receivedRanges.length, lessThan(6));
    });
  });
}
