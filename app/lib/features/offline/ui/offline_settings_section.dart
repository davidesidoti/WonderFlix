import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/theme.dart';
import '../../../core/platform/host_platform.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../admin/admin_kit.dart';
import '../../settings/settings_kit.dart';
import '../offline_controller.dart';
import 'offline_actions.dart';
import 'offline_labels.dart';

/// Impostazioni, "Scaricati": solo Wi-Fi (telefono), spazio usato e "Cancella
/// tutti gli scaricati". Non chiede niente al server.
class OfflineSettingsSection extends ConsumerWidget {
  const OfflineSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final empty = ref.watch(
        offlineControllerProvider.select((state) => state.entries.isEmpty));
    return AdminList(
      children: [
        if (ref.watch(hostPlatformProvider) == HostPlatform.android)
          SettingsSwitchRow(
            key: const Key('offline-wifi-only'),
            label: l.offlineWifiOnly,
            hint: l.offlineWifiOnlyHint,
            value: ref.watch(offlineWifiOnlyProvider),
            onChanged: (value) => unawaited(
                ref.read(offlineWifiOnlyProvider.notifier).set(value)),
          ),
        SettingsRow(
          label: l.offlineUsedSpace,
          // Durante un download si ricostruisce solo questo numero.
          trailing: Consumer(
            builder: (context, ref, _) => Text(
              offlineSize(
                  l,
                  ref.watch(offlineControllerProvider
                      .select((state) => state.usedBytes))),
              style: const TextStyle(color: WfColors.creamMuted),
            ),
          ),
        ),
        if (!empty)
          SettingsRow(
            key: const Key('offline-delete-all'),
            label: l.offlineDeleteAll,
            trailing: const Icon(LucideIcons.trash2,
                size: 18, color: WfColors.creamMuted),
            onTap: () => unawaited(confirmDeleteOffline(
                context, ref, ref.read(offlineControllerProvider).entries)),
          ),
      ],
    );
  }
}
