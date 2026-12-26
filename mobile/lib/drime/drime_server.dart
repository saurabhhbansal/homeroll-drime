import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_library.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';

/// Answers the calls the app makes to an Immich server from Drime, on 127.0.0.1 inside the app. The iPhone app does the
/// same in `LocalServer.swift`.
///
/// Every app on the phone can reach 127.0.0.1, so all calls but the first few in `_answer` need the [secret] that only
/// this app knows. Nothing here deletes: such a call is refused, whoever makes it.
class DrimeServer {
  static const _json = 'application/json; charset=utf-8';

  /// How often a sync that waits for Drime shows that it is alive (the app gives up after 60 seconds of silence)
  final Duration heartbeat;
  final DrimeApi api;
  final DrimeLibrary library;
  final String secret;
  final Directory directory;

  HttpServer? _server;
  DrimeAccount? _account;
  _SignIn? _signIn;

  /// What the app holds since its last completed sync: item → fingerprint. null: unknown, it has to start from nothing.
  Map<String, String>? _synced;
  final Map<String, Map<String, String>> _offered = {};
  int _streams = 0;

  /// Another phone is the one that changes this account: here it is only looked at
  bool _viewOnly = false;
  final Set<WebSocket> _sockets = {};
  final Set<String> _cancelled = {};
  Timer? _telling;

  DrimeServer({
    required this.api,
    required this.library,
    required this.secret,
    required this.directory,
    this.heartbeat = const Duration(seconds: 10),
  });

  int get port => _server!.port;

  File get _stateFile => File('${directory.path}/state.json');

