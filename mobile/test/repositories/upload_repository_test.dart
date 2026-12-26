import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/drime/drime_service.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';

// keeps the FileDownloader singleton off the disk and off the platform channels
class _NoStorage extends Fake implements PersistentStorage {
  @override
  Future<void> initialize() async {}
}

void main() {
  late HttpServer server;
  late UploadRepository sut;
  late List<(String, Map<String, dynamic>)> asked;
  late Future<void> Function(HttpResponse response) answer;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    FileDownloader(persistentStorage: _NoStorage());
  });

  setUp(() async {
    HttpOverrides.global = null;
    asked = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      asked.add((request.uri.path, body));
      expect(request.headers.value('authorization'), 'Bearer secret');
      if (request.uri.path.endsWith('/cancel')) {
        request.response.write('{}');
      } else {
        await answer(request.response);
      }
      await request.response.close();
    });
    DrimeService.instance = DrimeService(Uri.parse('http://127.0.0.1:${server.port}'), 'secret');
    sut = UploadRepository();
  });

  tearDown(() => server.close(force: true));

  Future<UploadResult> upload({Completer<void>? cancelToken, void Function(int, int)? onProgress}) => sut.uploadFile(
    file: File('/photos/IMG_1.jpg'),
    originalFileName: 'IMG_1.jpg',
    fields: const {
      'fileCreatedAt': '2026-07-04T09:30:00.000Z',
      'album': 'Screenshots',
      'latitude': '30.7',
      'width': '4000',
      'checksum': 'abc',
    },
    cancelToken: cancelToken,
    onProgress: onProgress,
    logContext: 'a1',
  );

  test('hands over what Drime should know, and returns the ID', () async {
    answer = (response) async => response.write('{}\n{"sent":5,"total":10}\n{"id":"remote-1"}\n');
    final progress = <(int, int)>[];

    final result = await upload(onProgress: (sent, total) => progress.add((sent, total)));

    expect(result.isSuccess, isTrue);
    expect(result.remoteAssetId, 'remote-1');
    expect(progress, [(5, 10)]);
    final (path, body) = asked.single;
    expect(path, '/api/drime/backup');
    expect(body..remove('job'), {
      'path': '/photos/IMG_1.jpg',
      'name': 'IMG_1.jpg',
      'album': 'Screenshots',
      'taken': DateTime.utc(2026, 7, 4, 9, 30).millisecondsSinceEpoch,
      'latitude': 30.7,
      'longitude': null,
      'width': 4000,
      'height': null,
      'checksum': 'abc',
    });
  });

  test('says why Drime did not take it', () async {
    answer = (response) async => response.write('{"error":"Your Drime storage is full.","status":507}\n');

    final result = await upload();

    expect(result.isSuccess, isFalse);
    expect(result.statusCode, 507);
    expect(result.errorMessage, 'Your Drime storage is full.');
  });

  test('an answer that breaks off is no success', () async {
    answer = (response) async => response.write('{"sent":5,"total":10}\n');

    final result = await upload();

    expect(result.isSuccess, isFalse);
    expect(result.isCancelled, isFalse);
  });

  test('a cancel reaches the server', () async {
    final cancel = Completer<void>();
    answer = (response) async {
      cancel.complete();
      while (asked.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      response.write('{"error":"Cancelled.","status":499}\n');
    };

    final result = await upload(cancelToken: cancel);

    expect(result.isCancelled, isTrue);
    expect(asked.last.$1, '/api/drime/backup/cancel');
    expect(asked.last.$2['job'], asked.first.$2['job']);
  });

  test('nothing is sent once cancelled', () async {
    expect((await upload(cancelToken: Completer()..complete())).isCancelled, isTrue);
    expect(asked, isEmpty);
  });
}
