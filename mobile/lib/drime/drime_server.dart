import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_library.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';
import 'package:immich_mobile/drime/drime_records.dart';

part 'drime_server_library.dart';

/// Answers the calls the app makes to an Immich server from Drime, on 127.0.0.1 inside the app. The iPhone app does the
/// same in `LocalServer.swift`.
///
/// Every app on the phone can reach 127.0.0.1, so all calls but the first few in `_answer` need the [secret] that only
/// this app knows. Photos leave Drime only through its trash.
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

  /// Memories the person has looked at
  final Map<String, String> _seen = {};

  /// The PIN of the locked folder, salted and hashed, on this phone only
  String? _pin;
  bool _isUnlocked = false;
  int _wrongPins = 0;
  DateTime? _pinAgain;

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
    library
      ..changed = _tellChange
      ..isReadOnly = _viewOnly;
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
      _pin = json['pin'] as String?;
      _seen.addAll((json['seen'] as Map? ?? const {}).cast<String, String>());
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
        'pin': _pin,
        'seen': _seen,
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
    final parts = path.split('/').skip(2).toList();
    final isPhotoCall = const {
      'assets',
      'albums',
      'stacks',
      'trash',
      'memories',
      'view',
      'search',
    }.contains(parts.first);
    final isReading = request.method == 'GET' || const {'memories', 'search'}.contains(parts.first);
    if (_viewOnly && isPhotoCall && !isReading) {
      return _fail(request, HttpStatus.forbidden, 'This phone only shows your Drime photos. It changes nothing.');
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
        library.isReadOnly = _viewOnly;
        await _save();
        return _reply(request, {'viewOnly': _viewOnly});
      case 'POST /api/drime/state':
        return _reply(request, {'viewOnly': _viewOnly});
      case 'POST /api/drime/backup' when _viewOnly:
        return _fail(request, HttpStatus.forbidden, 'This phone only shows your Drime photos. It backs nothing up.');
      case 'POST /api/drime/backup':
        return _backup(request);
      case 'POST /api/drime/prove':
        return _prove(request);
      case 'POST /api/drime/backup/cancel':
        _cancelled.add('${(await _body(request))['job']}');
        return _reply(request, const <String, Object?>{});
      case 'GET /api/server/features':
        return _reply(request, {
          for (final feature in _features) feature: false,
          'trash': true,
          'search': true,
          'map': true,
        });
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
      case 'GET /api/memories':
        return _reply(request, const <Object>[]);
      case 'GET /api/auth/status':
        return _reply(request, {'isElevated': _isUnlocked, 'password': false, 'pinCode': _pin != null});
      case 'POST /api/auth/pin-code':
      case 'PUT /api/auth/pin-code':
        return _setPin(request);
      case 'POST /api/auth/session/unlock':
        await _checkPin('${(await _body(request))['pinCode'] ?? ''}');
        return _noContent(request);
      case 'POST /api/auth/session/lock':
        _isUnlocked = false;
        return _noContent(request);
      case 'POST /api/sync/stream':
        return _sync(request);
      case 'POST /api/sync/ack':
        return _acknowledge(request);
      case 'DELETE /api/sync/ack':
        _synced = null;
        await _save();
        return _noContent(request);
    }
    if (request.method == 'GET' && parts.length >= 3 && parts.first == 'assets') {
      final id = _entryId(parts[1]);
      switch (parts.skip(2).join('/')) {
        case 'thumbnail' when id != null:
          return _thumbnail(request, id);
        case 'original' || 'video/playback' when id != null:
          return _original(request, id);
      }
    }
    if (isPhotoCall && await _photoCall(request, request.method, parts)) {
      return;
    }
    return _fail(request, HttpStatus.notImplemented, 'This is not part of the first version yet.');
  }

  static Future<void> _noContent(HttpRequest request) {
    request.response.statusCode = HttpStatus.noContent;
    return request.response.close();
  }

  // The locked folder

  static String _hashPin(String pin, String salt) {
    var hash = utf8.encode('$salt$pin');
    for (var i = 0; i < 20000; i++) {
      hash = Uint8List.fromList(sha256.convert(hash).bytes);
    }
    return '$salt:${base64Encode(hash)}';
  }

  Future<void> _setPin(HttpRequest request) async {
    final body = await _body(request);
    if (_pin != null) {
      await _checkPin('${body['pinCode'] ?? ''}');
    }
    final pin = '${body[_pin == null ? 'pinCode' : 'newPinCode'] ?? ''}';
    if (!RegExp(r'^\d{6}$').hasMatch(pin)) {
      return _fail(request, HttpStatus.badRequest, 'The PIN has six digits.');
    }
    _pin = _hashPin(pin, DrimeOAuth.random(12));
    await _save();
    return _noContent(request);
  }

  /// Opens the locked folder. After five wrong PINs each further try has to wait.
  Future<void> _checkPin(String pin) async {
    final again = _pinAgain;
    if (again != null && DateTime.now().isBefore(again)) {
      throw const DrimeException(429, 'Too many wrong PINs. Please wait a moment.');
    }
    final right = _pin;
    if (right == null || !DrimeOAuth.same(_hashPin(pin, right.split(':').first), right)) {
      _wrongPins++;
      _pinAgain = _wrongPins < 5 ? null : DateTime.now().add(const Duration(seconds: 30));
      throw const DrimeException(400, 'Wrong PIN.');
    }
    _wrongPins = 0;
    _pinAgain = null;
    _isUnlocked = true;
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
    // what was changed here a moment ago
    await library.share().timeout(const Duration(seconds: 5), onTimeout: () {}).catchError((_) {});
    await api.tokens.replace(null);
    _synced = null;
    _offered.clear();
    _account = null;
    _viewOnly = false;
    library.isReadOnly = false;
    _pin = null;
    _isUnlocked = false;
    _seen.clear();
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
    'oauth',
    'oauthAutoLaunch',
    'ocr',
    'passwordLogin',
    'realtimeTranscoding',
    'reverseGeocoding',
    'sidecar',
    'smartSearch',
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
      await library.ready();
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
    final changed = <(DrimeItem, Map<String, Object?>, Map<String, Object?>)>[];
    final stackOf = _stackOf();
    final present = <String>{};
    for (final item in library.items) {
      // a hidden photo in the trash is not shown anywhere: the trash is open to everybody who holds the phone
      if (item.isTrashed && item.isHidden) {
        continue;
      }
      final asset = _asset(item, owner, stackOf);
      final exif = _exif(item);
      final id = asset['id']! as String;
      present.add(id);
      now[id] = _fingerprint([asset, exif]);
      if (synced[id] != now[id]) {
        changed.add((item, asset, exif));
      }
    }

    // everything else hangs on the photos: sent after them, and taken away before them
    final rest = <(String, Map<String, Object?>)>[];
    void add(String key, String type, Map<String, Object?> data) {
      now[key] = _fingerprint(data);
      if (synced[key] != now[key]) {
        rest.add((type, data));
      }
    }

    for (final stack in _notes.sets(DrimeNotes.stacks)) {
      final photos = _in(stack);
      if (photos.isNotEmpty) {
        add('stack ${stack.id}', 'StackV1', {
          'id': stack.id,
          'ownerId': owner,
          'createdAt': stack.created.toIso8601String(),
          'updatedAt': stack.changed.toIso8601String(),
          'primaryAssetId': assetId(_cover(stack, photos)!.entry.id),
        });
      }
    }
    for (final album in _notes.sets(DrimeNotes.albums)) {
      final photos = _in(album);
      final id = album.id;
      add('album $id', 'AlbumV3', _album(album, photos));
      add('owner $id', 'AlbumUserV1', {'albumId': id, 'userId': owner, 'role': 'owner'});
      for (final item in photos) {
        final asset = assetId(item.entry.id);
        add('in $id $asset', 'AlbumToAssetV1', {'albumId': id, 'assetId': asset});
      }
    }
    for (final MapEntry(key: id, value: memory) in _memories(owner).entries) {
      add('memory $id', 'MemoryV2', memory.json);
      for (final asset in memory.photos) {
        add('of $id $asset', 'MemoryToAssetV2', {'memoryId': id, 'assetId': asset});
      }
    }

    final gone = synced.keys.where((key) => !now.containsKey(key)).map((key) => key.split(' ')).toList();
    for (final parts in gone.where((parts) => parts.length > 1)) {
      switch (parts) {
        case ['in', final album, final asset] when now.containsKey('album $album'):
          line('AlbumToAssetDeleteV1', {'albumId': album, 'assetId': asset}, 'AlbumToAssetDeleteV1|');
        case ['of', final memory, final asset] when now.containsKey('memory $memory'):
          line('MemoryToAssetDeleteV1', {'memoryId': memory, 'assetId': asset}, 'MemoryToAssetDeleteV1|');
        case ['album', final album]:
          line('AlbumDeleteV1', {'albumId': album}, 'AlbumDeleteV1|');
        case ['memory', final memory]:
          line('MemoryDeleteV1', {'memoryId': memory}, 'MemoryDeleteV1|');
        case ['stack', final stack]:
          line('StackDeleteV1', {'stackId': stack}, 'StackDeleteV1|');
      }
    }
    // first what is gone: a new file may have the content, and so the checksum, of one that went
    for (final [id] in gone.where((parts) => parts.length == 1)) {
      line('AssetDeleteV1', {'assetId': id}, 'AssetDeleteV1|');
    }
    // in the same way one that went to the trash gives its checksum back before another file takes it
    changed.sort((a, b) => (a.$1.isTrashed ? 0 : 1).compareTo(b.$1.isTrashed ? 0 : 1));
    await _inPortions(response, changed, (item) => line('AssetV2', item.$2, 'AssetV2|'));
    await _inPortions(response, changed, (item) => line('AssetExifV1', item.$3, 'AssetExifV1|'));
    await _inPortions(response, rest, (item) => line(item.$1, item.$2, '${item.$1}|'));

    final stream = '${DateTime.now().microsecondsSinceEpoch}-${_streams++}';
    _offered[stream] = now;
    line('SyncCompleteV1', const {}, 'SyncCompleteV1|$stream');
    await response.close();
  }

  static Future<void> _inPortions<T>(HttpResponse response, List<T> items, void Function(T) write) async {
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

  static String _fingerprint(Object data) =>
      base64Encode(sha256.convert(utf8.encode(jsonEncode(data))).bytes.sublist(0, 12));

  // Pictures

  DrimeEntry _visible(int id) {
    final item = library.item(id);
    if (item == null) {
      throw const DrimeException(404, 'Not in the library.');
    }
    if (item.isHidden && !_isUnlocked) {
      throw const DrimeException(401, 'The locked folder is locked.');
    }
    return item.entry;
  }

  /// Drime's own small picture; for a large view, or where Drime made none, the original (pictures only).
  Future<void> _thumbnail(HttpRequest request, int id) async {
    final entry = _visible(id);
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
    final entry = _visible(id);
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

  /// Which files on this phone Drime holds byte for byte: `files` maps the app's photos to paths. The answer is a line per
  /// file, `id` and `proven`. Whatever fails counts as not proven.
  Future<void> _prove(HttpRequest request) async {
    final files = ((await _body(request))['files'] as Map? ?? const {}).cast<String, String>().entries.toList();
    final response = request.response
      ..statusCode = HttpStatus.ok
      ..bufferOutput = false
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/jsonlines+json');
    final waiting = Timer.periodic(heartbeat, (_) => response.write('{}\n'));
    var next = 0;
    Future<void> worker() async {
      while (next < files.length) {
        final MapEntry(key: id, value: path) = files[next++];
        var proven = false;
        try {
          final entry = _entryId(id);
          proven = entry != null && await library.proves(entry, File(path));
        } on Exception {
          proven = false;
        }
        response.write('${jsonEncode({'id': id, 'proven': proven})}\n');
      }
    }

    try {
      await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    } finally {
      waiting.cancel();
    }
    await response.close();
  }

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
