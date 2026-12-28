import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/theme.dart';
import '../../../core/offline/offline_models.dart';
import 'offline_labels.dart';

/// Lo stato di un download in un'icona (bozza, riquadro 1): freccia, freccia
/// spenta in coda, anello con la percentuale, spunta, avviso.
class OfflineStatusIcon extends StatelessWidget {
  const OfflineStatusIcon(
      {super.key, required this.entry, this.size = 20, double? ringSize})
      : ringSize = ringSize ?? size * 1.5;

  /// `null`: non scaricato.
  final OfflineEntry? entry;

  /// Lato dell'icona.
  final double size;

  /// Lato dell'anello: di solito una volta e mezza l'icona.
  final double ringSize;

  @override
  Widget build(BuildContext context) {
    final entry = this.entry;
    return switch (entry?.status) {
      null => Icon(LucideIcons.arrowDownToLine, size: size),
      OfflineStatus.queued => Icon(LucideIcons.arrowDownToLine,
          size: size, color: WfColors.creamMuted),
      OfflineStatus.running => OfflineRing(
          progress: offlineProgress(entry!),
          size: ringSize,
          icon: LucideIcons.pause),
      OfflineStatus.paused => OfflineRing(
          progress: offlineProgress(entry!),
          size: ringSize,
          icon: LucideIcons.play),
      OfflineStatus.ready =>
        Icon(LucideIcons.check, size: size, color: WfColors.gold),
      OfflineStatus.failed =>
        Icon(LucideIcons.triangleAlert, size: size, color: WfColors.error),
    };
  }
}

/// Anello oro con [progress] (da 0 a 1) e un'icona al centro.
class OfflineRing extends StatelessWidget {
  const OfflineRing({
    super.key,
    required this.progress,
    required this.icon,
    this.size = 30,
  });

  final double progress;
  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _RingPainter(progress),
          child: Icon(icon, size: size * 0.42, color: WfColors.gold),
        ),
      );
}

class _RingPainter extends CustomPainter {
  const _RingPainter(this.progress);

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    const width = 2.0;
    final rect = (Offset.zero & size).deflate(width / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    canvas
      ..drawOval(rect, paint..color = WfColors.gold.withValues(alpha: 0.22))
      ..drawArc(rect, -math.pi / 2, 2 * math.pi * progress, false,
          paint..color = WfColors.gold);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.progress != progress;
}
