import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart' hide Store;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/extensions/theme_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/locale_provider.dart';
import 'package:immich_mobile/providers/server_info.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/widgets/common/app_bar_dialog/server_update_notification.dart';
import 'package:package_info_plus/package_info_plus.dart';

class AppBarServerInfo extends HookConsumerWidget {
  const AppBarServerInfo({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(localeProvider);
    final user = ref.watch(currentUserProvider);
    final bool showVersionWarning = ref.watch(versionWarningPresentProvider(user));

    final appInfo = useState({});

    Future<void> getPackageInfo() async {
      final PackageInfo packageInfo = await PackageInfo.fromPlatform();

      appInfo.value = {"version": packageInfo.version, "buildNumber": packageInfo.buildNumber};
    }

    useEffect(() {
      unawaited(getPackageInfo());
      return null;
    }, []);

    const divider = Divider(thickness: 1);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (showVersionWarning) ...[const ServerUpdateNotification(), divider],
          _ServerInfoItem(
            label: context.t.server_info_box_app_version,
            text: "${appInfo.value["version"]} build.${appInfo.value["buildNumber"]}",
          ),
        ],
      ),
    );
  }
}

class _ServerInfoItem extends StatelessWidget {
  final String label;
  final String text;

  static const titleFontSize = 12.0;
  static const contentFontSize = 11.0;

  const _ServerInfoItem({required this.label, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: titleFontSize,
            color: context.textTheme.labelSmall?.color,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: contentFontSize,
              color: context.colorScheme.onSurfaceSecondary,
              fontWeight: FontWeight.w500,
              overflow: TextOverflow.ellipsis,
            ),
            textAlign: TextAlign.end,
          ),
        ),
      ],
    );
  }
}
