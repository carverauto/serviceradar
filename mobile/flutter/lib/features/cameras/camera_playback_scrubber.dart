import 'dart:math' as math;

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import 'camera_detection_overlay.dart';
import 'camera_models.dart';
import 'camera_recordings_controller.dart';

/// Interactive horizontal event-highlighted playback scrubber matching web's
/// `#camera-timeline-scrubber`.
///
/// Smart object detection markers render as full-height colored bars on top of
/// subtle basic motion/event hairlines. Tapping or dragging seeks smoothly and
/// shows a live callout pill above the track. When Smart detections exist in
/// the active window, a compact strip of quick-jump chips sits underneath.
class CameraPlaybackScrubber extends StatefulWidget {
  const CameraPlaybackScrubber({
    super.key,
    required this.window,
    required this.position,
    this.duration,
    required this.markers,
    required this.onSeek,
    this.onTapMarker,
    this.onDarkOverlay = false,
  });

  final CameraPlaybackWindow window;
  final Duration position;
  final Duration? duration;
  final List<CameraEventMarker> markers;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<CameraEventMarker>? onTapMarker;
  final bool onDarkOverlay;

  @override
  State<CameraPlaybackScrubber> createState() => _CameraPlaybackScrubberState();
}

class _CameraPlaybackScrubberState extends State<CameraPlaybackScrubber> {
  static const int _maxQuickJumpChips = 12;
  static const int _chipPreRollUs = 2000000;
  static const double _trackHeight = 36;
  static const double _hoverProximityFraction = 0.025;

  double? _scrubFraction;

  Duration get _totalDuration {
    final explicit = widget.duration;
    if (explicit != null && explicit > Duration.zero) {
      return explicit;
    }
    return widget.window.duration;
  }

  double _fractionForDuration(Duration target, Duration total) {
    final totalUs = total.inMicroseconds;
    if (totalUs <= 0) return 0;
    return (target.inMicroseconds / totalUs).clamp(0.0, 1.0);
  }

  Duration _durationForFraction(double fraction, Duration total) {
    final clamped = fraction.clamp(0.0, 1.0);
    return Duration(microseconds: (total.inMicroseconds * clamped).round());
  }

  void _handleScrub(
    double localDx,
    double trackWidth, {
    required bool dragging,
  }) {
    if (trackWidth <= 0) return;
    final total = _totalDuration;
    if (total <= Duration.zero) return;
    final fraction = (localDx / trackWidth).clamp(0.0, 1.0);
    if (dragging) {
      setState(() => _scrubFraction = fraction);
    }
    widget.onSeek(_durationForFraction(fraction, total));
  }

  CameraEventMarker? _nearestMarker(double fraction, Duration total) {
    final totalUs = total.inMicroseconds;
    if (totalUs <= 0 || widget.markers.isEmpty) return null;
    final windowStart = widget.window.fromUs;
    CameraEventMarker? bestSmart;
    var bestSmartDist = double.infinity;
    CameraEventMarker? bestBasic;
    var bestBasicDist = double.infinity;

    for (final marker in widget.markers) {
      if (marker.category == CameraDetectionCategory.recording) continue;
      final markerFraction = ((marker.peakTsUs - windowStart) / totalUs).clamp(
        0.0,
        1.0,
      );
      final dist = (markerFraction - fraction).abs();
      if (dist > _hoverProximityFraction) continue;
      if (isSmartCameraMarker(marker)) {
        if (dist < bestSmartDist) {
          bestSmartDist = dist;
          bestSmart = marker;
        }
      } else {
        if (dist < bestBasicDist) {
          bestBasicDist = dist;
          bestBasic = marker;
        }
      }
    }
    return bestSmart ?? bestBasic;
  }

