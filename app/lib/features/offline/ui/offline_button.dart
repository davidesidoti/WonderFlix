import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/navigation.dart';
import '../../../app/theme.dart';
import '../../../core/jellyfin/item_models.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../../ui/wf_buttons.dart';
import '../../../ui/wf_confirm_dialog.dart';
import '../../../ui/wf_menus.dart';
import '../../detail/labeled_action.dart';
import '../../library/library_providers.dart';
import '../../reports/reports_providers.dart';
import '../offline_controller.dart';
import 'offline_actions.dart';
import 'offline_labels.dart';
import 'offline_status_icon.dart';

/// "Scarica" c'è per questo titolo: l'utente può scaricare, oppure il titolo
/// è già sul dispositivo o in coda. Sulla TV chi disegna non lo chiede.
final offlineButtonVisibleProvider =
    Provider.autoDispose.family<bool, String>((ref, itemId) {
  if (ref.watch(canDownloadOfflineProvider)) return true;
  return ref.watch(offlineAvailableProvider) &&
      ref.watch(offlineControllerProvider
          .select((state) => state.entry(itemId) != null));
});

/// Quanto si aspetta la dimensione dal server prima di mettere in coda lo
/// stesso: lo spazio si ricontrolla durante la preparazione.
const _sizeTimeout = Duration(seconds: 5);

enum _MenuChoice { pause, resume, remove, open }

/// "Scarica" di un film o di un episodio, con lo stato del suo download
/// (bozza offline, riquadro 1). Segue solo la sua voce: la scheda non si
/// ridisegna mentre il download avanza.
class OfflineButton extends ConsumerStatefulWidget {
  const OfflineButton({
    super.key,
    required this.item,
    this.labeled = false,
    this.outlined = false,
  });

  final JellyfinItem item;

  /// Nella testata del telefono: bordo tondo, stato e dimensione sotto.
  final bool labeled;

  /// Bordo tondo, come le altre azioni della testata del PC.
  final bool outlined;

  @override
  ConsumerState<OfflineButton> createState() => _OfflineButtonState();
}

class _OfflineButtonState extends ConsumerState<OfflineButton> {
  /// Il tocco è arrivato, la voce in coda non ancora.
  bool _starting = false;

  bool get _inHeader => widget.labeled || widget.outlined;

  OfflineEntry? _entry() =>
      ref.read(offlineControllerProvider).entry(widget.item.id);

  /// La dimensione, `null` se il server non la dice.
  Future<int?> _fetchSize() async {
    try {
      final info = await ref
          .read(libraryApiProvider)
          .mediaInfo(ref.read(currentUserIdProvider), widget.item.id)
          .timeout(_sizeTimeout);
      return info.versions.firstOrNull?.size;
    } on Object {
      return null;
    }
  }

  Future<void> _start(int? knownSize) async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      final controller = ref.read(offlineControllerProvider.notifier);
      final services = ref.read(offlineServicesProvider.future);
      final bytes = knownSize ?? await _fetchSize();
      final free = (await (await services)?.store.space())?.free;
      final needed = controller.spaceNeeded(bytes ?? 0);
      // Pagina già chiusa: si mette in coda, e l'errore si vede in Scaricati.
      if (mounted && free != null && free < needed) {
        // La finestra non tiene acceso il pulsante.
        unawaited(_showNoSpace(needed, free));
        return;
      }
      await controller.download([widget.item],
          sizes: {widget.item.id: ?bytes});
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _showNoSpace(int needed, int free) async {
    final l = AppLocalizations.of(context);
    final open = await showWfConfirmDialog(
      context,
      title: l.offlineNoSpaceTitle,
      message: l.offlineNoSpaceBody(
          offlineSize(l, needed), offlineSize(l, free)),
      confirmLabel: l.offlineOpen,
      cancelLabel: l.profilesCancel,
    );
    if (open && mounted) unawaited(context.push(downloadedRoute));
  }

  /// Con [OfflineFailure.forbidden] si riprova solo se il permesso è tornato.
  bool _canRetry(OfflineEntry entry) => switch (entry.failure) {
        OfflineFailure.unplayable => false,
        OfflineFailure.forbidden => ref.read(canDownloadOfflineProvider),
        _ => true,
      };

