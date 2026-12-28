import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/theme.dart';
import '../../../core/offline/offline_store.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../offline_controller.dart';
import 'offline_labels.dart';

/// Lo spazio del dispositivo (bozza, riquadro 3): oro gli scaricati, grigio il
/// resto occupato, poi il libero.
class OfflineSpaceBar extends ConsumerStatefulWidget {
  const OfflineSpaceBar({super.key});

  @override
  ConsumerState<OfflineSpaceBar> createState() => _OfflineSpaceBarState();
}

class _OfflineSpaceBarState extends ConsumerState<OfflineSpaceBar> {
  /// Il disco si legge ogni tanto, i download avanzano di continuo: il libero
  /// di adesso è quello letto, meno quello che è arrivato dopo.
  DiskSpace? _space;
  int _usedThen = 0;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final space = ref.watch(offlineSpaceProvider).value;
    final used =
        ref.watch(offlineControllerProvider.select((s) => s.usedBytes));
    if (space != _space) {
      _space = space;
      _usedThen = used;
    }
    final total = space?.total ?? 0;
    final int free = space == null
        ? 0
        : (space.free - (used - _usedThen)).clamp(0, total);
    final other = math.max(0, total - free - used);
    // Flex vuole interi piccoli: millesimi.
    int share(int bytes) => total <= 0 ? 0 : (bytes / total * 1000).round();
    Widget part(int bytes, Color color) => Expanded(
        flex: math.max(1, share(bytes)), child: ColoredBox(color: color));
    Widget amount(int bytes, String label) => Text.rich(
          TextSpan(children: [
            TextSpan(
              text: offlineSize(l, bytes),
              style: const TextStyle(
                  color: WfColors.cream, fontWeight: FontWeight.w600),
            ),
            TextSpan(text: ' $label'),
          ]),
          style: const TextStyle(color: WfColors.creamMuted, fontSize: 12.5),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (total > 0) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: SizedBox(
              height: 7,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 2,
                children: [
                  if (used > 0) part(used, WfColors.gold),
                  if (other > 0) part(other, const Color(0xFF4A463C)),
                  if (free > 0) part(free, WfColors.surfaceHigh),
                ],
              ),
            ),
          ),
          const SizedBox(height: 7),
        ],
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          spacing: 16,
          children: [
            amount(used, l.offlineUsedLabel),
            if (space != null) amount(free, l.offlineFreeLabel),
          ],
        ),
      ],
    );
  }
}
