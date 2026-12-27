import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'camera_models.dart';

/// Computes the rendered video content rect inside [containerSize] using
/// `BoxFit.contain` framing, matching web's `computeVideoContentRect`.
Rect computeVideoContentRect(Size containerSize, double? videoAspectRatio) {
  if (containerSize.isEmpty ||
      containerSize.width <= 0 ||
      containerSize.height <= 0) {
    return Rect.zero;
  }
  final aspect = videoAspectRatio;
  if (aspect == null || !aspect.isFinite || aspect <= 0) {
    return Offset.zero & containerSize;
  }

  final containerAspect = containerSize.width / containerSize.height;
  if (aspect > containerAspect) {
    final width = containerSize.width;
    final height = width / aspect;
    return Rect.fromLTWH(0, (containerSize.height - height) / 2, width, height);
  }

  final height = containerSize.height;
  final width = height * aspect;
  return Rect.fromLTWH((containerSize.width - width) / 2, 0, width, height);
}

/// Projects a normalized [bbox] into pixel coordinates inside [contentRect].
Rect projectDetectionBox(CameraBbox bbox, Rect contentRect) {
  return Rect.fromLTWH(
    contentRect.left + bbox.x1 * contentRect.width,
    contentRect.top + bbox.y1 * contentRect.height,
    bbox.width * contentRect.width,
    bbox.height * contentRect.height,
  );
}

/// Returns the subject-class color used for detection bounding boxes and pills.
Color cameraDetectionColor(String objectClass) {
  return switch (objectClass.trim().toLowerCase()) {
    'person' => const Color(0xFF10B981), // emerald
    'vehicle' ||
    'car' ||
    'truck' ||
    'bus' ||
    'bicycle' ||
    'motorcycle' => const Color(0xFF38BDF8), // sky
    'animal' || 'pet' || 'dog' || 'cat' => const Color(0xFFF59E0B), // amber
    'package' || 'parcel' => const Color(0xFFA855F7), // violet
    _ => const Color(0xFFFB7185), // rose
  };
}

/// Transparent bounding-box overlay painted on top of recorded video playback.
///
/// Always wrapped in [IgnorePointer] so video taps and gestures pass through.
class CameraDetectionOverlay extends StatelessWidget {
  const CameraDetectionOverlay({
    super.key,
    required this.detections,
    this.videoAspectRatio,
    this.highlightFrameId,
  });

  final List<CameraOverlayDetection> detections;
  final double? videoAspectRatio;
  final String? highlightFrameId;

  @override
  Widget build(BuildContext context) {
    if (detections.isEmpty) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = Size(constraints.maxWidth, constraints.maxHeight);
          if (size.isEmpty || !size.width.isFinite || !size.height.isFinite) {
            return const SizedBox.shrink();
          }
          return CustomPaint(
            size: size,
            painter: _DetectionBoxPainter(
              detections: detections,
              videoAspectRatio: videoAspectRatio,
              highlightFrameId: highlightFrameId,
            ),
          );
        },
      ),
    );
  }
}

class _DetectionBoxPainter extends CustomPainter {
  const _DetectionBoxPainter({
    required this.detections,
    this.videoAspectRatio,
    this.highlightFrameId,
  });

  final List<CameraOverlayDetection> detections;
  final double? videoAspectRatio;
  final String? highlightFrameId;

  static const double _boxRadius = 6.0;
  static const double _pillHeight = 20.0;
  static const double _pillHorizontalPadding = 6.0;
  static const double _pillRadius = 4.0;

  @override
  void paint(Canvas canvas, Size size) {
    final contentRect = computeVideoContentRect(size, videoAspectRatio);
    if (contentRect.isEmpty) return;

    final highlightId = highlightFrameId?.trim();
    final hasHighlight = highlightId != null && highlightId.isNotEmpty;

    for (final detection in detections) {
      final box = projectDetectionBox(detection.bbox, contentRect);
      if (box.width < 2 || box.height < 2) continue;

      final isHighlighted =
          hasHighlight && detection.visualFrameId == highlightId;
      final color = cameraDetectionColor(detection.objectClass);
      final rrect = RRect.fromRectAndRadius(
        box,
        const Radius.circular(_boxRadius),
      );

      final fillPaint = Paint()
        ..color = color.withValues(alpha: 0.12)
        ..style = PaintingStyle.fill;
      final strokePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = isHighlighted ? 2.5 : 2.0;

      canvas.drawRRect(rrect, fillPaint);
      canvas.drawRRect(rrect, strokePaint);

      final label = _formatLabel(detection);
      final textPainter = TextPainter(
        text: TextSpan(
          text: label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            height: 1.1,
          ),
        ),
        maxLines: 1,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: (contentRect.width - 8).clamp(24.0, double.infinity));

      final pillWidth = (textPainter.width + _pillHorizontalPadding * 2).clamp(
        24.0,
        contentRect.width,
      );
      final maxLeft = (contentRect.right - pillWidth).clamp(
        contentRect.left,
        contentRect.right,
      );
      final pillLeft = box.left.clamp(contentRect.left, maxLeft);

      final preferredTop = box.top - _pillHeight - 2;
      final maxTop = (contentRect.bottom - _pillHeight).clamp(
        contentRect.top,
        contentRect.bottom,
      );
      final pillTop = (preferredTop >= contentRect.top ? preferredTop : box.top)
          .clamp(contentRect.top, maxTop);

      final pillRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(pillLeft, pillTop, pillWidth, _pillHeight),
        const Radius.circular(_pillRadius),
      );
      final pillPaint = Paint()
        ..color = const Color(0xD909090B)
        ..style = PaintingStyle.fill;
      final pillBorderPaint = Paint()
        ..color = color.withValues(alpha: isHighlighted ? 0.95 : 0.7)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0;

      canvas.drawRRect(pillRect, pillPaint);
      canvas.drawRRect(pillRect, pillBorderPaint);

      textPainter.paint(
        canvas,
        Offset(
          pillLeft + _pillHorizontalPadding,
          pillTop + (_pillHeight - textPainter.height) / 2,
        ),
      );
    }
  }

  static String _formatLabel(CameraOverlayDetection detection) {
    final raw = detection.objectClass.trim().replaceAll('_', ' ');
    final label = raw.isEmpty
        ? 'Object'
        : '${raw[0].toUpperCase()}${raw.substring(1)}';
    final score = detection.score;
    if (score == null || !score.isFinite) return label;
    final pct = (score <= 1.0 ? score * 100.0 : score).round().clamp(0, 100);
    return '$label $pct%';
  }

  @override
  bool shouldRepaint(covariant _DetectionBoxPainter oldDelegate) {
    return oldDelegate.videoAspectRatio != videoAspectRatio ||
        oldDelegate.highlightFrameId != highlightFrameId ||
        !listEquals(oldDelegate.detections, detections);
  }
}
