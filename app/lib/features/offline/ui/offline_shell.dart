import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/app_shell.dart';
import '../../../app/back_navigation.dart';
import '../../../app/navigation.dart';
import '../../../app/theme.dart';
import '../../../app/tv_back.dart';
import '../../../core/platform/host_platform.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../../ui/wf_menus.dart';
import '../../auth/auth_service.dart';
import '../../auth/session_controller.dart';
import '../../player/player_active.dart';
import 'offline_back_online.dart';

/// Cornice delle pagine senza server (spec offline §8, bozza 4): in cima "Sei
/// offline" con "Riprova", le impostazioni e "Cambia profilo". Riprova da sola
/// ogni [retryInterval], mai con il player aperto; quando il player si chiude
/// riprova subito.
class OfflineShell extends ConsumerStatefulWidget {
  const OfflineShell({super.key, required this.location, required this.child});

  /// Come "Server non raggiungibile".
  static const retryInterval = Duration(seconds: 15);

  final String location;
  final Widget child;

  @override
  ConsumerState<OfflineShell> createState() => _OfflineShellState();
}

class _OfflineShellState extends ConsumerState<OfflineShell> {
  final _exit = TvDoubleBackExit();
  final _subscriptions = <ProviderSubscription>[];
  ProviderContainer? _container;
  Timer? _timer;
  bool _busy = false;

