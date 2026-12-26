import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_library.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';
import 'package:immich_mobile/drime/drime_server.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:path_provider/path_provider.dart';

/// The tokens for Drime, encrypted with a key of the phone's keystore
class DrimeSecureStore implements DrimeTokenStore {
  static const _key = 'drime.tokens';
  final FlutterSecureStorage _storage;

  const DrimeSecureStore([this._storage = const FlutterSecureStorage()]);

  @override
  Future<DrimeTokens?> read() async {
    final text = await _storage.read(key: _key);
    return text == null ? null : DrimeTokens.fromJson(jsonDecode(text) as Map<String, dynamic>);
  }

  @override
  Future<void> write(DrimeTokens? tokens) =>
      tokens == null ? _storage.delete(key: _key) : _storage.write(key: _key, value: jsonEncode(tokens.toJson()));
}

/// What stays the same for this installation: the secret of the server, its port and the folder of this phone in Drime
class DrimeInstallation {
  final Directory directory;
  final String secret;
  final String device;

  const DrimeInstallation._(this.directory, this.secret, this.device);

  static Future<DrimeInstallation> open(Directory directory, Future<String> Function() deviceName) async {
    await directory.create(recursive: true);
    return DrimeInstallation._(
      directory,
      await _once(File('${directory.path}/secret'), () async => DrimeOAuth.random()),
      await _once(File('${directory.path}/device'), () async => DrimeLibrary.folderName(await deviceName())),
    );
  }

