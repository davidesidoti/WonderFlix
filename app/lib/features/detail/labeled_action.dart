import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../ui/form_factor.dart';

/// Pulsante con il nome sotto (telefono e TV), oro se [selected].
class LabeledAction extends StatelessWidget {
  const LabeledAction({
    super.key,
    required this.button,
    required this.label,
    this.detail,
    this.selected = false,
    this.color,
  });

  final Widget button;
  final String label;

  /// Una seconda riga sotto il nome (la dimensione di un download).
  final String? detail;
  final bool selected;

  /// Al posto del colore di [selected].
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: FormFactor.of(context).tv ? 10.5 : 11,
      color: color ?? (selected ? WfColors.gold : WfColors.creamMuted),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        button,
        const SizedBox(height: 4),
        for (final line in [label, ?detail])
          Text(
            line,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
      ],
    );
  }
}