  /// Throws a [SocketException] when [port] is taken.
  Future<void> start(int port) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.autoCompress = false;
    server.idleTimeout = const Duration(minutes: 2);
    await directory.create(recursive: true);
    await _load();
    await library.load();
    _server = server;
    library.changed = _tellChange;
    server.listen((request) => unawaited(_serve(request)));
  }

  Future<void> stop() async {
    _telling?.cancel();
    for (final socket in _sockets.toList()) {
      await socket.close();
    }
    await _server?.close(force: true);
    await library.close();
    api.close();
  }

  Future<void> _load() async {
    try {
      final json = jsonDecode(await _stateFile.readAsString()) as Map<String, dynamic>;
      _synced = (json['synced'] as Map?)?.cast<String, String>();
      _viewOnly = json['viewOnly'] == true;
      if (json['account'] case final Map account) {
        _account = (id: account['id'] as int, email: account['email'] as String, name: account['name'] as String);
      }
    } catch (_) {
      _synced = null;
    }
  }

  Future<void> _save() async {
    final account = _account;
    final partial = File('${_stateFile.path}.new');
    await partial.writeAsString(
      jsonEncode({
        'synced': _synced,
        'viewOnly': _viewOnly,
        'account': account == null ? null : {'id': account.id, 'email': account.email, 'name': account.name},
      }),
      flush: true,
    );
    await partial.rename(_stateFile.path);
  }

  // Requests

  Future<void> _serve(HttpRequest request) async {
    try {
      await _answer(request);
    } on DrimeException catch (error) {
      await _fail(request, error.status >= 400 ? error.status : HttpStatus.badGateway, error.message);
    } on DrimeSignInException catch (error) {
      await _fail(request, HttpStatus.badGateway, _explain(error));
    } on HttpException {
      await _fail(request, HttpStatus.badGateway, 'The connection to Drime was lost.');
    } on SocketException {
      await _fail(request, HttpStatus.badGateway, 'The connection to Drime was lost.');
    } on TimeoutException {
      await _fail(request, HttpStatus.gatewayTimeout, 'Drime did not answer in time.');
    } catch (error) {
      await _fail(request, HttpStatus.internalServerError, '${error.runtimeType}');
    }
  }

  static Future<void> _fail(HttpRequest request, int status, String message) async {
    try {
      final response = request.response;
      try {
        response
          ..statusCode = status
          ..headers.set(HttpHeaders.contentTypeHeader, _json)
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      } on StateError {
        // part of the answer is already on its way: breaks it off, so that nobody takes it for whole
        await response.addStream(Stream.error(HttpException(message)));
        return;
      }
      response.write(jsonEncode({'message': message, 'error': message, 'statusCode': status}));
      await response.close();
    } catch (_) {
      return;
    }
  }

  static Future<void> _reply(HttpRequest request, Object? body, {int status = HttpStatus.ok}) async {
    request.response
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, _json)
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(jsonEncode(body));
    await request.response.close();
  }

  /// Shows that this server knows the [secret], without telling it
  static String prove(String secret, String nonce) =>
      Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(nonce)).toString();

  bool _isAllowed(HttpRequest request) {
    final bearer = request.headers.value(HttpHeaders.authorizationHeader);
    if (bearer != null && bearer.startsWith('Bearer ') && DrimeOAuth.same(bearer.substring(7), secret)) {
      return true;
    }
    return request.cookies.any((c) => c.name == 'immich_access_token' && DrimeOAuth.same(c.value, secret));
  }

  static Future<Map<String, dynamic>> _body(HttpRequest request) async {
    final text = await utf8.decodeStream(request);
    final json = text.isEmpty ? null : jsonDecode(text);
    return json is Map<String, dynamic> ? json : const {};
  }

  Future<void> _answer(HttpRequest request) async {
    if (request.headers.host != '127.0.0.1') {
      return _fail(request, HttpStatus.forbidden, 'Not for this address.');
    }
    final path = request.uri.path;
    final call = '${request.method} $path';
    switch (call) {
      case 'GET /oauth/callback':
        return _callback(request);
      case 'GET /.well-known/immich':
        return _reply(request, {
          'api': {'endpoint': '/api'},
        });
      case 'GET /api/server/ping':
        return _reply(request, {'res': 'pong'});
      case 'GET /api/drime/hello':
        return _reply(request, {'proof': prove(secret, request.uri.queryParameters['nonce'] ?? '')});
      case 'GET /api/server/version':
        // the Immich whose calls are answered here
        return _reply(request, {'major': 4, 'minor': 0, 'patch': 0, 'prerelease': null, 'featureLevel': 0});
    }
    if (!_isAllowed(request)) {
      return _fail(request, HttpStatus.unauthorized, 'Not signed in.');
    }
    if (request.method == 'DELETE' && path != '/api/sync/ack' || path.startsWith('/api/trash')) {
      return _fail(request, HttpStatus.methodNotAllowed, 'This version of the app deletes nothing.');
    }
    switch (call) {
      case 'GET /api/socket.io/':
        return _listen(request);
      case 'POST /api/drime/sign-in':
        return _startSignIn(request);
      case 'POST /api/drime/sign-in/finish':
        return _finishSignIn(request);
      case 'POST /api/drime/token':
        return _signInWithToken(request);
      case 'POST /api/drime/devices':
        return _reply(request, {'others': await library.otherDevices(), 'canDisconnect': await _canDisconnect()});
      case 'POST /api/drime/disconnect':
        await _disconnectAll();
        return _reply(request, const <String, Object?>{});
      case 'POST /api/drime/mode':
        _viewOnly = (await _body(request))['viewOnly'] == true;
        await _save();
        return _reply(request, {'viewOnly': _viewOnly});
      case 'POST /api/drime/state':
        return _reply(request, {'viewOnly': _viewOnly});
      case 'POST /api/drime/backup' when _viewOnly:
        return _fail(request, HttpStatus.forbidden, 'This phone only shows your Drime photos. It backs nothing up.');
      case 'POST /api/drime/backup':
        return _backup(request);
      case 'POST /api/drime/backup/cancel':
        _cancelled.add('${(await _body(request))['job']}');
        return _reply(request, const <String, Object?>{});
      case 'GET /api/server/features':
        return _reply(request, {for (final feature in _features) feature: false});
      case 'GET /api/server/config':
        return _reply(request, _config);
      case 'GET /api/server/storage':
        return _storage(request);
      case 'POST /api/auth/validateToken':
        final tokens = await api.tokens.current();
        return _reply(request, {'authStatus': tokens != null && !tokens.ended});
      case 'POST /api/auth/logout':
        await _forget();
        return _reply(request, {'successful': true, 'redirectUri': ''});
      case 'GET /api/users/me':
        return _reply(request, _userJson(await _me()));
      case 'GET /api/users':
      case 'GET /api/partners':
      case 'GET /api/albums':
      case 'GET /api/memories':
        return _reply(request, const <Object>[]);
      case 'POST /api/sync/stream':
        return _sync(request);
      case 'POST /api/sync/ack':
        return _acknowledge(request);
      case 'DELETE /api/sync/ack':
        _synced = null;
        await _save();
        return _noContent(request);
    }
    final parts = path.split('/').skip(1).toList();
    if (request.method == 'GET' && parts.length >= 4 && parts[1] == 'assets') {
      final id = _entryId(parts[2]);
      switch (parts.skip(3).join('/')) {
        case 'thumbnail' when id != null:
          return _thumbnail(request, id);
        case 'original' || 'video/playback' when id != null:
          return _original(request, id);
      }
    }
    return _fail(request, HttpStatus.notImplemented, 'This is not part of the first version yet.');
  }

  static Future<void> _noContent(HttpRequest request) {
    request.response.statusCode = HttpStatus.noContent;
    return request.response.close();
  }

  // News

  /// How long changes are collected before the app hears of them
  static const _collect = Duration(seconds: 3);

  /// The app listens to Immich through Socket.IO (its version 4, on Engine.IO 4). Of that only this much is needed.
  Future<void> _listen(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      return _fail(request, HttpStatus.badRequest, 'Only for web sockets.');
    }
    final socket = await WebSocketTransformer.upgrade(request);
    final id = DrimeOAuth.random(15);
    socket.add(
      '0${jsonEncode({'sid': id, 'upgrades': const <String>[], 'pingInterval': 25000, 'pingTimeout': 20000, 'maxPayload': 1000000})}',
    );
    final ping = Timer.periodic(const Duration(seconds: 25), (_) => socket.add('2'));
    try {
      await for (final message in socket) {
        if (message == '40') {
          socket.add('40${jsonEncode({'sid': id})}');
          _sockets.add(socket);
        } else if (message == '1' || message == '41') {
          break;
        }
      }
    } finally {
      ping.cancel();
      _sockets.remove(socket);
      await socket.close();
    }
  }

  void _tellChange() => _telling ??= Timer(_collect, () {
    _telling = null;
    for (final socket in _sockets) {
      socket.add('42${jsonEncode(const ['on_asset_update', <String, Object?>{}])}');
    }
  });

  // Sign-in

  Future<void> _startSignIn(HttpRequest request) async {
    final body = await _body(request);
    final signIn = _signIn = _SignIn(DrimeOAuth.redirect(port));
    final scopes = [...DrimeOAuth.needed, if (body['withoutStorage'] != true) DrimeOAuth.storage];
    final url = DrimeOAuth.authorize(
      site: api.site,
      redirect: signIn.redirect,
      state: signIn.state,
      challenge: DrimeOAuth.challenge(signIn.verifier),
      scopes: scopes,
    );
    return _reply(request, {'url': url.toString()});
  }

  /// What Drime sends back through the browser: right state, once.
  Future<void> _callback(HttpRequest request) async {
    final signIn = _signIn;
    final query = request.uri.queryParametersAll;
    final state = query['state'];
    if (signIn == null || state == null || state.length != 1 || !DrimeOAuth.same(state.single, signIn.state)) {
      return _page(
        request,
        HttpStatus.badRequest,
        'This answer does not belong to this sign-in. Start again in the app.',
      );
    }
    if (!signIn.answer.isCompleted) {
      final error = query['error']?.firstOrNull;
      final code = query['code']?.firstOrNull;
      if (error == null && (code == null || code.isEmpty)) {
        return _page(request, HttpStatus.badRequest, 'This is not a valid answer.');
      }
      signIn.answer.complete((code: code, error: error));
    }
    request.response.headers.set(HttpHeaders.locationHeader, DrimeOAuth.doneUrl);
    return _page(request, HttpStatus.found, 'Done. You can close this page and return to the app.');
  }

  static Future<void> _page(HttpRequest request, int status, String text) {
    request.response
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, 'text/html; charset=utf-8')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('Referrer-Policy', 'no-referrer')
      ..write(
        '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
        '<title>Fotos</title><body style="font:17px sans-serif;margin:3em 1.5em;text-align:center"><p>$text</p>'
        '<p><a href="${DrimeOAuth.doneUrl}">Return to the app</a></p></body></html>',
      );
    return request.response.close();
  }

  Future<void> _finishSignIn(HttpRequest request) async {
    final signIn = _signIn;
    if (signIn == null) {
      return _fail(request, HttpStatus.conflict, 'The sign-in was interrupted. Please try again.');
    }
    final answer = await signIn.answer.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => (code: null, error: 'interrupted'),
    );
    _signIn = null;
    final code = answer.code;
    if (code == null || answer.error != null) {
      return _fail(request, HttpStatus.badRequest, switch (answer.error) {
        'invalid_scope' => 'invalid_scope',
        'access_denied' =>
          'Drime did not connect this app. If you did not decline it yourself, the app has probably reached the number '
              'of people Drime allows before it has reviewed the app. Connect with an access token instead.',
        'interrupted' => 'The sign-in was interrupted. Please try again.',
        _ => 'Drime could not complete the sign-in. Try again later or connect with an access token.',
      });
    }
    final (status, body) = await api.form('/oauth/token', {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': signIn.redirect,
      'client_id': DrimeOAuth.clientId,
      'code_verifier': signIn.verifier,
    });
    final tokens = DrimeTokens.fromReply(status, body, now: DateTime.now());
    if (DrimeOAuth.missing(DrimeOAuth.needed, tokens.scope).isNotEmpty && tokens.scope.isNotEmpty) {
      return _fail(
        request,
        HttpStatus.forbidden,
        'The app may not save photos in your Drime. Sign in again and allow files and folders on the page.',
      );
    }
    return _connect(request, tokens);
  }

  static String _explain(DrimeSignInException error) => switch (error.failure) {
    DrimeSignInFailure.client =>
      'Drime could not complete the sign-in (${error.reason}). Connect with an access token.',
    DrimeSignInFailure.temporary => 'Drime did not answer the sign-in. Please try again.',
    _ => 'The sign-in was interrupted. Please try again.',
  };

  Future<void> _signInWithToken(HttpRequest request) async {
    final token = '${(await _body(request))['token'] ?? ''}'.trim();
    if (token.isEmpty) {
      return _fail(request, HttpStatus.badRequest, 'Enter an access token.');
    }
    return _connect(request, DrimeTokens.personal(token));
  }

  Future<void> _connect(HttpRequest request, DrimeTokens tokens) async {
    final DrimeAccount account;
    try {
      account = await api.me(token: tokens.access);
    } on DrimeException catch (error) {
      if (error.status == 401) {
        return _fail(request, HttpStatus.forbidden, 'Drime rejected the access token.');
      }
      rethrow;
    }
    await api.tokens.replace(tokens);
    _synced = null;
    _offered.clear();
    await library.clear();
    _account = account;
    await _save();
    return _reply(request, {'accessToken': secret});
  }

  /// Signs this phone out. The authorization stays at Drime: ending it there would end it on every device of the account.
  Future<void> _forget() async {
    await api.tokens.replace(null);
    _synced = null;
    _offered.clear();
    _account = null;
    _viewOnly = false;
    await library.clear();
    await _save();
  }

  Future<bool> _canDisconnect() async => (await api.tokens.current())?.refresh.isNotEmpty ?? false;

  /// Ends the sign-in on every device of the account that uses it, this one included. Drime knows no way to end that of
  /// another device alone. Nothing in Drime is touched.
  Future<void> _disconnectAll() async {
    final tokens = await api.tokens.current();
    if (tokens == null || tokens.refresh.isEmpty) {
      throw const DrimeException(409, 'An access token can only be ended on Drime’s website.');
    }
    final (status, _) = await api.form('/oauth/revoke', {'token': tokens.refresh, 'client_id': DrimeOAuth.clientId});
    if (status != HttpStatus.ok) {
      throw DrimeException(status, 'Drime could not disconnect the other devices. Please try again.');
    }
    await _forget();
  }

  Future<DrimeAccount> _me() async {
    final known = _account;
    if (known != null) {
      return known;
    }
    final account = _account = await api.me();
    await _save();
    return account;
  }

  // The account as the app wants it

  static String _id(int kind, int id) => '00000000-0000-4000-800$kind-${id.toRadixString(16).padLeft(12, '0')}';
  static String assetId(int entry) => _id(0, entry);
  static String userId(int account) => _id(1, account);

  static int? _entryId(String id) =>
      RegExp(r'^00000000-0000-4000-8000-[0-9a-f]{12}$').hasMatch(id) ? int.parse(id.substring(24), radix: 16) : null;

  static const _epoch = '2020-01-01T00:00:00.000Z';

  static Map<String, Object?> _userJson(DrimeAccount account) => {
    'id': userId(account.id),
    'email': account.email,
    'name': account.name,
    'avatarColor': 'primary',
    'clusterGroupId': userId(account.id),
    'createdAt': _epoch,
    'updatedAt': _epoch,
    'deletedAt': null,
    'isAdmin': false,
    'license': null,
    'oauthId': '',
    'profileChangedAt': _epoch,
    'profileImagePath': '',
    'quotaSizeInBytes': null,
    'quotaUsageInBytes': 0,
    'shouldChangePassword': false,
    'status': 'active',
    'storageLabel': null,
  };

  static const _features = [
    'configFile',
    'duplicateDetection',
    'email',
    'facialRecognition',
    'importFaces',
    'map',
    'oauth',
    'oauthAutoLaunch',
    'ocr',
    'passwordLogin',
    'realtimeTranscoding',
    'reverseGeocoding',
    'search',
    'sidecar',
    'smartSearch',
    'trash',
  ];

  static const _config = {
    'externalDomain': '',
    'isInitialized': true,
    'isOnboarded': true,
    'loginPageMessage': '',
    'maintenanceMode': false,
    'mapDarkStyleUrl': 'https://tiles.openfreemap.org/styles/dark',
    'mapLightStyleUrl': 'https://tiles.openfreemap.org/styles/liberty',
    'minFaces': 3,
    'oauthAccountManagementUrl': '',
    'oauthButtonText': 'Drime',
    'publicUsers': false,
    'trashDays': 30,
    'userDeleteDelay': 7,
  };

  Future<void> _storage(HttpRequest request) async {
    final usage = await api.usage() ?? (used: 0, total: 0);
    final free = usage.total > usage.used ? usage.total - usage.used : 0;
    return _reply(request, {
      'diskSize': _size(usage.total),
      'diskUse': _size(usage.used),
      'diskAvailable': _size(free),
      'diskSizeRaw': usage.total,
      'diskUseRaw': usage.used,
      'diskAvailableRaw': free,
      'diskUsagePercentage': usage.total == 0 ? 0.0 : usage.used * 100 / usage.total,
    });
  }

  static String _size(int bytes) {
    var value = bytes.toDouble();
    var unit = 0;
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'];
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(1)} ${units[unit]}';
  }

  // Library

  /// Only what changed since the last sync the app completed.
  Future<void> _sync(HttpRequest request) async {
    final types = ((await _body(request))['types'] as List? ?? const []).toSet();
    final account = await _me();
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..bufferOutput = false
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/jsonlines+json')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    void line(String type, Map<String, Object?> data, String ack) =>
        response.write('${jsonEncode({'type': type, 'data': data, 'ack': ack})}\n');

    final synced = _synced;
    if (synced == null) {
      line('SyncResetV1', const {}, 'SyncResetV1|');
      return response.close();
    }
    line('SyncAckV1', const {}, 'SyncAckV1|');
    final waiting = Timer.periodic(heartbeat, (_) => line('SyncAckV1', const {}, 'SyncAckV1|'));
    try {
      await library.refresh();
    } finally {
      waiting.cancel();
    }

    final user = _userJson(account);
    final owner = userId(account.id);
    final person = {
      for (final key in ['id', 'email', 'name', 'avatarColor', 'deletedAt', 'profileChangedAt']) key: user[key],
      'hasProfileImage': false,
    };
    final auth = types.contains('AuthUsersV2') ? 'AuthUserV2' : 'AuthUserV1';
    line(auth, {
      ...person,
      for (final key in ['isAdmin', 'oauthId', 'quotaSizeInBytes', 'quotaUsageInBytes', 'storageLabel']) key: user[key],
      'pinCode': null,
    }, '$auth|');
    line('UserV1', person, 'UserV1|');

    final now = <String, String>{};
    final changed = <DrimeItem>[];
    for (final item in library.items) {
      final id = assetId(item.entry.id);
      now[id] = _fingerprint(item);
      if (synced[id] != now[id]) {
        changed.add(item);
      }
    }
    // first what is gone: a new file may have the content, and so the checksum, of one that went
    for (final id in synced.keys) {
      if (!now.containsKey(id)) {
        line('AssetDeleteV1', {'assetId': id}, 'AssetDeleteV1|');
      }
    }
    await _inPortions(response, changed, (item) => line('AssetV2', _asset(item, owner), 'AssetV2|'));
    await _inPortions(response, changed, (item) => line('AssetExifV1', _exif(item), 'AssetExifV1|'));

    final stream = '${DateTime.now().microsecondsSinceEpoch}-${_streams++}';
    _offered[stream] = now;
    line('SyncCompleteV1', const {}, 'SyncCompleteV1|$stream');
    await response.close();
  }

  static Future<void> _inPortions(HttpResponse response, List<DrimeItem> items, void Function(DrimeItem) write) async {
    for (final (index, item) in items.indexed) {
      write(item);
      if (index % 500 == 499) {
        await response.flush();
      }
    }
  }

  Future<void> _acknowledge(HttpRequest request) async {
    for (final ack in ((await _body(request))['acks'] as List? ?? const []).whereType<String>()) {
      if (ack == 'SyncResetV1|') {
        _synced = {};
        await _save();
      } else if (ack.startsWith('SyncCompleteV1|')) {
        final offered = _offered.remove(ack.substring('SyncCompleteV1|'.length));
        if (offered != null) {
          _offered.clear();
          _synced = offered;
          await _save();
        }
      }
    }
    return _noContent(request);
  }

  static String _fingerprint(DrimeItem item) => [
    item.checksum,
    item.taken.millisecondsSinceEpoch,
    item.entry.size,
    item.motionId,
    item.isMotion,
    item.entry.name,
  ].join('|');

  static Map<String, Object?> _asset(DrimeItem item, String owner) {
    final taken = item.taken.toUtc();
    final local = taken.toLocal();
    return {
      'id': assetId(item.entry.id),
      'ownerId': owner,
      'checksum': item.checksum,
      'originalFileName': item.entry.name,
      'type': item.isVideo ? 'VIDEO' : 'IMAGE',
      'createdAt': (item.entry.createdAt ?? taken).toIso8601String(),
      'fileCreatedAt': taken.toIso8601String(),
      'fileModifiedAt': (item.entry.lastModified ?? taken).toIso8601String(),
      // the time on the clock where the phone is, written as if it were UTC
      'localDateTime': DateTime.utc(
        local.year,
        local.month,
        local.day,
        local.hour,
        local.minute,
        local.second,
        local.millisecond,
      ).toIso8601String(),
      'deletedAt': null,
      'duration': null,
      'height': null,
      'width': null,
      'isEdited': false,
      'isFavorite': false,
      'libraryId': null,
      'livePhotoVideoId': item.motionId == null ? null : assetId(item.motionId!),
      'stackId': null,
      'thumbhash': null,
      'visibility': item.isMotion ? 'hidden' : 'timeline',
    };
  }

  static Map<String, Object?> _exif(DrimeItem item) => {
    for (final key in _exifFields) key: null,
    'assetId': assetId(item.entry.id),
    'dateTimeOriginal': item.taken.toUtc().toIso8601String(),
    'modifyDate': item.entry.lastModified?.toIso8601String(),
    'fileSizeInByte': item.entry.size,
  };

  static const _exifFields = [
    'city',
    'country',
    'description',
    'exifImageHeight',
    'exifImageWidth',
    'exposureTime',
    'fNumber',
    'focalLength',
    'fps',
    'iso',
    'latitude',
    'lensModel',
    'longitude',
    'make',
    'model',
    'orientation',
    'profileDescription',
    'projectionType',
    'rating',
    'state',
    'timeZone',
  ];

  // Pictures

  /// Drime's own small picture; for a large view, or where Drime made none, the original (pictures only).
  Future<void> _thumbnail(HttpRequest request, int id) async {
    final entry = library.entry(id);
    if (entry == null) {
      return _fail(request, HttpStatus.notFound, 'Not in the library.');
    }
    final large = request.uri.queryParameters['size'] != 'thumbnail';
    if (large && !DrimeMedia.isVideo(entry)) {
      return _original(request, id);
    }
    final path = entry.thumbnail;
    if (path != null) {
      try {
        return await _pass(request, await api.thumbnail(path), cache: true);
      } on DrimeException catch (error) {
        if (error.status == 0 || error.status == 401 || error.status >= 429) {
          rethrow;
        }
      }
      final fresh = (await library.renewed(id)).thumbnail;
      if (fresh != null && fresh != path) {
        return _pass(request, await api.thumbnail(fresh), cache: true);
      }
    }
    if (DrimeMedia.isVideo(entry)) {
      return _fail(request, HttpStatus.notFound, 'Drime has no picture of this video.');
    }
    return _original(request, id);
  }

  Future<void> _original(HttpRequest request, int id) async {
    final entry = library.entry(id);
    if (entry == null) {
      return _fail(request, HttpStatus.notFound, 'Not in the library.');
    }
    final reply = await api.download(entry.hash, range: request.headers.value(HttpHeaders.rangeHeader));
    // Drime calls everything application/octet-stream
    return _pass(request, reply, cache: true, type: entry.mime ?? DrimeMedia.mime(entry.name));
  }

  static Future<void> _pass(HttpRequest request, HttpClientResponse from, {required bool cache, String? type}) async {
    final response = request.response..statusCode = from.statusCode;
    if (from.contentLength >= 0) {
      response.contentLength = from.contentLength;
    }
    for (final name in [HttpHeaders.contentRangeHeader, HttpHeaders.acceptRangesHeader]) {
      if (from.headers.value(name) case final value?) {
        response.headers.set(name, value);
      }
    }
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      type ?? from.headers.value(HttpHeaders.contentTypeHeader) ?? 'application/octet-stream',
    );
    if (cache) {
      response.headers.set(HttpHeaders.cacheControlHeader, 'private, max-age=31536000, immutable');
    }
    await response.addStream(from);
    await response.close();
  }

  // Backup

  /// One file of this phone, by its path. The answer is a line per step: `sent` and `total`, at the end `id` or `error`.
  Future<void> _backup(HttpRequest request) async {
    final body = await _body(request);
    final file = File('${body['path']}');
    if (!file.existsSync()) {
      return _fail(request, HttpStatus.notFound, 'The file is no longer on this phone.');
    }
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..bufferOutput = false
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/jsonlines+json');
    void line(Map<String, Object?> data) => response.write('${jsonEncode(data)}\n');
    final job = '${body['job']}';
    line(const {});
    final waiting = Timer.periodic(heartbeat, (_) => line(const {}));
    try {
      final entry = await library.backUp(
        (
          file: file,
          name: body['name'] as String,
          album: body['album'] as String?,
          taken: DateTime.fromMillisecondsSinceEpoch(body['taken'] as int, isUtc: true),
          latitude: (body['latitude'] as num?)?.toDouble(),
          longitude: (body['longitude'] as num?)?.toDouble(),
          width: body['width'] as int?,
          height: body['height'] as int?,
          checksum: body['checksum'] as String?,
        ),
        progress: (sent, total) {
          if (_cancelled.contains(job)) {
            throw const DrimeException(499, 'Cancelled.');
          }
          line({'sent': sent, 'total': total});
        },
      );
      line({'id': assetId(entry.id)});
    } on DrimeException catch (error) {
      line({'error': error.message, 'status': error.status});
    } on IOException {
      line(const {'error': 'The file could not be read.', 'status': 0});
    } finally {
      waiting.cancel();
      _cancelled.remove(job);
    }
    await response.close();
  }
}

class _SignIn {
  final String redirect;
  final state = DrimeOAuth.random();
  final verifier = DrimeOAuth.random(48);
  final answer = Completer<({String? code, String? error})>();

  _SignIn(this.redirect);
}