  /// Il tentativo in corso l'ha chiesto l'utente: solo quello si vede.
  bool _asked = false;
  String? _location;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final container = ProviderScope.containerOf(context);
    if (identical(container, _container)) return;
    _container = container;
    _closeSubscriptions();
    // Dal contenitore e non da `ref`: sotto il player questa pagina è ferma, e
    // con lei gli ascolti di `ref`.
    _subscriptions
      ..add(container.listen<bool>(playerActiveProvider, (previous, active) {
        if (previous == true && !active) unawaited(_retry());
      }))
      ..add(container.listen<SessionState>(sessionControllerProvider, (previous, next) {
        if (previous is SessionOffline && next is SessionSignedIn) {
          container.read(backOnlineProvider.notifier).set(true);
        }
      }));
    _schedule();
  }

  void _closeSubscriptions() {
    for (final subscription in _subscriptions) {
      subscription.close();
    }
    _subscriptions.clear();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _closeSubscriptions();
    _exit.cancel();
    super.dispose();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(OfflineShell.retryInterval, () => unawaited(_retry()));
  }

  /// I 15 secondi ripartono dalla fine di ogni tentativo.
  Future<void> _retry({bool asked = false}) async {
    if (asked && !_asked) setState(() => _asked = true);
    if (_busy) return;
    _busy = true;
    _timer?.cancel();
    try {
      // Con il player aperto non fa niente.
      if (!_container!.read(playerActiveProvider)) {
        await _container!
            .read(sessionControllerProvider.notifier)
            .retryOnline();
      }
    } finally {
      _busy = false;
      if (mounted) {
        if (_asked) setState(() => _asked = false);
        _schedule();
      }
    }
  }

  void _onAndroidBack(bool didPop, Object? result) {
    if (didPop) return;
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      if (router.canPop()) {
        router.pop();
        return;
      }
      if (widget.location != downloadedRoute) {
        router.go(downloadedRoute);
        return;
      }
    }
    _exit.press(context);
  }

  void _openSettings() {
    if (widget.location != offlineSettingsRoute) {
      unawaited(context.push(offlineSettingsRoute));
    }
  }

  void _switchProfile() =>
      ref.read(sessionControllerProvider.notifier).switchProfile();

  @override
  Widget build(BuildContext context) {
    if (widget.location != _location) {
      _location = widget.location;
      _exit.cancel();
    }
    final compact = FormFactor.of(context).compact;
    final inset = MediaQuery.paddingOf(context).top;
    return PopScope(
      canPop: ref.watch(hostPlatformProvider) != HostPlatform.android,
      onPopInvokedWithResult: _onAndroidBack,
      child: Scaffold(
        body: BackNavigationHandler(
          child: Stack(
            children: [
              Positioned.fill(
                  child: ShellWithoutBottomBar(child: widget.child)),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                // Alta come la barra di `AppShell`: le pagine lasciano già
                // quel margine.
                height:
                    (compact ? shellCompactBarHeight : shellBarHeight) + inset,
                child: _bar(compact, inset),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _bar(bool compact, double inset) {
    final l = AppLocalizations.of(context);
    final reason = ref.watch(sessionControllerProvider.select((session) =>
        session is SessionOffline
            ? session.reason
            : UnreachableReason.offline));
    final label = Text(
      switch (reason) {
        UnreachableReason.offline => l.unreachableOfflineTitle,
        UnreachableReason.starting => l.unreachableStartingTitle,
        UnreachableReason.notResponding => l.unreachableDownTitle,
      },
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
    final retry = TextButton(
      onPressed: _asked ? null : () => unawaited(_retry(asked: true)),
      style: TextButton.styleFrom(
        minimumSize: const Size(0, minTouchTarget),
        padding: const EdgeInsets.symmetric(horizontal: 12),
      ),
      child: Text(_asked ? l.unreachableRetrying : l.retry, maxLines: 1),
    );
    final icon = Icon(
      reason == UnreachableReason.offline
          ? LucideIcons.wifiOff
          : LucideIcons.serverOff,
      size: 18,
      color: WfColors.creamMuted,
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: WfColors.surfaceHigh,
        border: Border(bottom: BorderSide(color: WfColors.border)),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            compact ? 4 : 24, inset, compact ? 4 : 24, 0),
        child: Row(
          children: compact
              ? [
                  _BackOr(child: icon),
                  const SizedBox(width: 4),
                  Expanded(child: label),
                  retry,
                  PopupMenuButton<VoidCallback>(
                    key: const Key('offline-menu'),
                    tooltip: l.navMore,
                    position: PopupMenuPosition.under,
                    popUpAnimationStyle: wfPopUpAnimation(context),
                    onSelected: (action) => action(),
                    itemBuilder: (context) => [
                      for (final (icon, text, action) in _actions(l))
                        PopupMenuItem(
                          value: action,
                          child: Row(
                            children: [
                              Icon(icon, size: 18, color: WfColors.cream),
                              const SizedBox(width: 12),
                              Flexible(child: Text(text)),
                            ],
                          ),
                        ),
                    ],
                    child: const SizedBox.square(
                      dimension: minTouchTarget,
                      child: Icon(LucideIcons.ellipsisVertical, size: 20),
                    ),
                  ),
                ]
              : [
                  const _BackOr(child: SizedBox.shrink()),
                  Image.asset('assets/brand/logo.png', height: 40),
                  const SizedBox(width: 32),
                  Expanded(
                    child: Row(
                      children: [
                        icon,
                        const SizedBox(width: 10),
                        Flexible(child: label),
                        const SizedBox(width: 8),
                        retry,
                      ],
                    ),
                  ),
                  for (final (icon, text, action) in _actions(l))
                    TextButton.icon(
                      onPressed: action,
                      style: TextButton.styleFrom(
                          foregroundColor: WfColors.cream),
                      icon: Icon(icon, size: 18),
                      label: Text(text, maxLines: 1),
                    ),
                ],
        ),
      ),
    );
  }

  List<(IconData, String, VoidCallback)> _actions(AppLocalizations l) => [
        (LucideIcons.settings, l.menuSettings, _openSettings),
        (LucideIcons.users, l.profilesSwitch, _switchProfile),
      ];
}

/// La freccia "indietro" se c'è una pagina a cui tornare, altrimenti [child].
class _BackOr extends StatelessWidget {
  const _BackOr({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final router = GoRouter.maybeOf(context);
    if (router == null) return SizedBox(width: 48, child: child);
    return ListenableBuilder(
      listenable: router.routerDelegate,
      builder: (context, _) => SizedBox(
        width: 48,
        child: router.canPop()
            ? IconButton(
                tooltip: AppLocalizations.of(context).navBack,
                onPressed: router.pop,
                icon: const Icon(LucideIcons.arrowLeft),
              )
            : child,
      ),
    );
  }
}