  List<CameraEventMarker> _quickJumpSmartMarkers() {
    final smart =
        widget.markers
            .where(
              (m) =>
                  m.category != CameraDetectionCategory.recording &&
                  isSmartCameraMarker(m),
            )
            .toList()
          ..sort((a, b) => a.peakTsUs.compareTo(b.peakTsUs));
    if (smart.isEmpty) return const [];

    // Deduplicate markers of the same category within the same 15-second bucket,
    // keeping the highest-confidence instance.
    final byBucket = <String, CameraEventMarker>{};
    for (final marker in smart) {
      final bucket = marker.peakTsUs ~/ 15000000;
      final key = '${marker.category.wireName}:$bucket';
      final existing = byBucket[key];
      if (existing == null ||
          (marker.confidence ?? 0) > (existing.confidence ?? 0)) {
        byBucket[key] = marker;
      }
    }
    final deduped = byBucket.values.toList()
      ..sort((a, b) => a.peakTsUs.compareTo(b.peakTsUs));
    return deduped.take(_maxQuickJumpChips).toList(growable: false);
  }

  String _formatLocalTime(int epochUs, {bool includeSeconds = true}) {
    final dt = DateTime.fromMicrosecondsSinceEpoch(
      epochUs,
      isUtc: true,
    ).toLocal();
    return DateFormat(includeSeconds ? 'HH:mm:ss' : 'HH:mm').format(dt);
  }

  String _calloutText(double fraction, Duration total) {
    final offsetUs = (total.inMicroseconds * fraction).round();
    final timeStr = _formatLocalTime(widget.window.fromUs + offsetUs);
    final marker = _nearestMarker(fraction, total);
    if (marker == null) return timeStr;
    final label = marker.label.trim().isNotEmpty
        ? marker.label.trim()
        : marker.category.label;
    final pct = _markerConfidencePercent(marker);
    if (pct != null) return '$label $pct% · $timeStr';
    return '$label · $timeStr';
  }

  String _chipLabel(CameraEventMarker marker) {
    final label = marker.label.trim().isNotEmpty
        ? marker.label.trim()
        : marker.category.label;
    final pct = _markerConfidencePercent(marker);
    final time = _formatLocalTime(marker.peakTsUs, includeSeconds: false);
    if (pct != null) return '$label $pct% · $time';
    return '$label · $time';
  }

