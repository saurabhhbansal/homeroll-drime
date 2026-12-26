import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/drime/drime_api.dart';
import 'package:immich_mobile/drime/drime_oauth.dart';
import 'package:immich_mobile/drime/drime_service.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/providers/auth.provider.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/feature_message.provider.dart';
import 'package:immich_mobile/providers/gallery_permission.provider.dart';
import 'package:immich_mobile/providers/view_intent/view_intent_handler.provider.dart';
import 'package:immich_mobile/providers/websocket.provider.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:immich_mobile/utils/provider_utils.dart';
import 'package:immich_mobile/widgets/common/immich_logo.dart';
import 'package:immich_mobile/widgets/common/immich_title_text.dart';
import 'package:logging/logging.dart';

/// The way in: Drime's own page in the browser, or an access token. Then, if other phones back up to the same Drime, how
/// this one goes along with them.
class DrimeLogin extends ConsumerStatefulWidget {
  const DrimeLogin({super.key});

  @override
  ConsumerState<DrimeLogin> createState() => _DrimeLoginState();
}

class _DrimeLoginState extends ConsumerState<DrimeLogin> {
  static final _log = Logger('DrimeLogin');

  final _token = TextEditingController();
  bool _busy = false;
  bool _byToken = false;
  String? _problem;

  /// The other phones were just disconnected: nothing to ask any more
  bool _alone = false;

  /// Set once signed in while other phones use the same Drime
  ({List<String> others, bool canDisconnect})? _shared;

  DrimeService get _drime => DrimeService.instance;

