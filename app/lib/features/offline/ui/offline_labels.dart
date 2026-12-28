import 'package:intl/intl.dart';

import '../../../core/jellyfin/item_models.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../library/item_labels.dart';

/// "3,2 GB", o "850 MB" sotto il GB.
String offlineSize(AppLocalizations l, int bytes) => bytes >= 1000000000
    ? l.downloadsGb(NumberFormat('0.0', l.localeName).format(bytes / 1e9))
    : l.offlineMb(NumberFormat('0', l.localeName).format(bytes / 1e6));

/// "The Wrestler", o "Chernobyl · 5. Memoria perpetua" per un episodio.
String offlineTitle(JellyfinItem item) {
  final series = item.seriesName;
  if (item.kind != ItemKind.episode || series == null) return item.name;
  return '$series · ${offlineEpisodeTitle(item)}';
}

/// "5. Memoria perpetua".
String offlineEpisodeTitle(JellyfinItem item) {
  final number = item.indexNumber;
  return number == null ? item.name : '$number. ${item.name}';
}

/// Quanto è arrivato, da 0 a 1.
double offlineProgress(OfflineEntry entry) => entry.totalBytes <= 0
    ? 0
    : (entry.receivedBytes / entry.totalBytes).clamp(0.0, 1.0);

/// Perché [entry] si è fermata.
String offlineFailureLabel(AppLocalizations l, OfflineEntry entry) =>
    switch (entry.failure) {
      OfflineFailure.network => l.offlineFailNetwork,
      OfflineFailure.unauthorized => l.offlineFailUnauthorized,
      OfflineFailure.forbidden => l.offlineFailForbidden,
      OfflineFailure.notFound => l.offlineFailNotFound,
      OfflineFailure.noSpace => entry.totalBytes > 0
          ? l.offlineFailNoSpaceNeeds(offlineSize(l, entry.totalBytes))
          : l.offlineFailNoSpace,
      OfflineFailure.changed => l.offlineFailChanged,
      OfflineFailure.unplayable => l.offlineFailUnplayable,
      OfflineFailure.unknown || null => l.offlineFailUnknown,
    };

/// La seconda riga di un titolo che si sta scaricando: "0,5 di 1,2 GB · 4 min",
/// "In pausa · 0,5 di 1,2 GB", "In attesa del Wi-Fi", o l'errore.
/// [waitingWifi]: è in coda, niente si scarica e si usa solo il Wi-Fi.
String offlineStatusLine(
  AppLocalizations l,
  OfflineEntry entry, {
  Duration? remaining,
  bool waitingWifi = false,
}) {
  final size = entry.totalBytes <= 0
      ? null
      : entry.receivedBytes <= 0
          ? offlineSize(l, entry.totalBytes)
          : l.offlineReceived(offlineSize(l, entry.receivedBytes),
              offlineSize(l, entry.totalBytes));
  return switch (entry.status) {
    OfflineStatus.running => [
        ?size,
        if (remaining != null) shortDuration(l, remaining),
      ].join(' · '),
    OfflineStatus.queued => [
        waitingWifi ? l.offlineWaitingWifi : l.offlineQueued,
        ?size,
      ].join(' · '),
    OfflineStatus.paused => [l.offlinePaused, ?size].join(' · '),
    OfflineStatus.failed => offlineFailureLabel(l, entry),
    OfflineStatus.ready => offlineSize(l, entry.totalBytes),
  };
}
