import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';

import 'memory_store.dart';

void main() {
  final now = DateTime.utc(2026, 12, 26, 12);

  DrimeTokens tokens({String access = 'a1', Duration left = const Duration(hours: 1)}) =>
      DrimeTokens(access: access, refresh: 'r1', expires: now.add(left), scope: 'files.write folders.write');

  String reply(String access, String refresh) =>
      jsonEncode({'access_token': access, 'refresh_token': refresh, 'expires_in': 3600});

  test('the PKCE challenge is the one of RFC 7636', () {
    expect(
      DrimeOAuth.challenge('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
      'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
    );
  });

  test('a write scope brings its read scope', () {
    expect(DrimeOAuth.missing(['files.read', 'folders.write'], 'files.write'), ['folders.write']);
  });

  test('ten callers at once cause one renewal, stored before it is used', () async {
    final store = MemoryStore(tokens(left: const Duration(minutes: 1)));
    var asked = 0;
    final answer = Completer<void>();
    final keeper = DrimeTokenKeeper(store, (fields) async {
      asked++;
      expect(fields['refresh_token'], 'r1');
      await answer.future;
      return (200, reply('a2', 'r2'));
    }, now: () => now);

    final all = Future.wait([
      for (var i = 0; i < 10; i++) keeper.valid().then((token) => (token, store.tokens?.access)),
    ]);
    await Future<void>.delayed(Duration.zero);
    answer.complete();
    expect((await all).toSet(), {('a2', 'a2')});
    expect(asked, 1);
    expect(store.tokens?.refresh, 'r2');
  });

  test('a caller with an old token gets the present one without another renewal', () async {
    var asked = 0;
    final keeper = DrimeTokenKeeper(MemoryStore(tokens(access: 'a2')), (_) async {
      asked++;
      return (200, reply('a3', 'r3'));
    }, now: () => now);
    expect(await keeper.after('a1'), 'a2');
    expect(asked, 0);
    expect(await keeper.after('a2'), 'a3');
    expect(asked, 1);
  });

  test('without a connection a valid token is still used', () async {
    final keeper = DrimeTokenKeeper(
      MemoryStore(tokens(left: const Duration(minutes: 2))),
      (_) async => throw TimeoutException('offline'),
      now: () => now,
    );
    expect(await keeper.valid(), 'a1');
  });

  test('a page of a proxy does not end the sign-in, invalid_grant does', () async {
    final store = MemoryStore(tokens(left: Duration.zero));
    var answer = (403, '<html>');
    final keeper = DrimeTokenKeeper(store, (_) async => answer, now: () => now);
    await expectLater(
      keeper.valid(),
      throwsA(isA<DrimeSignInException>().having((e) => e.failure, 'failure', DrimeSignInFailure.temporary)),
    );
    expect(store.tokens?.ended, false);
    answer = (400, '{"error":"invalid_grant"}');
    await expectLater(
      keeper.valid(),
      throwsA(isA<DrimeSignInException>().having((e) => e.failure, 'failure', DrimeSignInFailure.ended)),
    );
    expect(store.tokens?.ended, true);
  });

  test('a renewal that returns after signing out stores nothing', () async {
    final store = MemoryStore(tokens(left: Duration.zero));
    final answer = Completer<void>();
    final keeper = DrimeTokenKeeper(store, (_) async {
      await answer.future;
      return (200, reply('a2', 'r2'));
    }, now: () => now);
    final waiting = expectLater(keeper.valid(), throwsA(isA<DrimeSignInException>()));
    await Future<void>.delayed(Duration.zero);
    await keeper.replace(null);
    answer.complete();
    await waiting;
    expect(store.tokens, null);
  });

  test('a personal access token is never renewed', () async {
    final keeper = DrimeTokenKeeper(MemoryStore(DrimeTokens.personal('p')), (_) => fail('renewed'), now: () => now);
    expect(await keeper.valid(), 'p');
    expect(await keeper.after('p'), null);
  });
}
