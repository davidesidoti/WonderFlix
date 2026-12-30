import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/navigation.dart';
import '../../../core/offline/offline_models.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/wf_confirm_dialog.dart';
import '../../auth/session_controller.dart';
import '../offline_controller.dart';
import 'offline_labels.dart';

/// Chiede conferma e cancella [entries]. [name]: il titolo, la stagione o la
/// serie nella domanda; senza, si dice quanti sono. `true` se cancellati.
Future<bool> confirmDeleteOffline(
  BuildContext context,
  WidgetRef ref,
  List<OfflineEntry> entries, {
  String? name,
}) async {
  if (entries.isEmpty) return false;
  final l = AppLocalizations.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final bytes = entries.fold(0, (sum, entry) => sum + entry.receivedBytes);
  final confirmed = await showWfConfirmDialog(
    context,
    title: name == null
        ? l.offlineDeleteCountTitle(entries.length)
        : l.offlineDeleteTitle(name),
    message: l.offlineDeleteBody(offlineSize(l, bytes)),
    confirmLabel: l.offlineDelete,
    cancelLabel: l.profilesCancel,
  );
  if (!confirmed) return false;
  await _delete(container, entries);
  return true;
}

/// Oltre questi byte già scaricati, annullare un download chiede conferma.
const offlineCancelConfirmBytes = 100 * 1000 * 1000;

/// Annulla il download di [entry]. [name]: il titolo nella domanda.
Future<void> cancelOffline(
  BuildContext context,
  WidgetRef ref,
  OfflineEntry entry, {
  required String name,
}) async {
  if (entry.receivedBytes > offlineCancelConfirmBytes) {
    await confirmDeleteOffline(context, ref, [entry], name: name);
  } else {
    await _delete(ProviderScope.containerOf(context, listen: false), [entry]);
  }
}

/// Con il contenitore e non con `ref`: la riga tolta sparisce prima della
/// fine. Lo spazio si rilegge quando i file non ci sono più.
Future<void> _delete(
    ProviderContainer container, List<OfflineEntry> entries) async {
  await container
      .read(offlineControllerProvider.notifier)
      .deleteEntries(entries);
  container.invalidate(offlineSpaceProvider);
}

/// "Esci": con dei titoli scaricati chiede prima, perché si cancellano (spec
/// offline §8).
Future<void> confirmLogout(BuildContext context, WidgetRef ref) async {
  final session = ref.read(sessionControllerProvider.notifier);
  final userId = ref.read(sessionControllerProvider).userId;
  if (userId != null) {
    final l = AppLocalizations.of(context);
    final (:count, :bytes) = await ref
        .read(offlineControllerProvider.notifier)
        .summary(userId);
    if (count > 0) {
      if (!context.mounted) return;
      final confirmed = await showWfConfirmDialog(
        context,
        title: l.offlineLogoutTitle,
        message: l.offlineLogoutBody(count, offlineSize(l, bytes)),
        confirmLabel: l.menuLogout,
        cancelLabel: l.profilesCancel,
      );
      if (!confirmed) return;
    }
  }
  await session.logout();
}

/// "Rimuovi dal menu" su Linux è il modo di disinstallare: con dei titoli
/// scaricati, di qualunque profilo, chiede prima e poi li cancella. `false` se
/// l'utente ci ripensa.
Future<bool> confirmDeleteAllForUninstall(
    BuildContext context, WidgetRef ref) async {
  final l = AppLocalizations.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final controller = container.read(offlineControllerProvider.notifier);
  final (:count, :bytes) = await controller.summaryOfAll();
  if (count > 0) {
    if (!context.mounted) return false;
    final confirmed = await showWfConfirmDialog(
      context,
      title: l.offlineUninstallTitle,
      message: l.offlineUninstallBody(count, offlineSize(l, bytes)),
      confirmLabel: l.settingsRemoveFromMenu,
      cancelLabel: l.profilesCancel,
    );
    if (!confirmed) return false;
  }
  await controller.deleteAll();
  container.invalidate(offlineSpaceProvider);
  return true;
}

/// L'avviso che un download è partito, con "Vai agli scaricati".
void showOfflineStarted(BuildContext context) {
  final l = AppLocalizations.of(context);
  final router = GoRouter.of(context);
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(l.offlineStarted),
    // Con un'azione Flutter la terrebbe aperta finché la si tocca.
    persist: false,
    action: SnackBarAction(
      label: l.offlineOpen,
      onPressed: () => unawaited(router.push(downloadedRoute)),
    ),
  ));
}
