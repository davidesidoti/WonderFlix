import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../ui/form_factor.dart';
import '../../../ui/smooth_scroll.dart';
import 'offline_back_online.dart';

/// Larghezza di una colonna di righe, e di due.
const _columnWidth = 760.0;
const _twoColumnsWidth = 1240.0;

/// La struttura delle pagine degli scaricati: la riga "Di nuovo online" ferma
/// in cima e sotto gli [slivers], che scorrono.
class DownloadedPage extends StatefulWidget {
  const DownloadedPage({super.key, required this.slivers, this.wide = false});

  final List<Widget> slivers;

  /// Due colonne: più larga.
  final bool wide;

  @override
  State<DownloadedPage> createState() => _DownloadedPageState();
}

class _DownloadedPageState extends State<DownloadedPage> {
  final _scroll = SmoothScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final side = FormFactor.of(context).compact ? 16.0 : 32.0;
    final width = MediaQuery.sizeOf(context).width;
    final max = widget.wide ? _twoColumnsWidth : _columnWidth;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BackOnlineLine(),
        Expanded(
          child: CustomScrollView(
            controller: _scroll,
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                    side, 24, math.max(side, width - side - max), 32),
                sliver: SliverMainAxisGroup(slivers: widget.slivers),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
