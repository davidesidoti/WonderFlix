import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/error_text.dart';
import '../../../app/theme.dart';
import '../../../core/jellyfin/item_models.dart';
import '../../../core/jellyfin/json_fields.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../../ui/states.dart';
import '../../../ui/wf_buttons.dart';
import '../../../ui/wf_choice_tile.dart';
import '../../../ui/wf_dialog.dart';
import '../../../ui/wf_dialog_parts.dart';
import '../../library/library_providers.dart';
import '../../library/user_data.dart';
import '../offline_controller.dart';
import 'offline_actions.dart';
import 'offline_labels.dart';

/// Un episodio con la dimensione del suo file (0 se non si sa).
typedef SizedEpisode = ({JellyfinItem item, int bytes});

final offlineEpisodesProvider = FutureProvider.autoDispose
    .family<List<SizedEpisode>, String>((ref, seriesId) => ref
        .watch(libraryApiProvider)
        .episodesWithSize(ref.watch(currentUserIdProvider), seriesId));

/// Gli episodi di [season], o di tutta la serie senza. La serie intera non ha
/// gli speciali, a meno che ci siano solo quelli.
List<SizedEpisode> offlineEpisodesOf(
    List<SizedEpisode> episodes, JellyfinItem? season) {
  if (season != null) {
    final id = jellyfinIdKey(season.id);
    return [
      for (final episode in episodes)
        if (jellyfinIdKey(episode.item.seasonId ?? '') == id) episode,
    ];
  }
  final regular = [
    for (final episode in episodes)
      if (episode.item.parentIndexNumber != 0) episode,
  ];
  return regular.isEmpty ? episodes : regular;
}

/// Il dialogo "Scarica" di una serie (bozza offline, riquadro 2), aperto su
/// [season] se c'è. Sul telefono è un foglio dal basso.
Future<void> showOfflineDownloadDialog(
  BuildContext context, {
  required JellyfinItem series,
  JellyfinItem? season,
}) async {
  final title = AppLocalizations.of(context).offlineDialogTitle(series.name);
  final body = _DownloadBody(series: series, season: season, title: title);
  final started = FormFactor.of(context).compact
      ? await showModalBottomSheet<bool>(
          context: context,
          useRootNavigator: true,
          useSafeArea: true,
          isScrollControlled: true,
          backgroundColor: WfColors.surface,
          builder: (context) => SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
              child: body,
            ),
          ),
        )
      : await showWfDialog<bool>(
          context,
          semanticLabel: title,
          padding: EdgeInsets.zero,
          builder: (context) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: body,
          ),
        );
  if ((started ?? false) && context.mounted) showOfflineStarted(context);
}

class _DownloadBody extends ConsumerStatefulWidget {
  const _DownloadBody({
    required this.series,
    required this.season,
    required this.title,
  });

  final JellyfinItem series;
  final JellyfinItem? season;
  final String title;

  @override
  ConsumerState<_DownloadBody> createState() => _DownloadBodyState();
}

/// Cosa resta da scaricare con una scelta.
class _Selection {
  _Selection(this.episodes, Map<String, OfflineEntry> entries) {
    for (final (:item, bytes: size) in episodes) {
      final entry = entries[jellyfinIdKey(item.id)];
      bytes += math.max(0, size - (entry?.receivedBytes ?? 0));
      if (entry == null || !OfflineController.reservesSpace(entry)) {
        newBytes += size;
      }
    }
  }

  final List<SizedEpisode> episodes;

  /// Da scaricare ancora: quelli fermi a metà ripartono da dove erano.
  int bytes = 0;

  /// Senza gli episodi già aggiunti: il loro spazio è già contato in
  /// [OfflineController.spaceNeeded].
  int newBytes = 0;

  int get count => episodes.length;
}

class _DownloadBodyState extends ConsumerState<_DownloadBody> {
  late bool _wholeSeries = widget.season == null;

  /// `null` finché l'utente non sceglie: i non visti, se ce ne sono.
  bool? _onlyUnwatched;

  /// Non ancora scaricato né in coda. Quelli fermi ripartono, tranne quelli
  /// che questo dispositivo non sa riprodurre.
  static bool _missing(OfflineEntry? entry) => switch (entry?.status) {
        null || OfflineStatus.paused => true,
        OfflineStatus.failed => entry!.failure != OfflineFailure.unplayable,
        _ => false,
      };