  void _seekToMarker(CameraEventMarker marker, Duration total) {
    final targetUs = marker.peakTsUs - widget.window.fromUs - _chipPreRollUs;
    final maxUs = total.inMicroseconds;
    final clampedUs = maxUs > 0 ? targetUs.clamp(0, maxUs) : 0;
    widget.onSeek(Duration(microseconds: clampedUs));
    widget.onTapMarker?.call(marker);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final total = _totalDuration;
    final totalUs = total.inMicroseconds;
    final displayFraction =
        _scrubFraction ?? _fractionForDuration(widget.position, total);
    final currentUs =
        widget.window.fromUs + (totalUs * displayFraction).round();
    final endUs = widget.window.fromUs + totalUs;
    final quickJumpMarkers = _quickJumpSmartMarkers();

    final containerBg = widget.onDarkOverlay
        ? Colors.black.withValues(alpha: 0.72)
        : palette.colors.surface;
    final containerBorder = widget.onDarkOverlay
        ? Colors.white24
        : palette.colors.line;
    final metaColor = widget.onDarkOverlay
        ? Colors.white70
        : palette.colors.muted;
    final activeMetaColor = widget.onDarkOverlay
        ? Colors.white
        : palette.colors.ink;

    return Container(
      key: const ValueKey<String>('camera_playback_scrubber'),
      padding: EdgeInsets.fromLTRB(
        widget.onDarkOverlay ? 12 : ShiftSpacing.side,
        8,
        widget.onDarkOverlay ? 12 : ShiftSpacing.side,
        8,
      ),
      decoration: BoxDecoration(
        color: containerBg,
        border: widget.onDarkOverlay
            ? Border.all(color: containerBorder, width: 0.75)
            : Border(
                top: BorderSide(color: containerBorder, width: 0.75),
                bottom: BorderSide(color: containerBorder, width: 0.75),
              ),
        borderRadius: widget.onDarkOverlay
            ? BorderRadius.circular(ShiftRadii.small)
            : null,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          LayoutBuilder(
            builder: (context, constraints) {
              final trackWidth = constraints.maxWidth;
              final scrubbing = _scrubFraction != null;
              final calloutLeft = scrubbing
                  ? (_scrubFraction! * trackWidth - 72)
                        .clamp(0.0, math.max(0.0, trackWidth - 144))
                        .toDouble()
                  : 0.0;

              return Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Semantics(
                    slider: true,
                    label: 'Playback timeline scrubber',
                    value: _formatLocalTime(currentUs),
                    child: GestureDetector(
                      key: const ValueKey<String>(
                        'camera_playback_scrubber_track',
                      ),
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) => _handleScrub(
                        details.localPosition.dx,
                        trackWidth,
                        dragging: false,
                      ),
                      onHorizontalDragStart: (details) => _handleScrub(
                        details.localPosition.dx,
                        trackWidth,
                        dragging: true,
                      ),
                      onHorizontalDragUpdate: (details) => _handleScrub(
                        details.localPosition.dx,
                        trackWidth,
                        dragging: true,
                      ),
                      onHorizontalDragEnd: (_) {
                        if (_scrubFraction != null) {
                          setState(() => _scrubFraction = null);
                        }
                      },
                      onHorizontalDragCancel: () {
                        if (_scrubFraction != null) {
                          setState(() => _scrubFraction = null);
                        }
                      },
                      child: SizedBox(
                        height: _trackHeight,
                        width: trackWidth,
                        child: CustomPaint(
                          painter: _PlaybackScrubberPainter(
                            windowStartUs: widget.window.fromUs,
                            totalUs: totalUs,
                            progressFraction: displayFraction,
                            markers: widget.markers,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (scrubbing)
                    Positioned(
                      left: calloutLeft,
                      top: -30,
                      child: IgnorePointer(
                        child: Container(
                          key: const ValueKey<String>(
                            'camera_playback_scrubber_callout',
                          ),
                          constraints: const BoxConstraints(maxWidth: 180),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xF009090B),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: Colors.white24,
                              width: 0.75,
                            ),
                            boxShadow: const <BoxShadow>[
                              BoxShadow(
                                color: Color(0x55000000),
                                blurRadius: 8,
                                offset: Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Text(
                            _calloutText(_scrubFraction!, total),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 5),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                _formatLocalTime(widget.window.fromUs),
                style: ShiftTypography.caption
                    .toTextStyle(color: metaColor, platform: palette.platform)
                    .copyWith(
                      fontSize: 10.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
              Text(
                _formatLocalTime(currentUs),
                style: ShiftTypography.caption
                    .toTextStyle(
                      color: activeMetaColor,
                      platform: palette.platform,
                    )
                    .copyWith(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
              Text(
                _formatLocalTime(endUs),
                style: ShiftTypography.caption
                    .toTextStyle(color: metaColor, platform: palette.platform)
                    .copyWith(
                      fontSize: 10.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
            ],
          ),
          if (quickJumpMarkers.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            SizedBox(
              height: 28,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: quickJumpMarkers.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, index) {
                  final marker = quickJumpMarkers[index];
                  final accent = cameraDetectionColor(marker.category.wireName);
                  return Material(
                    color: widget.onDarkOverlay
                        ? accent.withValues(alpha: 0.24)
                        : accent.withValues(alpha: 0.14),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: accent.withValues(alpha: 0.65),
                        width: 0.75,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: ValueKey<String>(
                        'camera_scrubber_chip_${marker.id}',
                      ),
                      onTap: () => _seekToMarker(marker, total),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: accent,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              _chipLabel(marker),
                              style: TextStyle(
                                color: widget.onDarkOverlay
                                    ? Colors.white
                                    : palette.colors.ink,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PlaybackScrubberPainter extends CustomPainter {
  const _PlaybackScrubberPainter({
    required this.windowStartUs,
    required this.totalUs,
    required this.progressFraction,
    required this.markers,
  });

  final int windowStartUs;
  final int totalUs;
  final double progressFraction;
  final List<CameraEventMarker> markers;

  static const Color _playheadColor = Color(0xFF38BDF8);

  @override
  void paint(Canvas canvas, Size size) {
    final trackRect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(trackRect, const Radius.circular(8));

    canvas.save();
    canvas.clipRRect(rrect);

    // Dark subtle surface matching web's bg-zinc-800/80.
    canvas.drawRect(trackRect, Paint()..color = const Color(0xFF20242A));

    // Bottom contrast scrim.
    canvas.drawRect(
      trackRect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: <Color>[Color(0x99000000), Color(0x00000000)],
        ).createShader(trackRect),
    );

    // Elapsed progress fill.
    final clampedProgress = progressFraction.clamp(0.0, 1.0);
    final playheadX = size.width * clampedProgress;
    if (playheadX > 0) {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, playheadX, size.height),
        Paint()..color = _playheadColor.withValues(alpha: 0.28),
      );
    }

    // Event markers: basic hairlines first, smart full-height bars on top.
    if (totalUs > 0 && markers.isNotEmpty) {
      final basic = <CameraEventMarker>[];
      final smart = <CameraEventMarker>[];
      for (final marker in markers) {
        if (marker.category == CameraDetectionCategory.recording) continue;
        if (isSmartCameraMarker(marker)) {
          smart.add(marker);
        } else {
          basic.add(marker);
        }
      }

      for (final marker in basic) {
        final span = _markerSpan(marker, size.width, minWidth: 2.0);
        if (span == null) continue;
        final color = cameraDetectionColor(marker.category.wireName);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(span.left, size.height - 4, span.width, 4),
            const Radius.circular(2),
          ),
          Paint()..color = color.withValues(alpha: 0.6),
        );
      }

      for (final marker in smart) {
        final span = _markerSpan(marker, size.width, minWidth: 4.0);
        if (span == null) continue;
        final color = cameraDetectionColor(marker.category.wireName);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(span.left, 3, span.width, size.height - 6),
            const Radius.circular(3),
          ),
          Paint()..color = color.withValues(alpha: 0.92),
        );
      }
    }

    canvas.restore();

    // Glowing playhead line + top dot.
    final x = playheadX.clamp(1.0, math.max(1.0, size.width - 1.0)).toDouble();
    canvas.drawLine(
      Offset(x, -2),
      Offset(x, size.height + 2),
      Paint()
        ..color = _playheadColor.withValues(alpha: 0.45)
        ..strokeWidth = 6
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
    );
    canvas.drawLine(
      Offset(x, -2),
      Offset(x, size.height + 2),
      Paint()
        ..color = _playheadColor
        ..strokeWidth = 2.0,
    );
    canvas.drawCircle(Offset(x, 1), 4.5, Paint()..color = _playheadColor);
    canvas.drawCircle(
      Offset(x, 1),
      4.5,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.25,
    );
  }

  ({double left, double width})? _markerSpan(
    CameraEventMarker marker,
    double trackWidth, {
    required double minWidth,
  }) {
    final startUs = marker.startUs <= marker.endUs
        ? marker.startUs
        : marker.peakTsUs;
    final endUs = marker.endUs >= marker.startUs
        ? marker.endUs
        : marker.peakTsUs;
    final windowEndUs = windowStartUs + totalUs;
    if (endUs < windowStartUs || startUs > windowEndUs) return null;

    final startFrac = ((startUs - windowStartUs) / totalUs).clamp(0.0, 1.0);
    final endFrac = ((endUs - windowStartUs) / totalUs).clamp(0.0, 1.0);
    final rawWidth = (endFrac - startFrac) * trackWidth;
    final width = math.max(rawWidth, minWidth);
    final left = (startFrac * trackWidth)
        .clamp(0.0, math.max(0.0, trackWidth - width))
        .toDouble();
    return (left: left, width: width);
  }

  @override
  bool shouldRepaint(covariant _PlaybackScrubberPainter oldDelegate) {
    return oldDelegate.windowStartUs != windowStartUs ||
        oldDelegate.totalUs != totalUs ||
        oldDelegate.progressFraction != progressFraction ||
        oldDelegate.markers != markers;
  }
}

int? _markerConfidencePercent(CameraEventMarker marker) {
  final value = marker.confidence;
  if (value == null || !value.isFinite) return null;
  final pct = value <= 1.0 ? value * 100.0 : value;
  return pct.round().clamp(0, 100);
}
