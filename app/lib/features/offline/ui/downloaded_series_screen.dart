import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/navigation.dart';
import '../../../app/theme.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/states.dart';
import '../../../ui/wf_buttons.dart';
import '../offline_controller.dart';
import 'downloaded_library.dart';
import 'downloaded_page.dart';
import 'downloaded_rows.dart';
import 'offline_actions.dart';
import 'offline_labels.dart';

/// Gli episodi pronti di una serie, per stagione. Cancellati tutti, si torna
/// indietro.
class DownloadedSeriesScreen extends ConsumerStatefulWidget {
  const DownloadedSeriesScreen({super.key, required this.seriesId});

  final String seriesId;

  @override
  ConsumerState<DownloadedSeriesScreen> createState() =>
      _DownloadedSeriesScreenState();
}

class _DownloadedSeriesScreenState
    extends ConsumerState<DownloadedSeriesScreen> {
  bool _editing = false;

  /// Una pagina coperta (dal player, da una conferma) o che sta già uscendo
  /// non naviga.
  void _leaveIfEmpty() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      final state = ref.read(offlineControllerProvider);
      if (!state.loaded ||
          DownloadedView(state.entries).series(widget.seriesId) != null) {
        return;
      }
      final router = GoRouter.maybeOf(context);
      if (router == null) return;
      router.canPop() ? router.pop() : router.go(downloadedRoute);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final loaded =
        ref.watch(offlineControllerProvider.select((s) => s.loaded));
    final group = ref
        .watch(offlineControllerProvider
            .select((s) => DownloadedView(s.entries)))
        .series(widget.seriesId);
    if (group == null) {
      // La pagina torna in cima quando si chiude la conferma: si riprova.
      ModalRoute.isCurrentOf(context);
      if (loaded) _leaveIfEmpty();
      return loaded ? const SizedBox.shrink() : const LoadingView();
    }
    final name = group.name;
    return DownloadedPage(
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                child: Text(name.toUpperCase(), style: WfText.display(40)),
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      [
                        l.detailEpisodes(group.titles.length),
                        offlineSize(l, group.bytes),
                      ].join(' · '),
                      style: const TextStyle(color: WfColors.creamMuted),
                    ),
                  ),
                  DownloadedSectionAction(
                    label: _editing ? l.offlineDone : l.offlineEdit,
                    onPressed: () => setState(() => _editing = !_editing),
                  ),
                ],
              ),
              if (_editing)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: WfButton.secondary(
                      label: l.offlineDeleteSeries,
                      icon: LucideIcons.trash2,
                      onPressed: () => unawaited(confirmDeleteOffline(
                          context, ref, group.entries,
                          name: name)),
                    ),
                  ),
                ),
            ],
          ),
        ),
        for (final season in group.seasons) ...[
          SliverToBoxAdapter(
            child: DownloadedSectionTitle(
              title: season.label(l),
              action: _editing
                  ? DownloadedSectionAction(
                      label: l.offlineDeleteSeason,
                      onPressed: () => unawaited(confirmDeleteOffline(
                          context, ref, season.entries,
                          name: '$name · ${season.label(l)}')),
                    )
                  : null,
            ),
          ),
          SliverList.builder(
            itemCount: season.titles.length,
            itemBuilder: (context, index) => DownloadedTitleRow(
              key: ValueKey(season.titles[index].entry.id),
              title: season.titles[index],
              editing: _editing,
              still: true,
            ),
          ),
        ],
      ],
    );
  }
}
