import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:path_provider/path_provider.dart';

import '../../core/device/dev_profile.dart';
import '../../core/offline/background_offline_transfer.dart';
import '../../core/offline/dio_offline_transfer.dart';
import '../../core/offline/file_offline_store.dart';
import '../../core/offline/free_space_android.dart';
import '../../core/offline/free_space_io.dart';
import '../../core/offline/offline_root.dart';
import '../../core/platform/host_platform.dart';
import '../../core/platform/platform_info.dart';
import '../../l10n/gen/app_localizations.dart';
import '../settings/locale_controller.dart';
import 'offline_controller.dart';
import 'offline_playback.dart';

/// Accende i titoli scaricati su telefoni, tablet e PC (non sulla TV, spec
/// offline §1).
List<Override> offlineOverrides({HostPlatform? platform}) {
  final host = platform ?? currentHostPlatform();
  if (host != HostPlatform.android && !host.isDesktop) return const [];
  return [
    offlineServicesProvider.overrideWith((ref) async {
      if (host == HostPlatform.android) {
        final support = (await getApplicationSupportDirectory()).path;
        final l = lookupAppLocalizations(ref.read(localeProvider) ??
            basicLocaleListResolution(
                WidgetsBinding.instance.platformDispatcher.locales,
                AppLocalizations.supportedLocales));
        final transfer = BackgroundOfflineTransfer(
          tempDirectory: '$support/offline-temp',
          texts: OfflineNotificationTexts(
            running: l.offlineNotificationRunning,
            paused: l.offlineNotificationPaused,
            complete: l.offlineNotificationComplete,
            error: l.offlineNotificationError,
          ),
        );
        ref.onDispose(transfer.dispose);
        return OfflineServices(
          store: FileOfflineStore(Directory('$support/offline'),
              diskSpace: diskSpaceOnAndroid),
          transfer: transfer,
          requestNotifications: transfer.requestNotifications,
        );
      }
      final transfer = DioOfflineTransfer(platform: host);
      ref.onDispose(transfer.dispose);
      return OfflineServices(
        store: FileOfflineStore(
            Directory(offlineRootPath(
                env: environment(), platform: host, profile: devProfile())),
            diskSpace: (path) => diskSpaceAt(path, platform: host)),
        transfer: transfer,
      );
    }),
    offlineLibraryProvider.overrideWith((ref) =>
        ref.watch(offlineControllerProvider.select((state) => state.library))),
  ];
}
