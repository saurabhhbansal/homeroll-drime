import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// "Sign in with Drime" (OAuth 2 with PKCE, https://docs.drime.cloud/oauth), the same rules as the iPhone app
/// (`App/Drime/OAuthCore.swift`).
abstract final class DrimeOAuth {
  static const clientId = 'phot_1dfbee010e640e3a';
  static final site = Uri.parse('https://app.drime.cloud');
  static const callbackPath = '/oauth/callback';
  static const doneScheme = 'fotos';
  static const doneUrl = 'fotos://drime-connected';

  /// Without these there is no backup.
  static const needed = ['files.write', 'folders.write'];

  /// Used space. The sign-in works without it.
  static const storage = 'analytics.read';

  static String redirect(int port) => 'http://127.0.0.1:$port$callbackPath';

  static Uri authorize({
    required Uri site,
    required String redirect,
    required String state,
    required String challenge,
    required List<String> scopes,
  }) => site.replace(
    path: '/oauth/authorize',
    queryParameters: {
      'client_id': clientId,
      'redirect_uri': redirect,
      'response_type': 'code',
      'scope': scopes.join(' '),
      'state': state,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
    },
  );

  static String random([int count = 32]) {
    final random = Random.secure();
    return _base64Url(List.generate(count, (_) => random.nextInt(256)));
  }

  static String challenge(String verifier) => _base64Url(sha256.convert(utf8.encode(verifier)).bytes);

  static String _base64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

  /// What is missing of [wanted]. A `.write` scope brings its `.read`.
  static List<String> missing(List<String> wanted, String granted) {
    final have = granted.split(RegExp('[ ,]')).toSet();
    return wanted
        .where(
          (scope) =>
              !have.contains(scope) &&
              !(scope.endsWith('.read') && have.contains('${scope.substring(0, scope.length - 5)}.write')),
        )
        .toList();
  }

  /// Compares without stopping at the first difference.
  static bool same(String a, String b) {
    final x = utf8.encode(a);
    final y = utf8.encode(b);
    if (x.length != y.length) {
      return false;
    }
    var difference = 0;
    for (var i = 0; i < x.length; i++) {
      difference |= x[i] ^ y[i];
    }
    return difference == 0;
  }
}

class DrimeTokens {
  final String access;

  /// Empty for a personal access token, which does not run out.
  final String refresh;
  final DateTime expires;
  final String scope;

  /// Drime ended the authorization: only signing in again helps.
  final bool ended;

  const DrimeTokens({
    required this.access,
    required this.refresh,
    required this.expires,
    required this.scope,
    this.ended = false,
  });

  factory DrimeTokens.personal(String token) =>
      DrimeTokens(access: token, refresh: '', expires: DateTime.utc(9999), scope: '');

  bool get isPersonal => refresh.isEmpty && !ended;

  bool get mayReadUsage => isPersonal || DrimeOAuth.missing(const [DrimeOAuth.storage], scope).isEmpty;

  DrimeTokens get asEnded =>
      DrimeTokens(access: '', refresh: '', expires: DateTime.utc(1970), scope: scope, ended: true);

  Map<String, Object?> toJson() => {
    'access': access,
    'refresh': refresh,
    'expires': expires.millisecondsSinceEpoch,
    'scope': scope,
    'ended': ended,
  };

  factory DrimeTokens.fromJson(Map<String, dynamic> json) => DrimeTokens(
    access: json['access'] as String,
    refresh: json['refresh'] as String,
    expires: DateTime.fromMillisecondsSinceEpoch(json['expires'] as int, isUtc: true),
    scope: json['scope'] as String? ?? '',
    ended: json['ended'] as bool? ?? false,
  );

  /// Drime's answer from the token endpoint. [old] is the pair it replaces (a refresh).
  factory DrimeTokens.fromReply(int status, String body, {required DateTime now, DrimeTokens? old}) {
    Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      json = null;
    }
    final reply = json is Map<String, dynamic> ? json : const <String, dynamic>{};
    if (status < 200 || status >= 300) {
      final error = reply['error'];
      // Only Drime's own words end a sign-in. A captive portal or proxy answers without them.
      if (status < 400 || status >= 500 || status == 429 || status == 408 || error is! String) {
        throw DrimeSignInException.temporary(status);
      }
      if (error == 'invalid_grant') {
        throw const DrimeSignInException.ended();
      }
      if (error == 'server_error' || error == 'temporarily_unavailable') {
        throw DrimeSignInException.temporary(status);
      }
      throw DrimeSignInException.client(error);
    }
    final access = reply['access_token'];
    final refresh = reply['refresh_token'] is String && (reply['refresh_token'] as String).isNotEmpty
        ? reply['refresh_token'] as String
        : old?.refresh;
    if (access is! String || access.isEmpty || refresh == null || refresh.isEmpty) {
      throw const DrimeSignInException.temporary(0);
    }
    final seconds = num.tryParse('${reply['expires_in']}') ?? 3600;
    return DrimeTokens(
      access: access,
      refresh: refresh,
      expires: now.add(Duration(seconds: max(0, seconds.toInt()))),
      scope: reply['scope'] as String? ?? old?.scope ?? '',
    );
  }
}