  /// The content of [file], made the first time. The app and its background work may both be the first: a link is made
  /// only once, so both read the same afterwards.
  static Future<String> _once(File file, Future<String> Function() make) async {
    if (!file.existsSync()) {
      final own = File('${file.path}.$pid.${identityHashCode(file)}.new');
      await own.writeAsString(await make(), flush: true);
      try {
        await file.create(exclusive: true);
        await own.rename(file.path);
      } on PathExistsException {
        await own.delete();
      }
    }
    for (var i = 0; i < 100; i++) {
      final text = await file.readAsString();
      if (text.isNotEmpty) {
        return text;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // the app ended between making the file and filling it
    await file.delete();
    return _once(file, make);
  }

  File get _port => File('${directory.path}/port');

  int? get port {
    try {
      return int.tryParse(_port.readAsStringSync());
    } on FileSystemException {
      return null;
    }
  }

  set port(int? value) => _port.writeAsStringSync('$value', flush: true);
}

/// Keeps one [DrimeServer] running for the app and its background work, which are separate Flutter engines of the same
/// process and come and go. Each has a [run] of its own; the one that gets the port serves both, the other one waits
/// for the port to become free. There must never be two, because Drime takes a repeated refresh token for a stolen one.
class DrimeKeeper {
  final DrimeInstallation installation;
  final DrimeServer Function() make;
  final Duration pause;

  bool _stopped = false;
  DrimeServer? _server;

  DrimeKeeper(this.installation, this.make, {this.pause = const Duration(seconds: 1)});

  /// Tells the port once a server answers there, its own or that of the other engine.
  Future<void> run(void Function(int port) ready) async {
    int? told;
    void tell(int port) {
      if (told != port) {
        told = port;
        ready(port);
      }
    }

    while (!_stopped) {
      final wanted = installation.port;
      final server = make();
      try {
        await server.start(wanted ?? 0);
        if (_stopped) {
          await server.stop();
          return;
        }
        _server = server;
        installation.port = server.port;
        tell(server.port);
        return;
      } on SocketException {
        await server.stop();
      }
      if (wanted != null && await isOurs(wanted, installation.secret)) {
        tell(wanted);
      } else if (wanted != null && installation.port == wanted) {
        // another app has the port: another one from now on
        installation.port = 0;
        continue;
      }
      await Future<void>.delayed(pause);
    }
  }

  Future<void> stop() async {
    _stopped = true;
    await _server?.stop();
  }

  /// Whether the server at [port] knows the [secret], without telling it.
  static Future<bool> isOurs(int port, String secret) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final nonce = DrimeOAuth.random();
      final request = await client.getUrl(Uri.parse('http://127.0.0.1:$port/api/drime/hello?nonce=$nonce'));
      final response = await request.close().timeout(const Duration(seconds: 5));
      final proof = (jsonDecode(await utf8.decodeStream(response)) as Map)['proof'];
      return proof is String && DrimeOAuth.same(proof, DrimeServer.prove(secret, nonce));
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}

typedef _Start = ({SendPort ready, RootIsolateToken token, String directory});

/// The connection of this engine to the server.
class DrimeService {
  static DrimeService? _instance;
  static DrimeService get instance => _instance!;

  @visibleForTesting
  static set instance(DrimeService service) => _instance = service;

  final Uri site;
  final String secret;

  /// Status of an upload that was cancelled
  static const cancelled = 499;

  const DrimeService(this.site, this.secret);

  String get endpoint => '$site/api';

  /// Starts the server in an isolate of its own, so that reading and sending never hold up the screen.
  static Future<DrimeService> start() async {
    final running = _instance;
    if (running != null) {
      return running;
    }
    final support = await getApplicationSupportDirectory();
    final directory = Directory('${support.path}/drime');
    final installation = await DrimeInstallation.open(directory, _deviceName);
    final ready = ReceivePort();
    await Isolate.spawn<_Start>(
      _serve,
      (ready: ready.sendPort, token: RootIsolateToken.instance!, directory: directory.path),
      debugName: 'drime',
      errorsAreFatal: false,
    );
    final port = await ready.first.timeout(const Duration(seconds: 30)) as int;
    return _instance = DrimeService(Uri.parse('http://127.0.0.1:$port'), installation.secret);
  }

  static Future<String> _deviceName() async {
    final info = await DeviceInfoPlugin().androidInfo;
    final name = info.name.trim();
    return name.isNotEmpty ? name : '${info.manufacturer} ${info.model}'.trim();
  }

  static Future<void> _serve(_Start start) async {
    BackgroundIsolateBinaryMessenger.ensureInitialized(start.token);
    DartPluginRegistrant.ensureInitialized();
    final directory = Directory(start.directory);
    final installation = await DrimeInstallation.open(directory, () async => throw StateError('already named'));
    final keeper = DrimeKeeper(installation, () {
      final api = DrimeApi(const DrimeSecureStore());
      return DrimeServer(
        api: api,
        library: DrimeLibrary(api, device: installation.device, directory: directory),
        secret: installation.secret,
        directory: directory,
      );
    });
    await keeper.run(start.ready.send);
  }

  /// Points the app to the server, whose port can be another one than last time.
  Future<void> attach(ApiService api) async {
    await Store.put(StoreKey.serverEndpoint, endpoint);
    await Store.put(StoreKey.serverUrl, endpoint);
    api.setEndpoint(endpoint);
    await NetworkRepository.setHeaders(const {}, [
      endpoint,
    ], token: Store.tryGet(StoreKey.accessToken) == null ? null : secret);
  }

  /// A call to the part of the server that Immich's does not have. Throws a [DrimeException] with what to tell the person.
  Future<Map<String, dynamic>> call(String path, [Map<String, Object?> body = const {}]) async {
    final client = HttpClient();
    try {
      final request = await _post(client, path, body);
      final response = await request.close();
      final json = jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;
      if (response.statusCode != HttpStatus.ok) {
        throw DrimeException(response.statusCode, '${json['message']}');
      }
      return json;
    } finally {
      client.close(force: true);
    }
  }

  Future<HttpClientRequest> _post(HttpClient client, String path, Map<String, Object?> body) async {
    final request = await client.postUrl(site.resolve('/api/drime/$path'));
    request.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $secret')
      ..contentType = ContentType.json;
    request.write(jsonEncode(body));
    return request;
  }

  /// Sends a file of this phone to Drime. The ID of its item, once Drime holds it. After [cancel] nothing more is sent.
  Future<String> backUp(
    Map<String, Object?> file, {
    void Function(int sent, int total)? progress,
    Future<void>? cancel,
  }) async {
    final client = HttpClient();
    final job = DrimeOAuth.random();
    var done = false;
    unawaited(
      cancel?.then((_) async {
        if (!done) {
          await call('backup/cancel', {'job': job}).then((_) {}, onError: (_) {});
        }
      }),
    );
    try {
      final request = await _post(client, 'backup', {...file, 'job': job});
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        final json = jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;
        throw DrimeException(response.statusCode, '${json['message']}');
      }
      // Drime shows a sign of life every ten seconds
      final lines = response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(minutes: 2));
      await for (final line in lines) {
        switch (jsonDecode(line)) {
          case {'id': final String id}:
            return id;
          case {'error': final String error, 'status': final int status}:
            throw DrimeException(status, error);
          case {'sent': final int sent, 'total': final int total}:
            progress?.call(sent, total);
        }
      }
      throw const DrimeException(0, 'The upload was interrupted.');
    } finally {
      done = true;
      client.close(force: true);
    }
  }
}
