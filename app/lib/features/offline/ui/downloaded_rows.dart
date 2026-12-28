import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/navigation.dart';
import '../../../app/theme.dart';
import '../../../core/jellyfin/image_urls.dart';
import '../../../core/jellyfin/item_models.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../../ui/poster_card.dart';
import '../../../ui/wf_image.dart';
import '../../auth/session_controller.dart';
import '../../library/item_labels.dart';
import '../../library/library_providers.dart';
import '../../library/user_data.dart';
import '../../playback/play_launcher.dart';
import '../offline_controller.dart';
import '../offline_images.dart';
import 'downloaded_library.dart';
import 'offline_actions.dart';
import 'offline_labels.dart';
import 'offline_status_icon.dart';

/// Quanto si è visto, da 0 a 1; `null` se non iniziato.
double? _watched(JellyfinItem item, UserItemData data) {
  final runtime = item.runTimeTicks ?? 0;
  final position = data.playbackPositionTicks;
  return data.progress ??
      (position > 0 && runtime > 0
          ? (position / runtime).clamp(0.0, 1.0)
          : null);
}

/// Una riga delle pagine degli scaricati (bozza, riquadro 3): immagine, nome,
/// una riga di dati, la barra di quanto si è visto e le azioni.
class _Row extends StatelessWidget {
  const _Row({
    required this.image,
    required this.title,
    required this.subtitle,
    this.still = false,
    this.seen = false,
    this.error = false,
    this.progress,
    this.onTap,
    this.actions = const [],
  });

  final ImageRef? image;
  final String title;
  final String subtitle;

  /// Fotogramma 16:9 al posto della locandina.
  final bool still;
  final bool seen;
  final bool error;
  final double? progress;
  final VoidCallback? onTap;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final compact = FormFactor.of(context).compact;
    final width = !still ? 46.0 : (compact ? 100.0 : 128.0);
    final progress = this.progress;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: SizedBox(
                width: width,
                height: still ? width * 9 / 16 : 69,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _Picture(image),
                    if (seen)
                      const Positioned(top: 4, right: 4, child: WatchedBadge()),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 14),
                  ),
                  if (subtitle.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: error ? 3 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: error ? _errorText : WfColors.creamMuted,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                  if (progress != null) ...[
                    const SizedBox(height: 7),
                    LinearProgressIndicator(
                      value: progress,
                      minHeight: 3,
                      borderRadius: BorderRadius.circular(2),
                      color: WfColors.gold,
                      backgroundColor: WfColors.gold.withValues(alpha: 0.18),
                    ),
                  ],
                ],
              ),
            ),
            if (actions.isNotEmpty) const SizedBox(width: 8),
            ...actions,
          ],
        ),
      ),
    );
  }
}

/// Senza server solo le immagini salvate con i titoli: le altre (di un titolo
/// non finito) non si chiedono.
class _Picture extends ConsumerWidget {
  const _Picture(this.image);

  final ImageRef? image;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final image = this.image;
    final offline = ref.watch(
        sessionControllerProvider.select((s) => s is SessionOffline));
    final missing = image != null &&
        offline &&
        ref.watch(offlineImageProvider)(image.url) == null;
    return WfImage(image: missing ? null : image);
  }
}

/// Il rosso della bozza: quello dell'app, su testo piccolo, si legge male.
const _errorText = Color(0xFFE58A80);

/// Pulsante tondo in fondo a una riga.
class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        style: IconButton.styleFrom(
          fixedSize: const Size.square(minTouchTarget),
          minimumSize: const Size.square(minTouchTarget),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: WfColors.cream,
          side: BorderSide(color: WfColors.cream.withValues(alpha: 0.28)),
        ),
        icon: Icon(icon, size: 16),
      );
}

/// Un titolo che si sta scaricando. Segue da sola il suo avanzamento: durante
/// un download si ricostruisce solo questa riga.
class DownloadingRow extends ConsumerWidget {
  const DownloadingRow({super.key, required this.id});