enum DrimeSignInFailure { none, ended, client, temporary }

class DrimeSignInException implements Exception {
  final DrimeSignInFailure failure;
  final String reason;
  final int status;

  /// No sign-in on this phone
  const DrimeSignInException.none() : this._(DrimeSignInFailure.none, '', 0);

  /// The code or refresh token is no good any more
  const DrimeSignInException.ended() : this._(DrimeSignInFailure.ended, 'invalid_grant', 0);

  /// Drime refuses the app itself
  const DrimeSignInException.client(String reason) : this._(DrimeSignInFailure.client, reason, 0);

  /// Try again later
  const DrimeSignInException.temporary(int status) : this._(DrimeSignInFailure.temporary, '', status);

  const DrimeSignInException._(this.failure, this.reason, this.status);

  @override
  String toString() => 'DrimeSignInException(${failure.name} $reason $status)';
}

abstract interface class DrimeTokenStore {
  Future<DrimeTokens?> read();
  Future<void> write(DrimeTokens? tokens);
}

typedef DrimeTokenPost = Future<(int, String)> Function(Map<String, String> fields);

/// The tokens of this phone and their renewal.
///
/// A refresh retires both old tokens at Drime at once, and a refresh token sent twice ends the whole authorization, on
/// every device of the account. So there is one renewal at a time, its answer is stored before anybody uses it, and only
/// one keeper may exist (`DrimeServer` runs once per process).
class DrimeTokenKeeper {
  static const margin = Duration(minutes: 5);

  final DrimeTokenStore _store;
  final DrimeTokenPost _post;
  final DateTime Function() _now;

  DrimeTokens? _tokens;
  bool _loaded = false;
  bool _unsaved = false;
  int _epoch = 0;
  Future<DrimeTokens>? _running;

  DrimeTokenKeeper(this._store, this._post, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  Future<DrimeTokens?> current() async {
    if (!_loaded) {
      final epoch = _epoch;
      final stored = await _store.read();
      if (!_loaded && epoch == _epoch) {
        _tokens = stored;
        _loaded = true;
      }
    }
    if (_unsaved) {
      await _save(_tokens);
    }
    return _tokens;
  }

  /// A token that lasts at least [life]. Without a connection the old one is still handed out while it is valid.
  Future<String> valid({Duration life = margin}) async {
    final tokens = await current();
    if (tokens == null) {
      throw const DrimeSignInException.none();
    }
    if (tokens.ended) {
      throw const DrimeSignInException.ended();
    }
    final left = tokens.expires.difference(_now());
    if (tokens.isPersonal || left > life) {
      return tokens.access;
    }
    try {
      return (await _renewed(tokens.access)).access;
    } catch (error) {
      final ended = error is DrimeSignInException && error.failure == DrimeSignInFailure.ended;
      if (!ended && left > const Duration(seconds: 10) && _tokens?.access == tokens.access) {
        return tokens.access;
      }
      rethrow;
    }
  }

  /// Drime answered 401 to [failed]: the token to try next, or null when there is no other.
  Future<String?> after(String failed) async {
    final tokens = await current();
    if (tokens == null || tokens.isPersonal) {
      return null;
    }
    return (await _renewed(failed)).access;
  }

  Future<DrimeTokens> _renewed(String old) {
    final tokens = _tokens;
    if (tokens == null) {
      throw const DrimeSignInException.none();
    }
    if (tokens.ended) {
      throw const DrimeSignInException.ended();
    }
    if (tokens.access != old) {
      return Future.value(tokens);
    }
    final running = _running;
    if (running != null) {
      return running;
    }
    late final Future<DrimeTokens> renewal;
    renewal = _renew(tokens, _epoch).whenComplete(() {
      if (identical(_running, renewal)) {
        _running = null;
      }
    });
    return _running = renewal;
  }

  Future<DrimeTokens> _renew(DrimeTokens old, int epoch) async {
    try {
      final (status, body) = await _post({
        'grant_type': 'refresh_token',
        'refresh_token': old.refresh,
        'client_id': DrimeOAuth.clientId,
      });
      final fresh = DrimeTokens.fromReply(status, body, now: _now(), old: old);
      if (epoch != _epoch) {
        throw const DrimeSignInException.none();
      }
      await _save(fresh);
      if (epoch != _epoch) {
        throw const DrimeSignInException.none();
      }
      return _tokens = fresh;
    } on DrimeSignInException catch (error) {
      if (error.failure == DrimeSignInFailure.ended && epoch == _epoch) {
        _tokens = old.asEnded;
        await _save(_tokens);
      }
      rethrow;
    }
  }

  Future<void> _save(DrimeTokens? tokens) async {
    try {
      await _store.write(tokens);
      _unsaved = false;
    } catch (_) {
      _unsaved = true;
    }
  }

  /// A new sign-in, or null to forget the tokens on this phone.
  Future<void> replace(DrimeTokens? tokens) async {
    _epoch++;
    _running = null;
    await _store.write(tokens);
    _tokens = tokens;
    _loaded = true;
    _unsaved = false;
  }
}