  Future<void> _openMenu(BuildContext context, OfflineEntry entry) async {
    final l = AppLocalizations.of(context);
    final failed = entry.status == OfflineStatus.failed;
    final rows = <(_MenuChoice, IconData, String)>[
      if (entry.status == OfflineStatus.queued ||
          entry.status == OfflineStatus.running)
        (_MenuChoice.pause, LucideIcons.pause, l.offlinePause),
      if (entry.status == OfflineStatus.paused)
        (_MenuChoice.resume, LucideIcons.play, l.offlineResume),
      if (failed && _canRetry(entry))
        (_MenuChoice.resume, LucideIcons.rotateCcw, l.retry),
      entry.ready
          ? (_MenuChoice.remove, LucideIcons.trash2, l.offlineDelete)
          : (_MenuChoice.remove, LucideIcons.x, l.offlineCancel),
      (_MenuChoice.open, LucideIcons.arrowRight, l.offlineOpen),
    ];
    final choice = await showMenu<_MenuChoice>(
      context: context,
      useRootNavigator: true,
      constraints: const BoxConstraints(minWidth: 112, maxWidth: 360),
      popUpAnimationStyle: wfPopUpAnimation(context),
      position: menuPositionBelow(
        context,
        estimatedHeight:
            (rows.length + (failed ? 1 : 0)) * kMinInteractiveDimension + 16,
      ),
      items: [
        if (failed) ...[
          PopupMenuItem<_MenuChoice>(
            enabled: false,
            child: Text(
              offlineFailureLabel(l, entry),
              style: const TextStyle(color: WfColors.error, fontSize: 13),
            ),
          ),
          const PopupMenuDivider(),
        ],
        for (final (value, icon, label) in rows)
          PopupMenuItem<_MenuChoice>(
            value: value,
            child: Row(
              children: [
                Icon(icon, size: 18, color: WfColors.creamMuted),
                const SizedBox(width: 12),
                Flexible(child: Text(label)),
              ],
            ),
          ),
      ],
    );
    if (choice == null || !mounted) return;
    final controller = ref.read(offlineControllerProvider.notifier);
    final id = widget.item.id;
    switch (choice) {
      case _MenuChoice.pause:
        unawaited(controller.pause(id));
      case _MenuChoice.resume:
        unawaited(controller.resume(id));
      case _MenuChoice.remove:
        // Riletta: può essere diventata pronta con il menu aperto.
        final current = _entry();
        if (current == null) return;
        if (current.ready) {
          await confirmDeleteOffline(this.context, ref, [current],
              name: offlineTitle(widget.item));
        } else {
          unawaited(controller.deleteEntries([current]));
        }
      case _MenuChoice.open:
        unawaited(this.context.push(downloadedRoute));
    }
  }

  static int _percent(OfflineEntry entry) =>
      (offlineProgress(entry) * 100).floor();

  String _label(AppLocalizations l, OfflineEntry? entry) =>
      switch (entry?.status) {
        null => l.offlineDownload,
        OfflineStatus.queued => l.offlineQueued,
        OfflineStatus.running => l.offlinePercent(_percent(entry!)),
        OfflineStatus.paused => l.offlinePaused,
        OfflineStatus.ready => l.offlineDownloaded,
        OfflineStatus.failed =>
          _canRetry(entry!) ? l.retry : l.offlineError,
      };

  /// Lo stato per intero: è anche quello che legge lo screen reader.
  String _tooltip(AppLocalizations l, OfflineEntry? entry, int? size) =>
      switch (entry?.status) {
        null || OfflineStatus.ready => [
            _label(l, entry),
            if (size != null) offlineSize(l, size),
          ].join(' · '),
        OfflineStatus.running => [
            _label(l, entry),
            offlineStatusLine(l, entry!),
          ].join(' · '),
        _ => offlineStatusLine(l, entry!),
      };

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final entry = ref.watch(offlineControllerProvider
        .select((state) => state.entry(widget.item.id)));
    // Prima di scaricare la dimensione la dice il server; nella lista degli
    // episodi no: sarebbe una richiesta per riga.
    var size = math.max(0, entry?.totalBytes ?? 0);
    var sizeLoading = false;
    if (size == 0 && _inHeader) {
      final info = ref.watch(itemMediaInfoProvider(widget.item.id));
      size = info.value?.versions.firstOrNull?.size ?? 0;
      sizeLoading = info.isLoading;
    }
    final knownSize = size > 0 ? size : null;
    final status = entry?.status;
    final ready = status == OfflineStatus.ready;
    final ring =
        status == OfflineStatus.running || status == OfflineStatus.paused;
    // Nella testata l'anello prende il posto del bordo del pulsante.
    final side = _inHeader && !ring
        ? BorderSide(color: ready ? WfColors.gold : WfColors.border)
        : BorderSide.none;
    final button = Builder(
      builder: (buttonContext) => IconButton(
        tooltip: _tooltip(l, entry, knownSize),
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          minimumSize: const Size.square(minTouchTarget),
          fixedSize: const Size.square(minTouchTarget),
          padding: EdgeInsets.zero,
          foregroundColor: WfColors.cream,
          backgroundColor: _inHeader && ready
              ? WfColors.gold.withValues(alpha: 0.15)
              : null,
          side: side,
        ),
        icon: _starting
            ? const WfButtonSpinner()
            : OfflineStatusIcon(
                entry: entry,
                ringSize: _inHeader ? minTouchTarget : null,
              ),
        onPressed: _starting
            ? null
            : () => unawaited(entry == null
                ? _start(knownSize)
                : _openMenu(buttonContext, entry)),
      ),
    );
    if (!widget.labeled) return button;
    return LabeledAction(
      button: button,
      label: _label(l, entry),
      // Il posto della dimensione c'è già mentre arriva: la pagina non salta.
      detail: knownSize != null
          ? offlineSize(l, knownSize)
          : sizeLoading
              ? ''
              : null,
      selected: ring || ready,
      color: status == OfflineStatus.failed ? WfColors.error : null,
    );
  }
}
