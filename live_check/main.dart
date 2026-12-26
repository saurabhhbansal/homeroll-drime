import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_library.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';
import 'package:immich_mobile/drime/drime_server.dart';

// The logs are public: only counts and yes or no.

class _Store implements DrimeTokenStore {
  DrimeTokens? tokens;

  @override
  Future<DrimeTokens?> read() async => tokens;

  @override
  Future<void> write(DrimeTokens? tokens) async => this.tokens = tokens;
}

var _failures = 0;

void check(String what, bool ok, [String detail = '']) {
  stdout.writeln('CHECK $what: ${ok ? 'ok' : 'FAILED'}${detail.isEmpty ? '' : ' ($detail)'}');
  if (!ok) {
    _failures++;
  }
}

String _plain(Object error) =>
    error is DrimeException ? 'Drime status ${error.status}' : 'error of type ${error.runtimeType}';

final _random = Random.secure();

/// A real picture with content of its own every time, so that Drime makes a small one of it
Uint8List picture(int side) {
  Uint8List chunk(String type, List<int> data) {
    final body = [...ascii.encode(type), ...data];
    var crc = 0xffffffff;
    for (final byte in body) {
      crc ^= byte;
      for (var bit = 0; bit < 8; bit++) {
        crc = crc.isOdd ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
      }
    }
    final head = ByteData(4)..setUint32(0, data.length);
    final tail = ByteData(4)..setUint32(0, crc ^ 0xffffffff);
    return Uint8List.fromList([...head.buffer.asUint8List(), ...body, ...tail.buffer.asUint8List()]);
  }

  final size = ByteData(13)
    ..setUint32(0, side)
    ..setUint32(4, side)
    ..setUint8(8, 8)
    ..setUint8(9, 2);
  final lines = BytesBuilder();
  for (var y = 0; y < side; y++) {
    lines.addByte(0);
    lines.add(List.generate(side * 3, (_) => _random.nextInt(256)));
  }
  return Uint8List.fromList([
    ...const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a],
    ...chunk('IHDR', size.buffer.asUint8List()),
    ...chunk('IDAT', zlib.encode(lines.takeBytes())),
    ...chunk('IEND', const []),
  ]);
}

