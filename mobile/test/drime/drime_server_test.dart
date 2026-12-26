import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/domain/services/sync_stream.service.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_library.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';
import 'package:immich_mobile/drime/drime_server.dart';
import 'package:immich_mobile/drime/drime_service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/sync_api.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/sync_stream.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:openapi/api.dart' hide AssetVisibility;
import 'package:openapi/api.dart' as openapi show AssetVisibility;

import '../infrastructure/repository.mock.dart';
import '../medium/repository_context.dart';
import '../repository.mocks.dart';
import 'fake_drime.dart';
import 'memory_store.dart';

class _SignedInClient extends http.BaseClient {
  final http.Client _inner = IOClient();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers['cookie'] = 'immich_access_token=secret; immich_is_authenticated=true';
    return _inner.send(request);
  }
}

void main() {
  late FakeDrime drime;
  late Directory directory;
  late DrimeServer server;
  late MemoryStore store;
  late MediumRepositoryContext ctx;
  late SyncStreamService sync;
  late ApiService api;
  late DateTime now;
  var mayErase = false;
  final client = _SignedInClient();

  Uri uri(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

  Future<void> startServer({Duration heartbeat = const Duration(seconds: 10)}) async {
    final drimeApi = DrimeApi(store, site: drime.site, backoff: (_) => Duration.zero);
    server = DrimeServer(
      api: drimeApi,
      library: DrimeLibrary(drimeApi, device: 'Galaxy S25', directory: directory, now: () => now),
      secret: 'secret',
      directory: directory,
      heartbeat: heartbeat,
    );
    await server.start(0);
    await Store.put(StoreKey.serverEndpoint, uri('/api').toString());
    api.setEndpoint(uri('/api').toString());
  }

  setUpAll(() => TestWidgetsFlutterBinding.ensureInitialized());

  setUp(() async {
    HttpOverrides.global = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    now = DateTime.utc(2026, 12, 26, 12);
    drime = FakeDrime();
    await drime.start();
    directory = await Directory.systemTemp.createTemp('drime-test');
    store = MemoryStore(
      DrimeTokens(
        access: drime.access,
        refresh: drime.refresh,
        expires: DateTime.now().add(const Duration(hours: 1)),
        scope: 'files.write folders.write analytics.read',
      ),
    );
    ctx = MediumRepositoryContext();
    await StoreService.init(storeRepository: StoreRepository(ctx.db), listenUpdates: false);
    NetworkRepository.client = client;
    api = ApiService();
    await startServer();
    sync = SyncStreamService(
      syncApiRepository: SyncApiRepository(api),
      syncStreamRepository: SyncStreamRepository(ctx.db),
      localAssetRepository: MockLocalAssetRepository(),
      trashedLocalAssetRepository: MockTrashedLocalAssetRepository(),
      assetMediaRepository: MockAssetMediaRepository(),
      permissionRepository: MockPermissionRepository(),
      syncMigrationRepository: MockSyncMigrationRepository(),
      api: api,
    );
  });

  tearDown(() async {
    await server.stop();
    await drime.stop();
    await StoreService.I.dispose();
    await ctx.dispose();
    await directory.delete(recursive: true);
    debugDefaultTargetPlatformOverride = null;
    expect(drime.refused, isEmpty, reason: 'the app asked Drime for something it does not know');
    expect(drime.erased, mayErase ? isNotEmpty : isEmpty);
    mayErase = false;
  });

  /// The very first listing shows what it finds as it goes: here all of it is waited for.
  Future<bool> syncNow() async {
    await server.library.refresh().catchError((_) {});
    return sync.sync();
  }

  Future<Map<String, dynamic>> appAssets() async => {
    for (final row in await ctx.db.select(ctx.db.remoteAssetEntity).get()) row.name: row,
  };

  Future<List<Map<String, dynamic>>> backUp(File file, {String? album, String? name, String? checksum}) async {
    final response = await client.post(
      uri('/api/drime/backup'),
      body: jsonEncode({
        'path': file.path,
        'name': name ?? file.uri.pathSegments.last,
        'album': album,
        'taken': DateTime.utc(2026, 7, 4, 9, 30).millisecondsSinceEpoch,
        'latitude': 30.7,
        'longitude': 76.8,
        'width': 4000,
        'height': 3000,
        'checksum': checksum,
      }),
    );
    return const LineSplitter()
        .convert(response.body)
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((line) => line.isNotEmpty)
        .toList();
  }

  File phoneFile(String name, List<int> data) => File('${directory.path}/$name')..writeAsBytesSync(data);

  List<int> bytes(int count, [int seed = 1]) {
    final random = Random(seed);
    return List.generate(count, (_) => random.nextInt(256));
  }

  group('sign-in', () {
    Future<http.Response> browser(Map<String, String> query) async {
      final request = http.Request('GET', uri('/oauth/callback').replace(queryParameters: query))
        ..followRedirects = false;
      return http.Response.fromStream(await IOClient().send(request));
    }

    test('through the page of Drime', () async {
      store.tokens = null;
      final url = Uri.parse(jsonDecode((await client.post(uri('/api/drime/sign-in'))).body)['url'] as String);
      expect(url.path, '/oauth/authorize');
      expect(url.queryParameters['redirect_uri'], uri('/oauth/callback').toString());
      expect(url.queryParameters['scope'], 'files.write folders.write analytics.read');
      expect(url.queryParameters['code_challenge_method'], 'S256');
      drime.challenge = url.queryParameters['code_challenge'];

      expect((await browser({'state': 'wrong', 'code': 'good'})).statusCode, 400);
      final done = await browser({'state': url.queryParameters['state']!, 'code': 'good'});
      expect(done.statusCode, 302);
      expect(done.headers['location'], 'fotos://drime-connected');
      expect(done.body, isNot(contains('good')));

      final finished = await client.post(uri('/api/drime/sign-in/finish'));
      expect(jsonDecode(finished.body), {'accessToken': 'secret'});
      expect(store.tokens?.access, drime.access);
      final me = await api.usersApi.getMyUser();
      expect(me?.name, 'Test');
      expect((await api.authenticationApi.validateAccessToken())?.authStatus, true);
      expect((await api.serverInfoApi.getStorage())?.diskSizeRaw, 1 << 40);
    });

    test('declined', () async {
      final url = Uri.parse(jsonDecode((await client.post(uri('/api/drime/sign-in'))).body)['url'] as String);
      await browser({'state': url.queryParameters['state']!, 'error': 'access_denied'});
      final finished = await client.post(uri('/api/drime/sign-in/finish'));
      expect(finished.statusCode, 400);
      expect(jsonDecode(finished.body)['message'], contains('access token instead'));
    });

    test('with an access token, a wrong one changes nothing', () async {
      final before = store.tokens;
      final wrong = await client.post(uri('/api/drime/token'), body: jsonEncode({'token': 'nonsense'}));
      expect(wrong.statusCode, 403);
      expect(store.tokens, same(before));
      final right = await client.post(uri('/api/drime/token'), body: jsonEncode({'token': ' ${drime.access} '}));
      expect(jsonDecode(right.body), {'accessToken': 'secret'});
      expect(store.tokens?.isPersonal, true);
    });

    test('signing out forgets the tokens here and leaves the authorization at Drime', () async {
      await api.authenticationApi.logout();
      expect(store.tokens, null);
      expect(drime.asked('oauth'), 0);
      expect((await api.authenticationApi.validateAccessToken())?.authStatus, false);
    });

    test('a token that ran out is renewed once for many calls', () async {
      final root = drime.folder('Camera uploads');
      for (var i = 0; i < 12; i++) {
        drime.file('$i.jpg', drime.folder('Album $i', root), [i]);
      }
      drime.access = 'something newer';
      await server.library.refresh(force: true);
      expect(drime.asked('/oauth/token'), 1);
      expect(server.library.items, hasLength(12));
    });
  });

  group('access', () {
    test('other apps on the phone get nothing without the secret', () async {
      for (final path in ['/api/users/me', '/api/server/config', '/api/assets/x/original']) {
        expect((await http.get(uri(path))).statusCode, 401, reason: path);
      }
      expect((await http.post(uri('/api/drime/backup'), body: '{}')).statusCode, 401);
      expect((await http.post(uri('/api/drime/sign-in'))).statusCode, 401);
      final guess = await http.get(uri('/api/users/me'), headers: {'cookie': 'immich_access_token=secreu'});
      expect(guess.statusCode, 401);
    });
  });

  group('library', () {
    late FakeFile root;
    late FakeFile iPhone;

    setUp(() {
      root = drime.folder('Camera uploads');
      iPhone = drime.folder('iPhone', root);
    });

    test('photos of all phones reach the app, with their time and content', () async {
      final taken = DateTime.utc(2024, 2, 3, 4, 5, 6);
      final photo = drime.file('IMG_1.HEIC', iPhone, [1], mime: 'image/heic', taken: taken);
      drime.file('clip.mp4', drime.folder('Paris', iPhone), [2], mime: 'video/mp4', taken: taken);
      drime.file('notes.txt', iPhone, [3], mime: 'text/plain');
      drime.file('elsewhere.jpg', drime.folder('Private'), [4]);
      drime.file('top.jpg', null, [5]);

      expect(await syncNow(), true);

      final assets = await appAssets();
      expect(assets.keys, unorderedEquals(['IMG_1.HEIC', 'clip.mp4']));
      final row = assets['IMG_1.HEIC'];
      expect(row.checksum, DrimeItem.toBase64(photo.sha));
      expect((row.createdAt as DateTime).toUtc(), taken);
      expect(row.type, AssetType.image);
      expect(assets['clip.mp4'].type, AssetType.video);
      expect(await ctx.db.select(ctx.db.authUserEntity).get(), hasLength(1));
      final exif = await ctx.db.select(ctx.db.remoteExifEntity).get();
      expect(exif, hasLength(2));
    });

    test('the next sync brings only what changed', () async {
      final gone = drime.file('gone.jpg', iPhone, [1]);
      drime.file('stays.jpg', iPhone, [2]);
      await syncNow();
      final listed = drime.asked('GET drive/file-entries');

      await syncNow();
      expect(drime.asked('GET drive/file-entries'), listed, reason: 'a fresh list is not asked for again');

      drime.files.remove(gone.id);
      drime.file('new.jpg', iPhone, [1]);
      now = now.add(const Duration(hours: 1));
      await syncNow();
      expect((await appAssets()).keys, unorderedEquals(['stays.jpg', 'new.jpg']));

      final lines = await client.post(uri('/api/sync/stream'), body: '{"types":[]}');
      expect(lines.body, isNot(contains('AssetV2')));
    });

    test('a restarted app knows the library without asking Drime', () async {
      drime.file('a.jpg', iPhone, [1]);
      await syncNow();
      await server.stop();
      final asked = drime.calls.length;
      await startServer();
      expect(server.library.items, hasLength(1));
      await syncNow();
      expect(drime.calls, hasLength(asked));
      expect(await appAssets(), hasLength(1));
    });

    test('after signing in again the app starts from nothing', () async {
      final old = drime.file('old.jpg', iPhone, [1]);
      await syncNow();
      await client.post(uri('/api/drime/token'), body: jsonEncode({'token': drime.access}));
      drime.files.remove(old.id);
      drime.file('new.jpg', iPhone, [2]);
      await syncNow();
      expect((await appAssets()).keys, ['new.jpg']);
    });

    test('photos hidden in the iPhone app are only in the locked folder', () async {
      final byEntry = drime.file('IMG_1.HEIC', iPhone, [1]);
      drime.file('IMG_1.MOV', iPhone, [11], mime: 'video/quicktime');
      final byHash = drime.file('IMG_2.HEIC', iPhone, [2]);
      final shownAgain = drime.file('IMG_3.HEIC', iPhone, [3]);
      drime.file(
        'drime-photos-hidden.json',
        root,
        utf8.encode(
          jsonEncode({
            'version': 2,
            'entries': [byEntry.id],
            'hashes': [byHash.sha],
            'marks': [
              {'e': byEntry.id, 'h': true, 't': 5.0},
              {'e': 99999, 's': byHash.sha, 'h': true, 't': 5.0},
              {'e': shownAgain.id, 'h': true, 't': 5.0},
              {'e': shownAgain.id, 'h': false, 't': 6.0},
            ],
          }),
        ),
        mime: 'application/json',
      );
      await syncNow();
      final assets = await appAssets();
      expect(assets['IMG_1.HEIC'].visibility, AssetVisibility.locked);
      expect(assets['IMG_1.MOV'].visibility, AssetVisibility.hidden);
      expect(assets['IMG_2.HEIC'].visibility, AssetVisibility.locked);
      expect(assets['IMG_3.HEIC'].visibility, AssetVisibility.timeline);
    });

    test('a hidden list that cannot be read shows nothing instead of too much', () async {
      drime.file('IMG_1.HEIC', iPhone, [1]);
      drime.file('drime-photos-hidden.json', root, utf8.encode('broken'), mime: 'application/json');
      await expectLater(syncNow(), throwsA(anything));
      expect(await appAssets(), isEmpty);
    });

    test('a Live Photo is one item', () async {
      final taken = DateTime.utc(2025);
      drime.file('IMG_7.HEIC', iPhone, [1], taken: taken);
      final motion = drime.file('IMG_7.MOV', iPhone, [2], mime: 'video/quicktime', taken: taken);
      drime.file('IMG_8.MOV', iPhone, [3], mime: 'video/quicktime', taken: taken);
      await syncNow();
      final assets = await appAssets();
      expect(assets['IMG_7.HEIC'].livePhotoVideoId, DrimeServer.assetId(motion.id));
      expect(assets['IMG_7.MOV'].visibility, AssetVisibility.hidden);
      expect(assets['IMG_8.MOV'].visibility, AssetVisibility.timeline);
    });

    test('files with the same content, or without a hash, are all there', () async {
      drime.file('a.jpg', iPhone, [1]);
      drime.file('b.jpg', drime.folder('Other', root), [1]);
      drime.file('c.jpg', iPhone, [1], hashed: false);
      await syncNow();
      expect((await appAssets()).keys, unorderedEquals(['a.jpg', 'b.jpg', 'c.jpg']));
    });

    test('several pages, a busy Drime and a slow one', () async {
      await server.stop();
      await startServer(heartbeat: const Duration(milliseconds: 20));
      drime.pageSize = 100;
      for (var i = 0; i < 730; i++) {
        drime.file('$i.jpg', iPhone, [i ~/ 256, i % 256]);
      }
      drime.failures['drive/file-entries'] = [429, 503];
      drime.delays['drive/file-entries'] = const Duration(milliseconds: 60);
      await syncNow();
      expect(await appAssets(), hasLength(730));
    });

    test('Drime out of reach: the app keeps what it has', () async {
      drime.file('a.jpg', iPhone, [1]);
      await syncNow();
      now = now.add(const Duration(hours: 1));
      drime.failures['drive/file-entries'] = List.filled(50, 503, growable: true);
      await expectLater(syncNow(), throwsA(anything));
      expect(await appAssets(), hasLength(1));
    });

    test('pictures: small from Drime, large and videos from the original, parts of a video', () async {
      final photo = drime.file('a.jpg', iPhone, bytes(5000), pictured: true);
      final plain = drime.file('b.png', iPhone, [7, 8], mime: 'image/png');
      final video = drime.file('c.mp4', iPhone, bytes(9000, 2), mime: 'video/mp4');
      await syncNow();
      Future<http.Response> get(FakeFile file, String what, [Map<String, String>? headers]) =>
          client.get(uri('/api/assets/${DrimeServer.assetId(file.id)}/$what'), headers: headers);

      final small = await get(photo, 'thumbnail?size=thumbnail&edited=true');
      expect(small.body, 'small a.jpg');
      expect(small.headers['content-type'], 'image/webp');
      expect((await get(photo, 'thumbnail?size=preview&edited=true')).bodyBytes, photo.data);
      expect((await get(plain, 'thumbnail?size=thumbnail')).bodyBytes, plain.data);
      expect((await get(photo, 'original?edited=true')).bodyBytes, photo.data);
      expect((await get(video, 'thumbnail?size=thumbnail')).statusCode, 404);

      final part = await get(video, 'video/playback?', {'range': 'bytes=1000-1999'});
      expect(part.statusCode, 206);
      expect(part.headers['content-range'], 'bytes 1000-1999/9000');
      expect(part.headers['content-type'], 'video/mp4');
      expect(part.bodyBytes, video.data.sublist(1000, 2000));
    });

    test('the address of a small picture that ran out is renewed', () async {
      final photo = drime.file('a.jpg', iPhone, [1], pictured: true);
      await syncNow();
      photo.pictureVersion = 2;
      final small = await client.get(uri('/api/assets/${DrimeServer.assetId(photo.id)}/thumbnail?size=thumbnail'));
      expect(small.body, 'small a.jpg');
    });
  });

  group('what the person changes', () {
    late FakeFile root;
    late FakeFile iPhone;

    setUp(() {
      root = drime.folder('Camera uploads');
      iPhone = drime.folder('iPhone', root);
    });

    String id(FakeFile file) => DrimeServer.assetId(file.id);
    Map<String, dynamic> kept(String name) =>
        jsonDecode(utf8.decode(drime.named(name).singleWhere((file) => !file.trashed).data)) as Map<String, dynamic>;
    Future<int> call(String method, String path, [Object? body]) async {
      final request = http.Request(method, uri('/api$path'));
      if (body != null) {
        request.body = jsonEncode(body);
      }
      return (await client.send(request)).statusCode;
    }

    Future<void> unlock() async {
      await api.authenticationApi.setupPinCode(PinCodeSetupDto(pinCode: '123456'));
      await api.authenticationApi.unlockAuthSession(SessionUnlockDto(pinCode: const Optional.present('123456')));
    }

    test('hiding a Live Photo writes the list the iPhone app reads', () async {
      final photo = drime.file('IMG_1.HEIC', iPhone, [1]);
      final motion = drime.file('IMG_1.MOV', iPhone, [2], mime: 'video/quicktime');
      final other = drime.file('IMG_2.HEIC', iPhone, [3]);
      await syncNow();
      await api.assetsApi.updateAssets(
        AssetBulkUpdateDto(ids: [id(photo)], visibility: const Optional.present(openapi.AssetVisibility.locked)),
      );
      await server.library.share();
      final list = kept('drime-photos-hidden.json');
      expect(list['version'], 2);
      expect(list['entries'], [photo.id, motion.id]);
      expect(list['hashes'], unorderedEquals([photo.sha, motion.sha]));
      final mark = (list['marks'] as List).first as Map;
      expect(mark, {'e': photo.id, 's': photo.sha, 'h': true, 't': now.millisecondsSinceEpoch / 1000});

      await syncNow();
      expect((await appAssets())['IMG_1.HEIC'].visibility, AssetVisibility.locked);
      expect((await appAssets())['IMG_2.HEIC'].visibility, AssetVisibility.timeline);

      // closed: neither the pictures nor a change are to be had
      expect(await call('GET', '/assets/${id(photo)}/original'), 401);
      expect(await call('GET', '/assets/${id(motion)}/original'), 401);
      expect(await call('GET', '/assets/${id(other)}/original'), 200);
      expect(
        await call('PATCH', '/assets', {
          'ids': [id(photo)],
          'visibility': 'timeline',
        }),
        401,
      );
      expect(
        await call('DELETE', '/assets', {
          'ids': [id(photo)],
        }),
        401,
      );

      await unlock();
      expect(await call('GET', '/assets/${id(photo)}/original'), 200);
      expect(
        await call('PATCH', '/assets', {
          'ids': [id(photo)],
          'visibility': 'timeline',
        }),
        204,
      );
      await server.library.share();
      expect(kept('drime-photos-hidden.json')['entries'], isEmpty);
      expect(drime.named('drime-photos-hidden.json').where((file) => file.trashed), hasLength(1));
      await api.authenticationApi.lockAuthSession();
      expect((await api.authenticationApi.getAuthStatus())!.isElevated, false);
    });

    test('the later change of two phones counts, and none is lost', () async {
      final a = drime.file('a.jpg', iPhone, [1]);
      final b = drime.file('b.jpg', iPhone, [2]);
      await syncNow();
      await call('PATCH', '/assets', {
        'ids': [id(a)],
        'visibility': 'locked',
      });
      final later = now.millisecondsSinceEpoch / 1000 + 60;
      drime.file(
        'drime-photos-hidden.json',
        root,
        utf8.encode(
          jsonEncode({
            'version': 2,
            'entries': [b.id],
            'hashes': [b.sha],
            'marks': [
              {'e': a.id, 's': a.sha, 'h': false, 't': later},
              {'e': b.id, 's': b.sha, 'h': true, 't': later},
            ],
          }),
        ),
        mime: 'application/json',
      );
      await server.library.share();
      await syncNow();
      expect((await appAssets())['a.jpg'].visibility, AssetVisibility.timeline);
      expect((await appAssets())['b.jpg'].visibility, AssetVisibility.locked);
      expect(kept('drime-photos-hidden.json')['entries'], [b.id]);
    });

    test('wrong PINs: the sixth has to wait', () async {
      await unlock();
      await api.authenticationApi.lockAuthSession();
      for (var i = 0; i < 5; i++) {
        expect(await call('POST', '/auth/session/unlock', {'pinCode': '000000'}), 400);
      }
      expect(await call('POST', '/auth/session/unlock', {'pinCode': '123456'}), 429);
    });

    test('favourites, captions, dates and places come back on a new phone', () async {
      final photo = drime.file('a.jpg', iPhone, [1], taken: DateTime.utc(2024, 5, 5, 10));
      await syncNow();
      await api.assetsApi.updateAsset(
        id(photo),
        UpdateAssetDto(isFavorite: const Optional.present(true), description: const Optional.present('At the lake')),
      );
      await call('PATCH', '/assets', {
        'ids': [id(photo)],
        'dateTimeOriginal': '2023-01-02T03:04:05.000+05:30',
        'latitude': 1.5,
        'longitude': 2.5,
      });
      await server.library.share();

      // another phone, or this one after a new installation
      await server.stop();
      for (final name in ['library.json', 'kept.json', 'state.json']) {
        File('${directory.path}/$name').deleteSync();
      }
      await startServer();
      await syncNow();
      final row = (await appAssets())['a.jpg'];
      expect(row.isFavorite, true);
      expect((row.createdAt as DateTime).toUtc(), DateTime.utc(2023, 1, 1, 21, 34, 5));
      expect(row.localDateTime, isNot(null));
      final exif = await ctx.db.select(ctx.db.remoteExifEntity).getSingle();
      expect(exif.description, 'At the lake');
      expect((exif.latitude, exif.longitude), (1.5, 2.5));
    });

    test('changes made without Drime are sent when it is back', () async {
      final photo = drime.file('a.jpg', iPhone, [1]);
      await syncNow();
      drime.failures['drive/file-entries'] = List.filled(5, 503, growable: true);
      await call('PATCH', '/assets', {
        'ids': [id(photo)],
        'isFavorite': true,
      });
      await server.library.share();
      expect(drime.named('fotos-android.json'), isEmpty);
      await server.stop();
      await startServer();
      await server.library.refresh(force: true);
      expect((kept('fotos-android.json')['photos'] as Map).keys, ['${photo.id}']);
    });

    test('albums: made, filled, renamed, emptied, deleted', () async {
      final photos = [
        for (var i = 0; i < 3; i++) drime.file('$i.jpg', iPhone, [i], taken: DateTime.utc(2024, 1, 1 + i)),
      ];
      await syncNow();
      final album = (await api.albumsApi.createAlbum(
        CreateAlbumDto(albumName: 'Lake', assetIds: Optional.present([id(photos[0]), id(photos[1])])),
      ))!;
      expect(album.assetCount, 2);
      expect(album.albumThumbnailAssetId, id(photos[1]));
      final added = (await api.albumsApi.addAssetsToAlbum(album.id, BulkIdsDto(ids: [id(photos[1]), id(photos[2])])))!;
      expect(added.map((answer) => answer.success), [false, true]);
      await syncNow();
      expect(await ctx.db.select(ctx.db.remoteAlbumEntity).get(), hasLength(1));
      expect(await ctx.db.select(ctx.db.remoteAlbumAssetEntity).get(), hasLength(3));

      await api.albumsApi.updateAlbumInfo(album.id, UpdateAlbumDto(albumName: const Optional.present('Sea')));
      await api.albumsApi.removeAssetFromAlbum(album.id, BulkIdsDto(ids: [id(photos[0])]));
      await call('PATCH', '/assets', {
        'ids': [id(photos[1])],
        'visibility': 'locked',
      });
      await syncNow();
      expect((await ctx.db.select(ctx.db.remoteAlbumEntity).getSingle()).name, 'Sea');
      final left = await ctx.db.select(ctx.db.remoteAlbumAssetEntity).get();
      expect(left.map((row) => row.assetId), [id(photos[2])], reason: 'a hidden photo is in no album');

      await api.albumsApi.deleteAlbum(album.id);
      await syncNow();
      expect(await ctx.db.select(ctx.db.remoteAlbumEntity).get(), isEmpty);
      expect(await ctx.db.select(ctx.db.remoteAlbumAssetEntity).get(), isEmpty);
      expect(await appAssets(), hasLength(3));
    });

    test('a stack is one photo', () async {
      final photos = [
        for (var i = 0; i < 3; i++) drime.file('$i.jpg', iPhone, [i]),
      ];
      await syncNow();
      final stack = (await api.stacksApi.createStack(StackCreateDto(assetIds: photos.map(id).toList())))!;
      expect(stack.primaryAssetId, id(photos.first));
      await syncNow();
      expect((await ctx.db.select(ctx.db.stackEntity).getSingle()).primaryAssetId, id(photos.first));
      expect((await appAssets()).values.map((row) => row.stackId), everyElement(stack.id));
      await api.stacksApi.deleteStacks(BulkIdsDto(ids: [stack.id]));
      await syncNow();
      expect(await ctx.db.select(ctx.db.stackEntity).get(), isEmpty);
      expect((await appAssets()).values.map((row) => row.stackId), everyElement(null));
    });

    test('the trash is Drime’s: there and back, and for good only from there', () async {
      final photo = drime.file('IMG_1.HEIC', iPhone, [1]);
      final motion = drime.file('IMG_1.MOV', iPhone, [2], mime: 'video/quicktime');
      final other = drime.file('b.jpg', iPhone, [3]);
      await syncNow();
      // even when it is asked to delete for good
      await api.assetsApi.deleteAssets(AssetBulkDeleteDto(ids: [id(photo)], force: const Optional.present(true)));
      expect((photo.trashed, motion.trashed, other.trashed), (true, true, false));
      await syncNow();
      expect((await appAssets())['IMG_1.HEIC'].deletedAt, isNot(null));

      expect((await api.trashApi.restoreAssets(BulkIdsDto(ids: [id(photo)])))!.count, 1);
      expect((photo.trashed, motion.trashed), (false, false));
      await syncNow();
      expect((await appAssets())['IMG_1.HEIC'].deletedAt, null);
      expect((await appAssets())['IMG_1.HEIC'].livePhotoVideoId, id(motion));

      await api.assetsApi.deleteAssets(AssetBulkDeleteDto(ids: [id(other)]));
      final document = drime.file('taxes.pdf', null, [9], mime: 'application/pdf')..trashed = true;
      mayErase = true;
      expect((await api.trashApi.emptyTrash())!.count, 1);
      expect(drime.erased, [other.id]);
      expect(drime.files, contains(document.id), reason: 'only what the app shows');
      await syncNow();
      expect((await appAssets()).keys, unorderedEquals(['IMG_1.HEIC', 'IMG_1.MOV']));
    });

    test('something restored elsewhere in the meantime is not deleted for good', () async {
      final photo = drime.file('a.jpg', iPhone, [1])..trashed = true;
      await syncNow();
      photo.trashed = false;
      await expectLater(api.trashApi.emptyTrash(), throwsA(isA<ApiException>().having((e) => e.code, 'code', 409)));
      expect(drime.files, contains(photo.id));
    });

    test('a file in the trash does not stand in for the same photo on this phone', () async {
      final photo = drime.file('a.jpg', iPhone, [1])..trashed = true;
      await syncNow();
      expect((await appAssets())['a.jpg'].checksum, isNot(DrimeItem.toBase64(photo.sha)));
    });

    test('hidden photos in the trash are not shown there', () async {
      final photo = drime.file('a.jpg', iPhone, [1]);
      await syncNow();
      await unlock();
      await call('PATCH', '/assets', {
        'ids': [id(photo)],
        'visibility': 'locked',
      });
      await call('DELETE', '/assets', {
        'ids': [id(photo)],
      });
      expect(photo.trashed, true);
      await syncNow();
      expect(await appAssets(), isEmpty);
      expect((await api.trashApi.emptyTrash())!.count, 0);
    });

    test('a file of this phone is proven only when Drime holds exactly that', () async {
      final same = drime.file('same.jpg', iPhone, [1, 2, 3]);
      final other = drime.file('other.jpg', iPhone, [1, 2, 4]);
      final trashed = drime.file('trashed.jpg', iPhone, [5]);
      final large = drime.file('large.mp4', iPhone, bytes(3000), mime: 'video/mp4');
      await syncNow();
      trashed.trashed = true;
      drime.failures['file-entries/${large.id}/verify-integrity'] = [504, 504];
      final response = await client.post(
        uri('/api/drime/prove'),
        body: jsonEncode({
          'files': {
            id(same): phoneFile('1', [1, 2, 3]).path,
            id(other): phoneFile('2', [1, 2, 3]).path,
            id(trashed): phoneFile('3', [5]).path,
            id(large): phoneFile('4', bytes(3000)).path,
            DrimeServer.assetId(1): phoneFile('5', [1]).path,
          },
        }),
      );
      final proven = {
        for (final line in const LineSplitter().convert(response.body))
          if (jsonDecode(line) case {'id': final String id, 'proven': true}) id,
      };
      expect(proven, {id(same), id(large)});
    });

    test('photos of this day in earlier years are a memory, without those of an album left out', () async {
      final today = DateTime.now();
      final then = DateTime(today.year - 2, today.month, today.day, 12);
      final photo = drime.file('a.jpg', iPhone, [1], taken: then);
      final excluded = drime.file('b.jpg', iPhone, [2], taken: then);
      drime.file('c.jpg', iPhone, [3], taken: then.add(const Duration(days: 40)));
      await syncNow();
      final album = (await api.albumsApi.createAlbum(
        CreateAlbumDto(albumName: 'Work', assetIds: Optional.present([id(excluded)])),
      ))!;
      await call('PATCH', '/albums/${album.id}', {'excluded': true});
      await syncNow();
      expect(await ctx.db.select(ctx.db.memoryEntity).get(), hasLength(today.month == 2 && today.day == 29 ? 0 : 1));
      final rows = await ctx.db.select(ctx.db.memoryAssetEntity).get();
      expect(rows.map((row) => row.assetId), [id(photo)]);
    });

    test('search by name, kind, favourite and caption', () async {
      final beach = drime.file('beach.jpg', iPhone, [1]);
      drime.file('beach.mp4', iPhone, [2], mime: 'video/mp4');
      final hidden = drime.file('beach 2.jpg', iPhone, [3]);
      await syncNow();
      await call('PATCH', '/assets', {
        'ids': [id(hidden)],
        'visibility': 'locked',
      });
      await call('PATCH', '/assets', {
        'ids': [id(beach)],
        'isFavorite': true,
        'description': 'Sunset',
      });
      Future<List<String>> find(MetadataSearchDto wanted) async =>
          (await api.searchApi.searchAssets(wanted))!.assets.items.map((item) => item.originalFileName).toList();
      expect(
        await find(MetadataSearchDto(originalFileName: const Optional.present('BEACH'))),
        unorderedEquals(['beach.jpg', 'beach.mp4']),
      );
      expect(await find(MetadataSearchDto(type: const Optional.present(AssetTypeEnum.VIDEO))), ['beach.mp4']);
      expect(await find(MetadataSearchDto(isFavorite: const Optional.present(true))), ['beach.jpg']);
      expect(await find(MetadataSearchDto(description: const Optional.present('sun'))), ['beach.jpg']);
    });

    test('folders are those in Drime, also ones another device chose elsewhere', () async {
      drime.file('a.jpg', drime.folder('Paris', iPhone), [1]);
      final place = drime.folder('Backup', drime.folder('Mine'));
      drime.file('b.jpg', place, [2]);
      drime.file(
        'drime-photos-folders.json',
        root,
        utf8.encode(
          jsonEncode({
            'version': 1,
            'folders': [
              {'id': place.id, 'path': 'Mine/Backup'},
              {'id': 99999, 'path': 'Gone'},
              {'id': 5, 'path': 'Shared', 'workspace': 3},
            ],
          }),
        ),
        mime: 'application/json',
      );
      await syncNow();
      expect(await api.viewApi.getUniqueOriginalPaths(), ['Mine/Backup', 'iPhone/Paris']);
      expect((await api.viewApi.getAssetsByOriginalPath('Mine/Backup'))!.single.originalFileName, 'b.jpg');
    });

    test('view only: nothing can be changed, and nothing is written to Drime', () async {
      final photo = drime.file('a.jpg', iPhone, [1]);
      await syncNow();
      await client.post(uri('/api/drime/mode'), body: '{"viewOnly":true}');
      expect(
        await call('PATCH', '/assets', {
          'ids': [id(photo)],
          'isFavorite': true,
        }),
        403,
      );
      expect(
        await call('DELETE', '/assets', {
          'ids': [id(photo)],
        }),
        403,
      );
      expect(await call('POST', '/trash/empty'), 403);
      expect(await call('POST', '/albums', {'albumName': 'x'}), 403);
      expect(drime.calls.where((call) => call.startsWith('POST')), isEmpty);
    });
  });

  group('backup', () {
    test('a photo goes into the folder of this phone, with its date and place', () async {
      drime.folder('iPhone', drime.folder('Camera uploads'));
      final file = phoneFile('IMG_1.jpg', bytes(20000));
      final lines = await backUp(file);
      final stored = drime.named('IMG_1.jpg').single;
      expect(drime.path(stored), 'Camera uploads/Galaxy S25/IMG_1.jpg');
      expect(stored.data, file.readAsBytesSync());
      expect(stored.metadata?['exifData'], {
        'DateTimeOriginal': '2026-07-04T09:30:00.000Z',
        'latitude': 30.7,
        'longitude': 76.8,
        'ImageWidth': 4000,
        'ImageHeight': 3000,
      });
      expect(lines.last, {'id': DrimeServer.assetId(stored.id)});
      expect(lines.first, {'sent': 20000, 'total': 20000});

      await syncNow();
      expect((await appAssets())['IMG_1.jpg'].checksum, DrimeItem.toBase64(stored.sha));
    });

    test('a large video goes in parts, and arrives whole', () async {
      final file = phoneFile('VID.mp4', bytes(20 << 20));
      final lines = await backUp(file, album: 'Trip/2026');
      final stored = drime.named('VID.mp4').single;
      expect(drime.path(stored), 'Camera uploads/Galaxy S25/Trip-2026/VID.mp4');
      expect(listEquals(stored.data, file.readAsBytesSync()), true);
      expect(drime.asked('PUT storage/part'), 3);
      final sent = lines.where((line) => line['sent'] != null).map((line) => line['sent'] as int).toList();
      expect(sent, orderedEquals([...sent]..sort()));
      expect(sent.last, 20 << 20);
    });

    test('content that Drime has is not sent again', () async {
      final elsewhere = drime.file('old name.jpg', drime.folder('My pictures'), [1, 2, 3]);
      final lines = await backUp(phoneFile('IMG_1.jpg', [1, 2, 3]));
      expect(lines.last, {'id': DrimeServer.assetId(elsewhere.id)});
      expect(drime.asked('s3/'), 0);
      await syncNow();
      expect((await appAssets()).keys, ['old name.jpg']);

      now = now.add(const Duration(hours: 1));
      await syncNow();
      expect((await appAssets()).keys, ['old name.jpg'], reason: 'still known after the next listing');
      elsewhere.trashed = true;
      now = now.add(const Duration(hours: 1));
      await syncNow();
      final trashed = (await appAssets()).values.single;
      expect(trashed.deletedAt, isNot(null));
      expect(trashed.checksum, isNot(DrimeItem.toBase64(elsewhere.sha)), reason: 'in the trash it is no backup');
    });

    test('a file without a hash is compared by Drime', () async {
      final root = drime.folder('Camera uploads');
      drime.file('IMG_1.jpg', root, [1, 2, 3], hashed: false);
      drime.file('IMG_2.jpg', root, [4, 5, 6], hashed: false);
      await backUp(phoneFile('IMG_1.jpg', [1, 2, 3]));
      expect(drime.asked('s3/'), 0);
      await backUp(phoneFile('IMG_2.jpg', [9, 9, 9]));
      expect(drime.named('IMG_2.jpg'), hasLength(2));
    });

    test('copies in the trash and in shared albums are no backup', () async {
      drime.file('a.jpg', null, [1]).trashed = true;
      drime.file('b.jpg', drime.folder('Summer', drime.folder('Shared', drime.folder('Fotos'))), [2]);
      await backUp(phoneFile('a.jpg', [1]));
      await backUp(phoneFile('b.jpg', [2]));
      expect(drime.named('a.jpg'), hasLength(2));
      expect(drime.named('b.jpg'), hasLength(2));
    });

    test('a taken name gets a number instead of replacing the other file', () async {
      final folder = drime.folder('Galaxy S25', drime.folder('Camera uploads'));
      final other = drime.file('IMG_1.jpg', folder, [1]);
      await backUp(phoneFile('IMG_1.jpg', [2]));
      expect(other.data, [1]);
      expect(drime.named('IMG_1 (1).jpg').single.data, [2]);
    });

    test('many at once: every folder once, every file once', () async {
      await Future.wait([
        for (var i = 0; i < 20; i++) backUp(phoneFile('$i.jpg', [i ~/ 2, 7]), album: 'A${i % 3}', name: 'same.jpg'),
      ]);
      expect(
        drime.files.values.where((file) => file.folder).map(drime.path),
        unorderedEquals([
          'Camera uploads',
          'Camera uploads/Galaxy S25',
          'Camera uploads/Galaxy S25/A0',
          'Camera uploads/Galaxy S25/A1',
          'Camera uploads/Galaxy S25/A2',
        ]),
      );
      expect(drime.files.values.where((file) => !file.folder), hasLength(10));
    });

    test('a file that changed since it was checked is not sent', () async {
      final lines = await backUp(phoneFile('a.jpg', [1]), checksum: 'something else');
      expect(lines.last['status'], 409);
      expect(drime.asked('s3/'), 0);
    });

    test('a failed upload is said, and the next try works', () async {
      drime.failures['s3/entries'] = List.filled(5, 500, growable: true);
      final file = phoneFile('a.jpg', [1]);
      expect((await backUp(file)).last['error'], isNotEmpty);
      expect(drime.named('a.jpg'), isEmpty);
      expect((await backUp(file)).last['id'], isNotNull);
      expect(drime.named('a.jpg'), hasLength(1));
    });

    test('a full Drive is said', () async {
      drime.failures['s3/simple/presign'] = [507, 507, 507, 507, 507];
      expect((await backUp(phoneFile('a.jpg', [1]))).last['status'], 507);
    });
  });

  group('other phones', () {
    test('are named, and disconnecting ends the sign-in everywhere but touches no photo', () async {
      final root = drime.folder('Camera uploads');
      final iphone = drime.folder('iPhone', root);
      drime.folder('Galaxy S25', root);
      drime.file('IMG_1.HEIC', iphone, bytes(10));
      final answer = jsonDecode((await client.post(uri('/api/drime/devices'))).body) as Map;
      expect(answer, {
        'others': ['iPhone'],
        'canDisconnect': true,
      });
      expect((await client.post(uri('/api/drime/disconnect'))).statusCode, 200);
      expect(drime.authorizationEnded, isTrue);
      expect(store.tokens, isNull);
      expect(drime.named('IMG_1.HEIC').single.trashed, isFalse);
    });

    test('view only backs nothing up, also after a restart', () async {
      await client.post(uri('/api/drime/mode'), body: jsonEncode({'viewOnly': true}));
      final file = phoneFile('a.jpg', bytes(10));
      Future<int> attempt() async =>
          (await client.post(uri('/api/drime/backup'), body: jsonEncode({'path': file.path}))).statusCode;
      expect(await attempt(), 403);
      await server.stop();
      await startServer();
      expect(await attempt(), 403);
      expect(drime.named('a.jpg'), isEmpty);
    });
  });

  test('the app hears of a new photo over its web socket', () async {
    final socket = await WebSocket.connect(
      uri('/api/socket.io/?EIO=4&transport=websocket').replace(scheme: 'ws').toString(),
      headers: {'cookie': 'immich_access_token=secret'},
    );
    final messages = StreamIterator(socket.cast<String>());
    await messages.moveNext();
    expect(messages.current, startsWith('0{'));
    socket.add('40');
    await messages.moveNext();
    expect(messages.current, startsWith('40{'));
    await backUp(phoneFile('new.jpg', bytes(10)));
    await messages.moveNext();
    expect(messages.current, '42["on_asset_update",{}]');
    await socket.close();
  });

  test('a cancelled upload leaves nothing in Drime', () async {
    drime.partDelay = const Duration(milliseconds: 300);
    final service = DrimeService(uri(''), 'secret');
    final cancel = Completer<void>();
    final upload = service.backUp(
      {'path': phoneFile('long.mp4', bytes(40 << 20)).path, 'name': 'long.mp4', 'taken': 0},
      cancel: cancel.future,
      progress: (sent, _) => cancel.isCompleted ? null : cancel.complete(),
    );
    await expectLater(
      upload,
      throwsA(isA<DrimeException>().having((error) => error.status, 'status', DrimeService.cancelled)),
    );
    expect(drime.named('long.mp4'), isEmpty);
  });

  group('two engines of the app', () {
    late DrimeInstallation installation;
    setUp(() async => installation = await DrimeInstallation.open(directory, () async => 'Galaxy/S25'));

    DrimeKeeper keeper() => DrimeKeeper(installation, () {
      final drimeApi = DrimeApi(store, site: drime.site);
      return DrimeServer(
        api: drimeApi,
        library: DrimeLibrary(drimeApi, device: installation.device, directory: directory),
        secret: installation.secret,
        directory: directory,
      );
    }, pause: const Duration(milliseconds: 50));

    test('share one server, and the other takes over when it goes', () async {
      final first = keeper();
      final second = keeper();
      final a = Completer<int>();
      final b = Completer<int>();
      unawaited(first.run(a.complete));
      final port = await a.future;
      var over = false;
      final waiting = second.run(b.complete).then((_) => over = true);
      expect(await b.future, port);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(over, isFalse, reason: 'there must never be two');
      await first.stop();
      await waiting.timeout(const Duration(seconds: 5));
      expect(await DrimeKeeper.isOurs(port, installation.secret), isTrue);
      expect(await DrimeKeeper.isOurs(port, 'another'), isFalse);
      await second.stop();
    });

    test('a port that another app has taken is left to it', () async {
      final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final asked = <String>[];
      other.listen((request) {
        asked.add('${request.uri} ${request.headers}');
        unawaited((request.response..write('{}')).close());
      });
      installation.port = other.port;
      final port = Completer<int>();
      final own = keeper();
      await own.run(port.complete);
      expect(await port.future, isNot(other.port));
      expect(asked.join(), isNot(contains(installation.secret)));
      await own.stop();
      await other.close(force: true);
    });

    test('the secret and the name of the phone stay', () async {
      final again = await DrimeInstallation.open(directory, () async => 'Another');
      expect(again.secret, installation.secret);
      expect(again.secret.length, greaterThan(40));
      expect(again.device, 'Galaxy-S25');
    });
  });
}
