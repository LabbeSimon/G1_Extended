import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:g1_extended/models/g1/lens_framebuffer.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/services/lens_renderer.dart';

/// The lens drawn as pixels, from the packets the app actually sent.
///
/// [LensPreview] composes a plausible dashboard out of Flutter text at the
/// optics' 640x200 proportions. This is the other thing: the glasses' own
/// 640x200 frame buffer, one bit per pixel, fed by [LensEmulator] rather
/// than by a parallel guess at what was sent, and drawn where the firmware
/// draws (see [LensRenderer]). It can therefore be wrong in the ways the
/// glasses are wrong — a line the glasses break again, a sixth line they
/// drop — which is the entire point of looking at it.
///
/// The glyphs are not the firmware's: Even Realities does not publish its
/// font. The phone's font draws each character in the room the firmware
/// gives it, thresholded to one bit.
class LensPanel extends StatefulWidget {
  const LensPanel({
    super.key,
    required this.state,
    this.showReport = true,
  });

  final LensState state;

  /// The line of chips underneath: page, status byte, what overflowed.
  final bool showReport;

  /// Above this share of lit pixels, the lens is more screen than window.
  ///
  /// Not a hard rule: a photograph legitimately fills the panel. It is a
  /// number to notice, the way a designer notices a wall of text.
  static const double inkWarningPercent = 20;

  @override
  State<LensPanel> createState() => _LensPanelState();
}

class _LensPanelState extends State<LensPanel> {
  ui.Image? _image;
  LensFramebuffer? _frame;
  int _renderToken = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_render());
  }

  @override
  void didUpdateWidget(covariant LensPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) unawaited(_render());
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  /// Redraws the panel from the state, off the widget tree.
  Future<void> _render() async {
    final token = ++_renderToken;
    final frame = await LensRenderer.rasterise(widget.state);
    if (token != _renderToken || !mounted) return;

    final image = await LensRenderer.toImage(frame);
    if (token != _renderToken || !mounted) {
      image.dispose();
      return;
    }

    setState(() {
      _image?.dispose();
      _image = image;
      _frame = frame;
    });
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: LensFramebuffer.width / LensFramebuffer.height,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xFF05070A),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: const Color(0xFF1E2A24)),
            ),
            child: image == null
                ? const SizedBox.expand()
                : ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: RawImage(
                      image: image,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.none,
                      isAntiAlias: false,
                    ),
                  ),
          ),
        ),
        if (widget.showReport) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 6, runSpacing: 6, children: _chips()),
        ],
      ],
    );
  }

  List<Widget> _chips() {
    final state = widget.state;
    final frame = _frame;
    final chips = <Widget>[_chip(state.surface.name)];

    if (state.surface == LensSurface.text) {
      if (!state.scrollBarHidden) {
        chips.add(_chip('défilement ${state.scrollPercent} %'));
      }
      chips.add(_chip(
        'status 0x${state.screenStatus.toRadixString(16).padLeft(2, '0')}',
      ));
    }
    if (state.surface == LensSurface.image && !state.imageComplete) {
      chips.add(_chip('incomplete'));
    }
    final nav = state.navigation;
    if (state.surface == LensSurface.navigation &&
        nav != null &&
        !(nav.drawn && nav.routed)) {
      chips.add(_chip(nav.drawn ? 'attente de la route' : 'attente des cartes'));
    }
    if (state.brightness != null) chips.add(_chip('lum ${state.brightness}'));
    if (state.silent) chips.add(_chip('silent'));

    if (frame != null) {
      // A blank lens after a clear is not a fault; a screen that was asked
      // to show something and lit nothing is.
      if (frame.lit == 0 && state.surface != LensSurface.blank) {
        chips.add(_chip('rien d\'allumé', warn: true));
      }
      // The bottom row lit means the content had nowhere left to go: what
      // sits below it was cut, and the wearer never sees it.
      final ink = frame.inkRatio * 100;
      if (frame.lit > 0) {
        chips.add(_chip(
          'encre ${ink.toStringAsFixed(1)} %',
          warn: ink > LensPanel.inkWarningPercent,
        ));
      }
      if (frame.lastLitRow >= LensFramebuffer.height - 1) {
        chips.add(_chip('déborde en bas', warn: true));
      }
      if (frame.lostLines > 0) {
        chips.add(_chip(
          '${frame.lostLines} ligne${frame.lostLines > 1 ? 's' : ''} perdue'
          '${frame.lostLines > 1 ? 's' : ''}',
          warn: true,
        ));
      }
      if (state.surface == LensSurface.text &&
          (state.screenStatus & 0xF0) != 0x70 &&
          frame.spillsOutsideTextColumn) {
        chips.add(_chip('hors colonne 472', warn: true));
      }
    }
    final pane = state.paneTransfer;
    if (pane != null) {
      if (pane.kind == 'news') {
        final label = pane.source == null
            ? 'news ${pane.slot ?? '?'}'
            : 'news ${pane.slot ?? '?'} · ${pane.source}';
        chips.add(_chip(label));
      } else {
        chips.add(_chip('carte ${pane.index}/${pane.total}'));
      }
      if (!pane.complete) chips.add(_chip('transfert en cours', warn: true));
    }
    if (state.unhandled.isNotEmpty) {
      final last = state.unhandled.last.toRadixString(16).padLeft(2, '0');
      chips.add(_chip('${state.unhandled.length} inconnus, dern. 0x$last'));
    }
    return chips;
  }

  Widget _chip(String label, {bool warn = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: warn ? const Color(0x33FF6B4A) : const Color(0x1AFFFFFF),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: warn ? const Color(0xFFFFB4A0) : const Color(0xFFBFC8C4),
        ),
      ),
    );
  }
}