  /// [OfflineEntry.id].
  final String id;

  static bool _canRetry(OfflineFailure? failure) =>
      failure != OfflineFailure.unplayable &&
      failure != OfflineFailure.forbidden;

  /// "Riprendi tutti" la farebbe ripartire.
  static bool resumable(OfflineEntry entry) =>
      entry.status == OfflineStatus.paused ||
      entry.status == OfflineStatus.failed && _canRetry(entry.failure);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (entry, remaining, idle) =
        ref.watch(offlineControllerProvider.select((state) {
      final entry =
          state.entries.where((entry) => entry.id == id).firstOrNull;
      return (
        entry,
        entry?.status == OfflineStatus.running ? state.remaining : null,
        entry?.status == OfflineStatus.queued &&
            !state.entries
                .any((entry) => entry.status == OfflineStatus.running),
      );
    }));
    if (entry == null) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    final title = DownloadedTitle(entry);
    final item = title.item;
    final failed = entry.status == OfflineStatus.failed;
    final paused = entry.status == OfflineStatus.paused;
    final controller = ref.read(offlineControllerProvider.notifier);
    return _Row(
      image: item == null ? null : ref.watch(imageUrlsProvider).poster(item),
      title: title.name,
      subtitle: offlineStatusLine(
        l,
        entry,
        remaining: remaining,
        waitingWifi: idle && ref.watch(offlineWifiOnlyProvider),
      ),
      error: failed,
      actions: [
        if (!failed)
          IconButton(
            tooltip: paused ? l.offlineResume : l.offlinePause,
            constraints: const BoxConstraints.tightFor(
                width: minTouchTarget, height: minTouchTarget),
            padding: EdgeInsets.zero,
            onPressed: () => unawaited(paused
                ? controller.resume(entry.itemId)
                : controller.pause(entry.itemId)),
            icon: OfflineRing(
              progress: offlineProgress(entry),
              icon: paused ? LucideIcons.play : LucideIcons.pause,
            ),
          )
        else if (_canRetry(entry.failure))
          _RoundButton(
            icon: LucideIcons.rotateCw,
            tooltip: l.retry,
            onPressed: () => unawaited(controller.resume(entry.itemId)),
          ),
        const SizedBox(width: 6),
        _RoundButton(
          icon: LucideIcons.x,
          tooltip: l.offlineCancel,
          onPressed: () => unawaited(
              cancelOffline(context, ref, entry, name: title.name)),
        ),
      ],
    );
  }
}

/// Un film pronto o una serie, in "Pronti". Con [editing] il cestino al posto
/// dell'azione.
class DownloadedGroupRow extends ConsumerWidget {
  const DownloadedGroupRow({
    super.key,
    required this.group,
    required this.editing,
  });

  final DownloadedGroup group;
  final bool editing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final series = group.seriesKey;
    if (series == null) {
      return DownloadedTitleRow(title: group.first, editing: editing);
    }
    final l = AppLocalizations.of(context);
    return _Row(
      image: _seriesPoster(ref.watch(imageUrlsProvider), group),
      title: group.name,
      subtitle: [
        l.detailEpisodes(group.titles.length),
        offlineSize(l, group.bytes),
      ].join(' · '),
      onTap: () => unawaited(context.push(downloadedSeriesRoute(series))),
      actions: [
        if (editing)
          _deleteButton(context, ref, group.entries, group.name)
        else
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 10),
            child: Icon(LucideIcons.chevronRight,
                size: 20, color: WfColors.creamMuted),
          ),
      ],
    );
  }

  /// Con ogni episodio è salvata la locandina della serie, se il server ne
  /// aveva dato il tag; altrimenti quella che viene dai dati della serie.
  static ImageRef? _seriesPoster(ImageUrls urls, DownloadedGroup group) {
    for (final title in group.titles) {
      final item = title.item;
      if (item?.seriesPrimaryImageTag != null) return urls.poster(item!);
    }
    final series = group.first.series;
    return series == null ? null : urls.poster(series);
  }
}

