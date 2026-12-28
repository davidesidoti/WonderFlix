import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/theme.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../../ui/states.dart';
import '../../../ui/wf_buttons.dart';
import '../../auth/session_controller.dart';
import '../../library/user_data.dart';
import '../offline_controller.dart';
import 'downloaded_library.dart';
import 'downloaded_page.dart';
import 'downloaded_rows.dart';
import 'offline_actions.dart';
import 'offline_space_bar.dart';

/// Gli scaricati (spec offline §10, bozze 3, 4 e 5): lo spazio, i download in
/// corso e i titoli pronti. Senza server c'è prima "Continua a guardare".
///
/// Qui niente chiede qualcosa al server: senza rete il client non ha
/// credenziali.
class DownloadedScreen extends ConsumerStatefulWidget {
  const DownloadedScreen({super.key});

  @override
  ConsumerState<DownloadedScreen> createState() => _DownloadedScreenState();
}

class _DownloadedScreenState extends ConsumerState<DownloadedScreen> {
  bool _editing = false;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final compact = FormFactor.of(context).compact;
    final offline = ref.watch(
        sessionControllerProvider.select((s) => s is SessionOffline));
    final loaded =
        ref.watch(offlineControllerProvider.select((s) => s.loaded));
    final view = ref.watch(
        offlineControllerProvider.select((s) => DownloadedView(s.entries)));
    final active = view.active;
    final ready = view.ready;
    // Cancellato tutto, "Modifica" non serve più.
    if (ready.isEmpty) _editing = false;

    final title = Semantics(
      header: true,
      child:
          Text(l.navDownloaded.toUpperCase(), style: WfText.display(40)),
    );
    if (view.entries.isEmpty) {
      return DownloadedPage(slivers: [
        SliverToBoxAdapter(child: title),
        SliverFillRemaining(
          hasScrollBody: false,
          child: loaded ? const _Empty() : const LoadingView(),
        ),
      ]);
    }

    final inProgress = active.isEmpty
        ? null
        : SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(
                child: DownloadedSectionTitle(
                    title: l.offlineInProgress, action: const _AllButton()),
              ),
              SliverList.builder(
                itemCount: active.length,
                itemBuilder: (context, index) => DownloadingRow(
                    key: ValueKey(active[index].id), id: active[index].id),
              ),
            ],
          );
    final done = ready.isEmpty
        ? null
        : SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(
                child: DownloadedSectionTitle(
                  title: offline ? l.offlineAll : l.offlineReady,
                  action: DownloadedSectionAction(
                    label: _editing ? l.offlineDone : l.offlineEdit,
                    onPressed: () => setState(() => _editing = !_editing),
                  ),
                ),
              ),
              if (_editing) SliverToBoxAdapter(child: _EditActions(ready)),
              SliverList.builder(
                itemCount: ready.length,
                itemBuilder: (context, index) => DownloadedGroupRow(
                    key: ValueKey(ready[index].seriesKey ??
                        ready[index].first.entry.id),
                    group: ready[index],
                    editing: _editing),
              ),
            ],
          );

    if (offline) {
      final overrides = ref.watch(userDataOverridesProvider);
      final resume = continueWatching(
          ready, (item) => overrides[item.id] ?? item.userData);
      return DownloadedPage(slivers: [
        SliverToBoxAdapter(child: title),
        const SliverToBoxAdapter(child: SizedBox(height: 10)),
        if (resume.isNotEmpty) ...[
          SliverToBoxAdapter(
              child: DownloadedSectionTitle(title: l.offlineContinue)),
          SliverList.builder(
            itemCount: resume.length,
            itemBuilder: (context, index) => ContinueRow(
                key: ValueKey(resume[index].title.entry.id),
                title: resume[index].title,
                next: resume[index].next),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: 10)),
        ],
        ?done,
        ?inProgress,
      ]);
    }

    final twoColumns = !compact && inProgress != null && done != null;
    return DownloadedPage(
      wide: twoColumns,
      slivers: [
        SliverToBoxAdapter(
          child: compact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    title,
                    const SizedBox(height: 14),
                    const OfflineSpaceBar(),
                  ],
                )
              : Row(
                  children: [
                    title,
                    const SizedBox(width: 32),
                    const Expanded(child: OfflineSpaceBar()),
                  ],
                ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 10)),
        if (twoColumns)
          SliverCrossAxisGroup(
            slivers: [
              SliverCrossAxisExpanded(
                flex: 20,
                sliver: SliverPadding(
                    padding: const EdgeInsets.only(right: 32),
                    sliver: inProgress),
              ),
              SliverCrossAxisExpanded(flex: 23, sliver: done),
            ],
          )
        else ...[
          ?inProgress,
          ?done,
        ],
      ],
    );
  }
}

/// "Pausa a tutti", o "Riprendi tutti" se niente è attivo; non c'è se non
/// farebbe nulla.
class _AllButton extends ConsumerWidget {
  const _AllButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final (active, stopped) =
        ref.watch(offlineControllerProvider.select((state) => (
              state.entries.any((entry) =>
                  entry.status == OfflineStatus.running ||
                  entry.status == OfflineStatus.queued),
              state.entries.any(DownloadingRow.resumable),
            )));
    if (!active && !stopped) return const SizedBox.shrink();
    return DownloadedSectionAction(
      label: active ? l.offlinePauseAll : l.offlineResumeAll,
      onPressed: () => unawaited(active
          ? ref.read(offlineControllerProvider.notifier).pauseAll()
          : _resumeStopped(ref)),
    );
  }

  /// Anche i falliti che si possono riprovare: `resumeAll` riprende solo
  /// quelli in pausa.
  static Future<void> _resumeStopped(WidgetRef ref) async {
    final controller = ref.read(offlineControllerProvider.notifier);
    final stopped = ref
        .read(offlineControllerProvider)
        .entries
        .where(DownloadingRow.resumable)
        .toList();
    for (final entry in stopped) {
      await controller.resume(entry.itemId);
    }
  }
}

/// In cima a "Modifica": "Cancella i visti" e "Cancella tutti gli scaricati".
class _EditActions extends ConsumerWidget {
  const _EditActions(this.ready);

  final List<DownloadedGroup> ready;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final overrides = ref.watch(userDataOverridesProvider);
    // Uno visto che si sta riguardando resta.
    bool watched(DownloadedTitle title) {
      final item = title.item;
      if (item == null) return false;
      final data = overrides[item.id] ?? item.userData;
      return data.played && data.playbackPositionTicks == 0;
    }

    final seen = [
      for (final group in ready)
        for (final title in group.titles)
          if (watched(title)) title.entry,
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (seen.isNotEmpty)
            WfButton.secondary(
              label: l.offlineDeleteWatched,
              icon: LucideIcons.eye,
              onPressed: () =>
                  unawaited(confirmDeleteOffline(context, ref, seen)),
            ),
          WfButton.secondary(
            label: l.offlineDeleteAll,
            icon: LucideIcons.trash2,
            onPressed: () => unawaited(confirmDeleteOffline(
                context, ref, ref.read(offlineControllerProvider).entries)),
          ),
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(LucideIcons.arrowDownToLine,
                  color: WfColors.gold, size: 40),
              const SizedBox(height: 16),
              Text(
                l.offlineEmptyTitle,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontWeight: FontWeight.w600, fontSize: 16),
              ),
              const SizedBox(height: 8),
              Text(
                l.offlineEmptyBody,
                textAlign: TextAlign.center,
                style: const TextStyle(color: WfColors.creamMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