  @override
  void dispose() {
    _token.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _problem = null;
    });
    String? problem;
    try {
      await action();
    } on DrimeException catch (error) {
      problem = error.message;
    } on PlatformException catch (error) {
      // the person closed the page
      problem = error.code == 'CANCELED' ? null : 'The sign-in page could not be opened.';
    } catch (error, stack) {
      _log.severe('Sign-in failed', error, stack);
      problem = 'The sign-in did not work. Please try again.';
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _problem = problem;
      });
    }
  }

  Future<void> _browser({bool withoutStorage = false}) async {
    final start = await _drime.call('sign-in', {'withoutStorage': withoutStorage});
    await FlutterWebAuth2.authenticate(url: start['url'] as String, callbackUrlScheme: DrimeOAuth.doneScheme);
    try {
      await _drime.call('sign-in/finish');
    } on DrimeException catch (error) {
      if (error.message == 'invalid_scope' && !withoutStorage) {
        return _browser(withoutStorage: true);
      }
      rethrow;
    }
    await _look();
  }

  Future<void> _useToken() async {
    await _drime.call('token', {'token': _token.text});
    _token.clear();
    await _look();
  }

  Future<void> _look() async {
    final answer = await _drime.call('devices');
    final others = (answer['others'] as List).cast<String>();
    if (others.isEmpty || _alone) {
      return _choose(viewOnly: false);
    }
    setState(() => _shared = (others: others, canDisconnect: answer['canDisconnect'] == true));
  }

  Future<void> _disconnectOthers() async {
    await _drime.call('disconnect');
    setState(() {
      _shared = null;
      _alone = true;
    });
    // that ended this phone's sign-in as well
    await _browser();
  }

  Future<void> _choose({required bool viewOnly}) async {
    await _drime.call('mode', {'viewOnly': viewOnly});
    await _enter();
  }

  Future<void> _enter() async {
    invalidateAllApiRepositoryProviders(ref);
    await NetworkRepository.setHeaders(const {}, [_drime.endpoint], token: _drime.secret);
    if (!await ref.read(authProvider.notifier).saveAuthInfo(accessToken: _drime.secret)) {
      throw const DrimeException(0, 'Your Drime account could not be read. Please try again.');
    }
    await ref.read(galleryPermissionNotifier.notifier).requestGalleryPermission();
    unawaited(_firstSync());
    if (!mounted) {
      return;
    }
    ref.read(websocketProvider.notifier).connect();
    unawaited(ref.read(featureMessageServiceProvider).markSeen());
    unawaited(context.router.replaceAll([const TabShellRoute()]));
  }

  Future<void> _firstSync() async {
    final manager = ref.read(backgroundSyncProvider);
    final viewIntent = ref.read(viewIntentHandlerProvider);
    await manager.syncLocal(full: true);
    await manager.syncRemote();
    await viewIntent.flushDeferredViewIntent();
    await manager.hashAssets();
    if (SettingsRepository.instance.appConfig.backup.syncAlbums) {
      await manager.syncLinkedAlbum();
    }
  }

  @override
  Widget build(BuildContext context) {
    final shared = _shared;
    final problem = _problem;
    return SafeArea(
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight - 48),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [
                    const Center(child: ImmichLogo(size: 112)),
                    const ImmichTitleText(),
                    ...shared == null ? _signIn(context) : _sharing(context, shared),
                    if (problem != null)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          problem,
                          textAlign: TextAlign.center,
                          style: context.textTheme.bodyMedium?.copyWith(color: context.colorScheme.error),
                        ),
                      ),
                    if (_busy)
                      const Padding(
                        padding: EdgeInsets.all(8),
                        child: Center(child: SizedBox.square(dimension: 28, child: CircularProgressIndicator())),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _signIn(BuildContext context) => [
    Text(
      'Your photos, backed up to your own Drime.',
      textAlign: TextAlign.center,
      style: context.textTheme.bodyLarge?.copyWith(color: context.colorScheme.onSurfaceVariant),
    ),
    const SizedBox(height: 24),
    if (_byToken) ...[
      TextField(
        controller: _token,
        enabled: !_busy,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          labelText: 'Access token',
          helperText: 'On app.drime.cloud under Account settings → Developers',
          helperMaxLines: 2,
          border: OutlineInputBorder(),
        ),
        onSubmitted: (_) => unawaited(_run(_useToken)),
      ),
      FilledButton(onPressed: _busy ? null : () => unawaited(_run(_useToken)), child: const Text('Connect')),
    ] else
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        onPressed: _busy ? null : () => unawaited(_run(_browser)),
        child: const Text('Sign in with Drime'),
      ),
    TextButton(
      onPressed: _busy
          ? null
          : () => setState(() {
              _byToken = !_byToken;
              _problem = null;
            }),
      child: Text(_byToken ? 'Sign in with Drime instead' : 'Use an access token'),
    ),
  ];

  List<Widget> _sharing(BuildContext context, ({List<String> others, bool canDisconnect}) shared) {
    final names = shared.others.length > 3
        ? '${shared.others.take(2).join(', ')} and ${shared.others.length - 2} more'
        : shared.others.join(', ');
    return [
      Text('Another phone uses this Drime', textAlign: TextAlign.center, style: context.textTheme.titleLarge),
      Text(
        'There are backups of $names. Changing the same library from two phones is not supported yet, so choose how to '
        'go on. No photo is removed either way.',
        textAlign: TextAlign.center,
        style: context.textTheme.bodyMedium?.copyWith(color: context.colorScheme.onSurfaceVariant),
      ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed: _busy ? null : () => unawaited(_run(() => _choose(viewOnly: true))),
        child: const Text('Only view photos here'),
      ),
      if (shared.canDisconnect)
        FilledButton.tonal(
          onPressed: _busy ? null : () => unawaited(_run(_disconnectOthers)),
          child: const Text('Disconnect the other phones'),
        ),
      TextButton(
        onPressed: _busy ? null : () => unawaited(_run(() => _choose(viewOnly: false))),
        child: const Text('I no longer use the other phones'),
      ),
      Text(
        shared.canDisconnect
            ? 'Disconnecting signs Fotos out on all phones, this one included. You then sign in here once more.'
            : 'You use an access token here. To end the connection of another phone, delete its token on Drime’s website.',
        textAlign: TextAlign.center,
        style: context.textTheme.bodySmall?.copyWith(color: context.colorScheme.onSurfaceVariant),
      ),
    ];
  }
}