Future<void> main() async {
  final token = Platform.environment['DRIME_TOKEN'] ?? '';
  if (token.isEmpty) {
    stdout.writeln('CHECK key: FAILED (no Drime key for this run)');
    exit(1);
  }
  final directory = await Directory.systemTemp.createTemp('fotos');
  final store = _Store()..tokens = DrimeTokens.personal(token);
  final api = DrimeApi(store);
  final root = 'Fotos Android check ${DrimeOAuth.random(6)}';
  final library = DrimeLibrary(api, device: 'Check phone', directory: directory, root: root);
  final server = DrimeServer(api: api, library: library, secret: 'secret', directory: directory);
  final client = HttpClient();

  Future<HttpClientResponse> call(
    String method,
    String path, {
    Object? body,
    Map<String, String> headers = const {},
  }) async {
    final request = await client.openUrl(method, Uri.parse('http://127.0.0.1:${server.port}/api$path'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer secret');
    headers.forEach(request.headers.set);
    if (body != null) {
      request.write(jsonEncode(body));
    }
    return request.close();
  }

  Future<List<Map<String, dynamic>>> lines(String method, String path, Object body) async {
    final response = await call(method, path, body: body);
    return [
      for (final line in const LineSplitter().convert(await utf8.decodeStream(response)))
        jsonDecode(line) as Map<String, dynamic>,
    ];
  }

  Future<List<Map<String, dynamic>>> sync() async {
    final events = await lines('POST', '/sync/stream', {
      'types': ['AuthUsersV1', 'AssetsV2', 'AssetExifsV1'],
    });
    final last = events.last;
    await (await call(
      'POST',
      '/sync/ack',
      body: {
        'acks': [last['ack']],
      },
    )).drain<void>();
    return last['type'] == 'SyncResetV1' ? sync() : events;
  }

  Future<Map<String, dynamic>> backUp(File file, String name, {String? album}) async =>
      (await lines('POST', '/drime/backup', {
        'path': file.path,
        'name': name,
        'album': album,
        'taken': DateTime.utc(2024, 5, 4, 3, 2, 1).millisecondsSinceEpoch,
        'latitude': 48.0,
        'longitude': 11.0,
        'checksum': base64Encode(sha256.convert(await file.readAsBytes()).bytes),
        'job': name,
      })).last;

  int entryId(Object? asset) => int.parse('$asset'.substring(24), radix: 16);

  try {
    await server.start(0);
    final me = await call('GET', '/users/me');
    check('the account is read', me.statusCode == 200);
    await me.drain<void>();
    final storage = jsonDecode(await utf8.decodeStream(await call('GET', '/server/storage'))) as Map;
    check('the storage is read', (storage['diskSizeRaw'] as num) > 0);

    // the listing of the real library, only counted
    final watch = Stopwatch()..start();
    final real = DrimeLibrary(api, device: 'Check phone', directory: Directory('${directory.path}/real')..createSync());
    await real.refresh();
    final items = real.items;
    check(
      'the library is listed',
      true,
      '${items.length} items, ${items.where((i) => i.isTrashed).length} of them in the trash, ${items.where((i) => i.isHidden).length} hidden, ${items.where((i) => i.isVideo).length} videos, '
          '${items.where((i) => i.motionId != null).length} with motion, '
          '${items.where((i) => i.entry.fileHash == null).length} without a hash, '
          '${items.where((i) => i.entry.thumbnail == null).length} without a small picture, '
          '${items.where((i) => i.entry.capturedAt == null).length} without a capture time, ${watch.elapsed.inSeconds} s',
    );
    await real.close();

    check('an empty library syncs', (await sync()).where((e) => e['type'] == 'AssetV2').isEmpty);

    final small = File('${directory.path}/small')..writeAsBytesSync(picture(200));
    final large = File('${directory.path}/large')..writeAsBytesSync(picture(1800));
    final first = await backUp(small, 'one.png');
    check('a small picture is backed up', first['id'] != null, 'status ${first['status'] ?? 'none'}');
    final second = await backUp(large, 'two.png', album: 'Holiday');
    check('a large picture is backed up in parts', second['id'] != null, '${large.lengthSync() >> 20} MB');
    final again = await backUp(small, 'other name.png', album: 'Holiday');
    check('the same content is not sent twice', again['id'] == first['id']);

    for (final (what, file, reply) in [('small', small, first), ('large', large, second)]) {
      final hash = sha256.convert(file.readAsBytesSync()).toString();
      check('Drime confirms the $what file', await api.verify(entryId(reply['id']), hash));
      final wrong = await api.verify(entryId(reply['id']), 'a' * 64).then((ok) => ok, onError: (_) => false);
      check('Drime does not confirm a wrong hash for the $what file', !wrong);
      final original = await call('GET', '/assets/${reply['id']}/original');
      final bytes = await original.fold(BytesBuilder(copy: false), (all, part) => all..add(part));
      check('the $what file comes back whole', sha256.convert(bytes.takeBytes()).toString() == hash);
    }

    final part = await call('GET', '/assets/${second['id']}/original', headers: {'range': 'bytes=100-199'});
    final got = await part.fold(BytesBuilder(copy: false), (all, bytes) => all..add(bytes));
    final wanted = large.readAsBytesSync().sublist(100, 200);
    check(
      'a part of a file comes back',
      part.statusCode == 206 && base64Encode(got.takeBytes()) == base64Encode(wanted),
    );

    final events = await sync();
    final assets = events.where((e) => e['type'] == 'AssetV2').map((e) => e['data'] as Map).toList();
    check('both arrive in the app', assets.length == 2, '${assets.length}');
    check(
      'with the time they were taken',
      assets.every((a) => '${a['fileCreatedAt']}'.startsWith('2024-05-04T03:02:01')),
    );
    check('nothing new syncs nothing', (await sync()).where((e) => e['type'] == 'AssetV2').isEmpty);

    await library.refresh(force: true);
    check('a new listing finds the same', library.items.length == 2);
    check('and changes nothing in the app', (await sync()).where((e) => '${e['type']}'.startsWith('Asset')).isEmpty);
    check('Drime keeps the hashes', library.items.every((i) => i.entry.fileHash != null));

    var status = 0;
    for (var attempt = 0; attempt < 6 && status != 200; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 3));
      final thumbnail = await call('GET', '/assets/${second['id']}/thumbnail?size=thumbnail');
      status = thumbnail.statusCode;
      await thumbnail.drain<void>();
    }
    check('a small picture is served', status == 200, 'status $status');
    // what the person changes: into the lists in Drime, and back as another phone reads them
    final (one, two) = (first['id'], second['id']);
    Future<int> change(String method, String path, [Object? body]) async {
      final response = await call(method, path, body: body);
      await response.drain<void>();
      return response.statusCode;
    }

    await change('PATCH', '/assets', {
      'ids': [one],
      'isFavorite': true,
      'description': 'Check',
    });
    await change('PATCH', '/assets', {
      'ids': [two],
      'visibility': 'locked',
    });
    await library.share();
    final other = DrimeLibrary(
      api,
      device: 'Other phone',
      directory: Directory('${directory.path}/other')..createSync(),
      root: root,
    );
    await other.refresh();
    DrimeItem? there(Object? id) => other.item(entryId(id));
    check('a hidden photo is hidden on another phone', there(two)?.isHidden == true && there(one)?.isHidden == false);
    check('a favourite and its caption arrive there', switch (there(one)) {
      final item? =>
        other.notes.photo(item.entry, 'favorite') == true && other.notes.photo(item.entry, 'description') == 'Check',
      null => false,
    });
    check('a second change replaces the lists', await () async {
      await change('PATCH', '/assets', {
        'ids': [one],
        'isFavorite': false,
      });
      await library.share();
      final top = await api.findFolder(root, null);
      final names = [
        for (final entry in await api.children(top))
          if (!entry.isFolder) entry.name,
      ];
      return names.where((name) => name.endsWith('.json')).length == 2;
    }());

    check(
      'a photo goes to the trash',
      await change('DELETE', '/assets', {
            'ids': [one],
          }) ==
          204,
    );
    await other.refresh(force: true);
    check('and is there for another phone', there(one)?.isTrashed == true);
    check(
      'it comes back',
      await change('POST', '/trash/restore/assets', {
            'ids': [one],
          }) ==
          200,
    );
    await other.refresh(force: true);
    check('into its folder', there(one)?.isTrashed == false && there(one)?.folder == 'Check phone');
    check('what is not in the trash is not deleted for good', await () async {
      try {
        await api.erase([library.entry(entryId(one))!]);
        return false;
      } on DrimeException catch (error) {
        return error.status == 409;
      }
    }());
    await other.close();
  } catch (error) {
    check('the run', false, _plain(error));
  } finally {
    try {
      final folder = await api.findFolder(root, null);
      if (folder != null) {
        await api.json(
          'POST',
          'file-entries/delete',
          body: {
            'entryIds': [folder.id],
            'deleteForever': false,
          },
        );
      }
      check('the test folder is in the trash', await api.findFolder(root, null) == null);
    } catch (error) {
      check('the test folder is in the trash', false, _plain(error));
    }
    await server.stop();
    client.close(force: true);
    await directory.delete(recursive: true);
  }
  exit(_failures == 0 ? 0 : 1);
}
