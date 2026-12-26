import 'package:intl/intl.dart';

/// Formats a bitrate in bits per second using compact SI units.
///
/// - `0` (or non-finite) -> `'0'`
/// - `>= 1e9` -> Gbps (1 decimal under 100, 0 decimals >= 100)
/// - `>= 1e6` -> Mbps
/// - `>= 1e3` -> Kbps
/// - else -> rounded integer `bps`
String formatBitrate(double bps) {
  if (!bps.isFinite || bps == 0) return '0';
  final sign = bps < 0 ? '-' : '';
  final abs = bps.abs();
  if (abs >= 1e9) {
    return '$sign${_formatScaled(abs / 1e9)} Gbps';
  }
  if (abs >= 1e6) {
    return '$sign${_formatScaled(abs / 1e6)} Mbps';
  }
  if (abs >= 1e3) {
    return '$sign${_formatScaled(abs / 1e3)} Kbps';
  }
  return '$sign${abs.round()} bps';
}

/// Formats a metric Y-axis tick or tooltip value using its optional [unit].
String formatMetricAxisValue(double value, {String? unit}) {
  if (!value.isFinite) return '0';
  final rawUnit = unit?.trim() ?? '';
  final lower = rawUnit.toLowerCase();

  if (lower == 'bps' || lower == 'bits/s' || lower == 'bit/s') {
    return formatBitrate(value);
  }
  if (lower == '%') {
    final normalized = value == 0 ? 0.0 : value;
    return '${normalized.toStringAsFixed(normalized.abs() < 10 ? 1 : 0)}%';
  }
  if (lower == 'ms') {
    final normalized = value == 0 ? 0.0 : value;
    final formatted = normalized.abs() >= 100
        ? normalized.round().toString()
        : normalized.toStringAsFixed(1);
    return '$formatted ms';
  }
  if (lower == 'b/s' || lower == 'bytes/s' || lower == 'byte/s') {
    return _formatBytesPerSecond(value);
  }

  final compact = _formatCompactNumber(value);
  return rawUnit.isEmpty ? compact : '$compact $rawUnit';
}

/// Formats a timestamp in local time for chart X-axes.
///
/// Uses `'MMM d'` when [multiDay] is true (e.g. 7d range) and `'HH:mm'`
/// otherwise (1h / 6h / 24h).
String formatChartTimestamp(DateTime ts, {required bool multiDay}) {
  final local = ts.toLocal();
  return multiDay
      ? DateFormat('MMM d').format(local)
      : DateFormat('HH:mm').format(local);
}

/// Formats a timestamp in local time for interactive chart scrub tooltips.
String formatChartTooltipTimestamp(DateTime ts, {required bool multiDay}) {
  final local = ts.toLocal();
  return multiDay
      ? DateFormat('MMM d HH:mm').format(local)
      : DateFormat('HH:mm').format(local);
}

String _formatBytesPerSecond(double bytesPerSec) {
  if (bytesPerSec == 0) return '0 B/s';
  final sign = bytesPerSec < 0 ? '-' : '';
  final abs = bytesPerSec.abs();
  if (abs >= 1e9) {
    return '$sign${_formatScaled(abs / 1e9)} GB/s';
  }
  if (abs >= 1e6) {
    return '$sign${_formatScaled(abs / 1e6)} MB/s';
  }
  if (abs >= 1e3) {
    return '$sign${_formatScaled(abs / 1e3)} KB/s';
  }
  return '$sign${abs.round()} B/s';
}

String _formatCompactNumber(double value) {
  if (value == 0) return '0';
  final sign = value < 0 ? '-' : '';
  final abs = value.abs();
  if (abs >= 1e9) {
    return '$sign${_formatScaled(abs / 1e9)}B';
  }
  if (abs >= 1e6) {
    return '$sign${_formatScaled(abs / 1e6)}M';
  }
  if (abs >= 1e3) {
    return '$sign${_formatScaled(abs / 1e3)}k';
  }
  if (abs >= 100 || abs == abs.roundToDouble()) {
    return '$sign${abs.round()}';
  }
  return '$sign${_stripTrailingZero(abs.toStringAsFixed(1))}';
}

String _formatScaled(double value) {
  if (value >= 100) return value.round().toString();
  return _stripTrailingZero(value.toStringAsFixed(1));
}

String _stripTrailingZero(String formatted) {
  if (formatted.endsWith('.0')) {
    return formatted.substring(0, formatted.length - 2);
  }
  return formatted;
}