  void _download(_Selection selection) {
    unawaited(ref.read(offlineControllerProvider.notifier).download(
        [for (final episode in selection.episodes) episode.item],
        sizes: {
          for (final episode in selection.episodes)
            episode.item.id: episode.bytes,
        }));
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final season = widget.season;
    final compact = FormFactor.of(context).compact;
    final episodes = ref.watch(offlineEpisodesProvider(widget.series.id));
    Widget pill(String label, {required bool whole}) => ChoiceChip(
          label: Text(label),
          showCheckmark: false,
          materialTapTargetSize:
              compact ? MaterialTapTargetSize.padded : null,
          visualDensity: compact ? VisualDensity.standard : null,
          selected: _wholeSeries == whole,
          onSelected: (_) => setState(() => _wholeSeries = whole),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WfDialogHeader(title: widget.title),
        const SizedBox(height: 12),
        if (season != null)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              pill(season.name, whole: false),
              pill(l.offlineWholeSeries, whole: true),
            ],
          ),
        const SizedBox(height: 12),
        if (episodes.isLoading)
          const SizedBox(height: 160, child: LoadingView())
        else if (episodes.hasError)
          ..._error(l, episodes.error!)
        else
          ..._choices(l, episodes.requireValue, compact: compact),
      ],
    );
  }

  List<Widget> _error(AppLocalizations l, Object error) => [
        Text(describeError(l, error)),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: WfButton.secondary(
            label: l.retry,
            icon: LucideIcons.refreshCw,
            onPressed: () =>
                ref.invalidate(offlineEpisodesProvider(widget.series.id)),
          ),
        ),
      ];

  List<Widget> _choices(AppLocalizations l, List<SizedEpisode> episodes,
      {required bool compact}) {
    final entries = {
      for (final entry in ref.watch(
          offlineControllerProvider.select((state) => state.entries)))
        jellyfinIdKey(entry.itemId): entry,
    };
    final overrides = ref.watch(userDataOverridesProvider);
    final inScope =
        offlineEpisodesOf(episodes, _wholeSeries ? null : widget.season);
    final all = _Selection([
      for (final episode in inScope)
        if (_missing(entries[jellyfinIdKey(episode.item.id)])) episode,
    ], entries);
    if (all.count == 0) {
      return [
        Text(
          inScope.isEmpty ? l.detailNoEpisodes : l.offlineNothingLeft,
          style: const TextStyle(color: WfColors.creamMuted),
        ),
        const SizedBox(height: 8),
      ];
    }
    final unwatched = _Selection([
      for (final episode in all.episodes)
        if (!(overrides[episode.item.id] ?? episode.item.userData).played)
          episode,
    ], entries);
    final onlyUnwatched = (_onlyUnwatched ?? true) && unwatched.count > 0;
    final selection = onlyUnwatched ? unwatched : all;

    Widget tile(String title, _Selection choice, {required bool value}) {
      final enabled = choice.count > 0;
      final selected = onlyUnwatched == value;
      return Opacity(
        opacity: enabled ? 1 : 0.5,
        child: WfChoiceTile(
          title: title,
          description: l.detailEpisodes(choice.count),
          icon: selected ? LucideIcons.circleDot : LucideIcons.circle,
          trailing: choice.bytes > 0 ? offlineSize(l, choice.bytes) : null,
          selected: selected,
          onTap: enabled ? () => setState(() => _onlyUnwatched = value) : null,
        ),
      );
    }

    final space = ref.watch(offlineSpaceProvider);
    final free = space.value?.free;
    final needed = ref
        .read(offlineControllerProvider.notifier)
        .spaceNeeded(selection.newBytes);
    final fits = free == null || free >= needed;
    final button = WfButton.primary(
      label: l.offlineDownloadEpisodes(selection.count),
      icon: LucideIcons.arrowDownToLine,
      onPressed: fits && !space.isLoading ? () => _download(selection) : null,
    );
    return [
      tile(l.offlineUnwatched, unwatched, value: true),
      const SizedBox(height: 8),
      tile(l.offlineAll, all, value: false),
      const SizedBox(height: 16),
      if (!fits)
        Text(
          l.offlineNoSpaceBody(offlineSize(l, needed), offlineSize(l, free)),
          style: const TextStyle(color: WfColors.error),
        )
      else if (free != null || space.isLoading)
        Row(
          children: [
            Expanded(
              child: Text(l.offlineFreeSpace,
                  style: const TextStyle(color: WfColors.creamMuted)),
            ),
            if (free != null)
              Text(offlineSize(l, free),
                  style: const TextStyle(fontWeight: FontWeight.w600)),
          ],
        ),
      const SizedBox(height: 16),
      // Sul telefono a tutta larghezza (bozza).
      if (compact)
        button
      else
        Align(alignment: Alignment.centerRight, child: button),
    ];
  }
}