/// Un titolo pronto: toccandolo si guarda. Con [still] è un episodio nella
/// pagina della sua serie.
class DownloadedTitleRow extends ConsumerWidget {
  const DownloadedTitleRow({
    super.key,
    required this.title,
    required this.editing,
    this.still = false,
  });

  final DownloadedTitle title;
  final bool editing;
  final bool still;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final item = title.item;
    final size = offlineSize(l, title.entry.totalBytes);
    if (item == null) {
      // Non si può guardare: resta solo da cancellare.
      return _Row(
        image: null,
        title: title.name,
        subtitle: size,
        actions: [_deleteButton(context, ref, [title.entry], title.name)],
      );
    }
    final data = watchUserData(ref, item);
    final urls = ref.watch(imageUrlsProvider);
    final runtime = item.runtime;
    final year = item.productionYear;
    void play() => unawaited(playItem(context, ref, item));
    return _Row(
      image: still ? urls.landscape(item) : urls.poster(item),
      still: still,
      seen: still && data.played,
      title: still ? offlineEpisodeTitle(item) : title.name,
      subtitle: [
        if (!still && year != null) '$year',
        if (runtime != null) shortDuration(l, runtime),
        size,
      ].join(' · '),
      progress: _watched(item, data),
      onTap: editing ? null : play,
      actions: [
        if (editing)
          _deleteButton(context, ref, [title.entry], title.name)
        else
          _RoundButton(
              icon: LucideIcons.play, tooltip: l.actionPlay, onPressed: play),
      ],
    );
  }
}

/// Una riga di "Continua a guardare" (bozza, riquadro 4).
class ContinueRow extends ConsumerWidget {
  const ContinueRow({super.key, required this.title, required this.next});

  final DownloadedTitle title;
  final bool next;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = title.item;
    if (item == null) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    final data = watchUserData(ref, item);
    final runtime = item.runtime;
    final left =
        runtime == null ? Duration.zero : runtime - data.playbackPosition;
    void play() => unawaited(playItem(context, ref, item));
    return _Row(
      image: ref.watch(imageUrlsProvider).poster(item),
      title: title.name,
      subtitle: next
          ? [
              l.offlineNextEpisode,
              if (runtime != null) shortDuration(l, runtime),
            ].join(' · ')
          : left > Duration.zero
              ? l.offlineRemaining(shortDuration(l, left))
              : '',
      progress: next ? null : _watched(item, data),
      onTap: play,
      actions: [
        _RoundButton(
            icon: LucideIcons.play, tooltip: l.actionPlay, onPressed: play),
      ],
    );
  }
}

Widget _deleteButton(BuildContext context, WidgetRef ref,
        List<OfflineEntry> entries, String name) =>
    _RoundButton(
      icon: LucideIcons.trash2,
      tooltip: AppLocalizations.of(context).offlineDelete,
      onPressed: () => unawaited(
          confirmDeleteOffline(context, ref, entries, name: name)),
    );

/// L'azione oro a destra di un titolo, allineata al bordo delle righe.
class DownloadedSectionAction extends StatelessWidget {
  const DownloadedSectionAction(
      {super.key, required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          minimumSize: const Size(minTouchTarget, minTouchTarget),
          padding: const EdgeInsets.only(left: 12),
          alignment: Alignment.centerRight,
        ),
        child: Text(label, textAlign: TextAlign.end),
      );
}

/// Titolo di una sezione, con l'azione a destra.
class DownloadedSectionTitle extends StatelessWidget {
  const DownloadedSectionTitle({super.key, required this.title, this.action});

  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        // Alta uguale con e senza azione: entrando in "Modifica" le righe non
        // si spostano.
        constraints: const BoxConstraints(minHeight: 48),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: const TextStyle(
                      fontWeight: FontWeight.w600, fontSize: 14),
                ),
              ),
            ),
            ?action,
          ],
        ),
      );
}
