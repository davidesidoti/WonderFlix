import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/navigation.dart';
import '../../../app/theme.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../auth/session_controller.dart';

/// La rete è appena tornata mentre si guardavano gli scaricati. Lo accende
/// `OfflineShell`, lo spegne [BackOnlineLine] andando altrove.
class BackOnline extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(sessionControllerProvider.select((s) => s.userId));
    return false;
  }

  void set(bool value) => state = value;
}

final backOnlineProvider =
    NotifierProvider<BackOnline, bool>(BackOnline.new);

/// La riga "Di nuovo online" in cima alle pagine degli scaricati, con "Vai
/// alla Home": chi stava scegliendo cosa guardare non viene spostato.
class BackOnlineLine extends ConsumerStatefulWidget {
  const BackOnlineLine({super.key});

  @override
  ConsumerState<BackOnlineLine> createState() => _BackOnlineLineState();
}

class _BackOnlineLineState extends ConsumerState<BackOnlineLine> {
  GoRouter? _router;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final router = GoRouter.maybeOf(context);
    if (identical(router, _router)) return;
    _router?.routerDelegate.removeListener(_onRoute);
    _router = router?..routerDelegate.addListener(_onRoute);
  }

  @override
  void dispose() {
    _router?.routerDelegate.removeListener(_onRoute);
    super.dispose();
  }

  void _onRoute() {
    if (!mounted || !ref.read(backOnlineProvider)) return;
    final path = _router!.state.uri.path;
    // Il player torna qui.
    if (path.startsWith(downloadedRoute) || path.startsWith('/play/')) return;
    ref.read(backOnlineProvider.notifier).set(false);
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(backOnlineProvider)) return const SizedBox.shrink();
    final l = AppLocalizations.of(context);
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          color: WfColors.surfaceHigh,
          border: Border(bottom: BorderSide(color: WfColors.border)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 8, 2),
          child: Row(
            children: [
              const Icon(LucideIcons.wifi, size: 18, color: WfColors.gold),
              const SizedBox(width: 10),
              Expanded(child: Text(l.offlineBackOnline)),
              TextButton(
                onPressed: () => context.go('/home'),
                child: Text(l.offlineGoHome),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
