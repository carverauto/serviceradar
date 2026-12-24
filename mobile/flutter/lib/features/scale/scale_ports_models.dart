import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import 'scale_shared.dart';

/// Minimum contiguous run of adjacent ports losing link in the same reading
/// before the block is promoted as "ports that matter".
const int kScaleDarkBlockMinPorts = 12;

/// Enriched port record combining `PortThatMatters` with topology, class,
/// reading timestamp, packet totals, and current rate.
class ScalePortRecord {
  const ScalePortRecord({
    required this.port,
    required this.ifIndex,
    this.deviceName,
    this.site,
    this.hasNeighbor = false,
    this.neighborName,
    this.classifications = const <String>[],
    this.noticedAt,
    this.inPackets,
    this.outPackets,
    this.rateBps,
  });

  factory ScalePortRecord.fromSrqlRow(Map<String, Object?> row) {
    final kind = asString(row['interface_kind']);
    return ScalePortRecord(
      port: PortThatMatters.fromJson(row),
      ifIndex: asInt(row['if_index']) ?? 0,
      classifications: isImportantInterfaceKind(kind)
          ? <String>[kind!.trim().toLowerCase()]
          : const <String>[],
      noticedAt:
          asDateTime(row['oper_status_changed_at']) ??
          asDateTime(row['timestamp']),
    );
  }

  final PortThatMatters port;
  final int ifIndex;
  final String? deviceName;
  final String? site;
  final bool hasNeighbor;
  final String? neighborName;
  final List<String> classifications;
  final DateTime? noticedAt;
  final double? inPackets;
  final double? outPackets;
  final double? rateBps;

  String get displayName => (port.ifName?.trim().isNotEmpty == true)
      ? port.ifName!.trim()
      : 'port-$ifIndex';

  String get displayDevice => (deviceName?.trim().isNotEmpty == true)
      ? deviceName!.trim()
      : port.deviceId;

  String get displaySite =>
      (site?.trim().isNotEmpty == true) ? site!.trim() : 'Unknown site';

  bool get isExplicitlyImportant =>
      hasNeighbor || classifications.isNotEmpty || port.favorited;

  bool get isUnexpectedlyDown => port.isUnexpectedlyDown;

  bool get hasKnownSpeed =>
      port.speedBps != null && port.speedBps! > BigInt.zero;

  double? get utilizationPercent {
    final speed = port.speedBps;
    final rate = rateBps;
    if (speed == null || speed <= BigInt.zero || rate == null || rate < 0) {
      return null;
    }
    return (rate * 100.0) / speed.toDouble();
  }

  /// Error ratio as errors per packet (`(inErrors + outErrors) / (inPkts + outPkts)`).
  double? get errorRate {
    final totalErrors = port.inErrors + port.outErrors;
    final totalPackets = (inPackets ?? 0) + (outPackets ?? 0);
    if (totalErrors <= 0 || totalPackets <= 0) return null;
    return totalErrors / totalPackets;
  }

  /// Human-readable `"1 in N packets"` string.
  String? get oneInNPacketsLabel {
    final rate = errorRate;
    if (rate == null || rate <= 0) return null;
    final denom = math.max(1, (1.0 / rate).round());
    return '1 in ${formatScaleCount(denom)} packets';
  }
}

/// Contiguous block of >= [kScaleDarkBlockMinPorts] adjacent ports on the same
/// device that lost link in the same reading.
class PortDarkBlock {
  const PortDarkBlock({
    required this.deviceId,
    required this.deviceName,
    required this.startIndex,
    required this.endIndex,
    required this.count,
    required this.interfaceUids,
    this.noticedAt,
  });

  final String deviceId;
  final String deviceName;
  final int startIndex;
  final int endIndex;
  final int count;
  final Set<String> interfaceUids;
  final DateTime? noticedAt;
}

/// Detects solid blocks of >= [minRun] adjacent down ports on the same device
/// noticed in the same reading (no still-linked port between them).
List<PortDarkBlock> detectPortDarkBlocks(
  List<ScalePortRecord> ports, {
  int minRun = kScaleDarkBlockMinPorts,
}) {
  final byDevice = <String, List<ScalePortRecord>>{};
  for (final p in ports) {
    byDevice.putIfAbsent(p.port.deviceId, () => <ScalePortRecord>[]).add(p);
  }

  final blocks = <PortDarkBlock>[];
  for (final entry in byDevice.entries) {
    final sorted = entry.value..sort((a, b) => a.ifIndex.compareTo(b.ifIndex));
    var run = <ScalePortRecord>[];

    void flush() {
      if (run.length >= minRun) {
        blocks.add(
          PortDarkBlock(
            deviceId: entry.key,
            deviceName: run.first.displayDevice,
            startIndex: run.first.ifIndex,
            endIndex: run.last.ifIndex,
            count: run.length,
            interfaceUids: run.map((r) => r.port.interfaceUid).toSet(),
            noticedAt: run.first.noticedAt,
          ),
        );
      }
      run = <ScalePortRecord>[];
    }

    for (final port in sorted) {
      if (!port.isUnexpectedlyDown) {
        flush();
        continue;
      }
      if (run.isEmpty) {
        run.add(port);
        continue;
      }
      final prev = run.last;
      final contiguous = port.ifIndex == prev.ifIndex + 1;
      final sameReading = _sameReadingBucket(prev.noticedAt, port.noticedAt);
      if (contiguous && sameReading) {
        run.add(port);
      } else {
        flush();
        run.add(port);
      }
    }
    flush();
  }
  return blocks;
}

bool _sameReadingBucket(DateTime? a, DateTime? b) {
  if (a == null && b == null) return true;
  if (a == null || b == null) return false;
  return a.toUtc().difference(b.toUtc()).abs() <= const Duration(minutes: 5);
}

/// Mini port matrix painter so a contiguous dark block reads visually distinct
/// from scattered single down ports.
class MiniPortStripPainter extends CustomPainter {
  const MiniPortStripPainter({
    required this.ports,
    required this.downColor,
    required this.upColor,
  });

  final List<ScalePortRecord> ports;
  final Color downColor;
  final Color upColor;

  @override
  void paint(Canvas canvas, Size size) {
    final shown = ports.take(24).toList();
    if (shown.isEmpty) return;
    final cols = math.min(12, shown.length);
    final rows = (shown.length / cols).ceil();
    final cellW = size.width / cols;
    final cellH = size.height / math.max(rows, 1);
    final downPaint = Paint()..color = downColor;
    final upPaint = Paint()..color = upColor;

    for (var i = 0; i < shown.length; i++) {
      final col = i % cols;
      final row = i ~/ cols;
      final rect = Rect.fromLTWH(
        col * cellW + 0.5,
        row * cellH + 0.5,
        math.max(1, cellW - 1),
        math.max(1, cellH - 1),
      );
      canvas.drawRect(rect, shown[i].isUnexpectedlyDown ? downPaint : upPaint);
    }
  }

  @override
  bool shouldRepaint(covariant MiniPortStripPainter oldDelegate) =>
      oldDelegate.ports != ports || oldDelegate.downColor != downColor;
}
