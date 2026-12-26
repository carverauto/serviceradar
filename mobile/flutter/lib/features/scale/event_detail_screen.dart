import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import 'scale_shared.dart';

/// Full-page Shift event detail view replacing the stubby bottom sheet.
///
/// Renders immediately with initial fields, then optionally hydrates the full
/// event record via [loadFullEvent] and resolves a missing device hostname via
/// [resolveDeviceHostname].
class EventDetailScreen extends StatefulWidget {
  const EventDetailScreen({
    super.key,
    required this.id,
    required this.title,
    required this.severity,
    required this.timestamp,
    this.severityId,
    this.source,
    this.deviceUid,
    this.deviceHostname,
    this.raw = const <String, Object?>{},
    this.loadFullEvent,
    this.resolveDeviceHostname,
    this.onOpenDevice,
    this.onViewAllEvents,
    this.now,
  });

  final String id;
  final String title;
  final String severity;
  final int? severityId;
  final DateTime timestamp;
  final String? source;
  final String? deviceUid;
  final String? deviceHostname;
  final Map<String, Object?> raw;
  final Future<Map<String, Object?>?> Function(String eventId)? loadFullEvent;
  final Future<String?> Function(String deviceUid)? resolveDeviceHostname;
  final ValueChanged<String>? onOpenDevice;
  final VoidCallback? onViewAllEvents;
  final DateTime? now;

  @override
  State<EventDetailScreen> createState() => _EventDetailScreenState();
}

class _EventDetailScreenState extends State<EventDetailScreen> {
  static final DateFormat _localFullFormat = DateFormat(
    'EEE, MMM d, y · HH:mm:ss',
  );
  static final DateFormat _utcFormat = DateFormat('y-MM-dd HH:mm:ss');
  static const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');

  late Map<String, Object?> _raw;
  late String _title;
  late String _severity;
  int? _severityId;
  late DateTime _timestamp;
  String? _source;
  String? _deviceUid;
  String? _deviceHostname;
  bool _hydrating = false;
  bool _payloadExpanded = false;

  @override
  void initState() {
    super.initState();
    _raw = Map<String, Object?>.from(widget.raw);
    _title = widget.title;
    _severity = widget.severity;
    _severityId = widget.severityId ?? asInt(_raw['severity_id']);
    _timestamp = widget.timestamp;
    _source = widget.source;
    _deviceUid = widget.deviceUid;
    _deviceHostname = widget.deviceHostname;
    unawaited(_hydrate());
  }

  Future<void> _hydrate() async {
    final loadFull = widget.loadFullEvent;
    final resolveHost = widget.resolveDeviceHostname;
    final shouldLoadEvent = loadFull != null && widget.id.trim().isNotEmpty;
    final needsInitialHost =
        resolveHost != null &&
        _deviceUid != null &&
        _deviceUid!.trim().isNotEmpty &&
        (_deviceHostname == null ||
            _deviceHostname!.trim().isEmpty ||
            isRawSrDeviceId(_deviceHostname));

    if (!shouldLoadEvent && !needsInitialHost) return;

    if (mounted) setState(() => _hydrating = true);

    try {
      if (shouldLoadEvent) {
        final full = await loadFull(widget.id.trim());
        if (full != null && mounted) {
          _mergeFullEvent(full);
        }
      }
      final uid = _deviceUid?.trim();
      final stillNeedsHost =
          resolveHost != null &&
          uid != null &&
          uid.isNotEmpty &&
          (_deviceHostname == null ||
              _deviceHostname!.trim().isEmpty ||
              isRawSrDeviceId(_deviceHostname));
      if (stillNeedsHost) {
        final resolved = await resolveHost(uid);
        if (resolved != null &&
            resolved.trim().isNotEmpty &&
            !isRawSrDeviceId(resolved) &&
            mounted) {
          setState(() => _deviceHostname = resolved.trim());
        }
      }
    } catch (_) {
      // Hydration is best-effort; never replace initial event details.
    } finally {
      if (mounted) setState(() => _hydrating = false);
    }
  }

  void _mergeFullEvent(Map<String, Object?> full) {
    final merged = Map<String, Object?>.from(_raw)..addAll(full);
    final deviceMap = asJsonMap(merged['device']);
    final nextTitle =
        asString(full['message']) ?? asString(full['title']) ?? _title;
    final nextSeverity = asString(full['severity']) ?? _severity;
    final nextSeverityId = asInt(full['severity_id']) ?? _severityId;
    final nextTime = asDateTime(full['time']) ?? _timestamp;
    final nextSource =
        asString(full['host']) ?? asString(full['source']) ?? _source;
    final nextUid =
        asString(full['device_uid']) ??
        asString(deviceMap?['uid']) ??
        _deviceUid;
    final candidateHost =
        asString(full['device_hostname']) ??
        asString(full['hostname']) ??
        asString(deviceMap?['hostname']);
    final nextHost =
        (candidateHost != null &&
            candidateHost.trim().isNotEmpty &&
            !isRawSrDeviceId(candidateHost))
        ? candidateHost.trim()
        : _deviceHostname;

    setState(() {
      _raw = merged;
      _title = nextTitle;
      _severity = nextSeverity;
      _severityId = nextSeverityId;
      _timestamp = nextTime;
      _source = nextSource;
      _deviceUid = nextUid;
      _deviceHostname = nextHost;
    });
  }

  _SeverityTone _severityTone(ShiftPalette palette) {
    final lower = _severity.trim().toLowerCase();
    final id = _severityId ?? 0;
    if (id >= 5 ||
        lower == 'fatal' ||
        lower == 'emergency' ||
        lower == 'critical') {
      return _SeverityTone(
        label: _capitalize(_severity, fallback: 'Critical'),
        dot: palette.status.critical.fill,
        fg: palette.status.critical.foreground,
        bg: palette.status.critical.background,
      );
    }
    if (id == 4 || lower == 'high' || lower == 'error' || lower == 'err') {
      return _SeverityTone(
        label: _capitalize(_severity, fallback: 'High'),
        dot: palette.status.critical.fill,
        fg: palette.status.critical.foreground,
        bg: palette.status.critical.background,
      );
    }
    if (id == 3 || lower == 'warning' || lower == 'medium' || lower == 'warn') {
      return _SeverityTone(
        label: _capitalize(_severity, fallback: 'Warning'),
        dot: palette.status.warning.fill,
        fg: palette.status.warning.foreground,
        bg: palette.status.warning.background,
      );
    }
    if (id == 1 || lower == 'info' || lower == 'informational') {
      return _SeverityTone(
        label: _capitalize(_severity, fallback: 'Info'),
        dot: palette.chart[0],
        fg: palette.colors.ink,
        bg: palette.colors.subtle,
      );
    }
    return _SeverityTone(
      label: _capitalize(_severity, fallback: 'Event'),
      dot: palette.status.unknown.fill,
      fg: palette.colors.muted,
      bg: palette.colors.subtle,
    );
  }

  String _capitalize(String raw, {required String fallback}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return fallback;
    return '${trimmed[0].toUpperCase()}${trimmed.substring(1)}';
  }

  String _cleanScalar(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return '';
    return isRawSrDeviceId(trimmed) ? formatShortDeviceId(trimmed) : trimmed;
  }

  String? _extractActor() {
    final rawActor = _raw['actor'];
    if (rawActor is String && rawActor.trim().isNotEmpty) {
      return rawActor.trim();
    }
    final actorMap = asJsonMap(rawActor);
    if (actorMap != null) {
      final user = asJsonMap(actorMap['user']);
      final userName = asString(user?['name']) ?? asString(actorMap['name']);
      if (userName != null && userName.trim().isNotEmpty) {
        return userName.trim();
      }
      final process = asJsonMap(actorMap['process']);
      final procName = asString(process?['name']);
      if (procName != null && procName.trim().isNotEmpty) {
        return procName.trim();
      }
    }
    return null;
  }

  Map<String, Object?> _payloadData() {
    final payload = <String, Object?>{};
    const payloadKeys = <String>[
      'unmapped',
      'raw_data',
      'metadata',
      'attributes',
      'observables',
      'device',
      'actor',
    ];
    for (final key in payloadKeys) {
      final value = _raw[key];
      if (value == null) continue;
      if (value is Map && value.isNotEmpty) {
        payload[key] = value;
      } else if (value is List && value.isNotEmpty) {
        payload[key] = value;
      } else if (value is String && value.trim().isNotEmpty) {
        final decoded = _tryDecodeJson(value.trim());
        if (decoded is Map && decoded.isNotEmpty) {
          payload[key] = decoded;
        } else if (decoded is List && decoded.isNotEmpty) {
          payload[key] = decoded;
        } else if (key == 'raw_data') {
          payload[key] = value.trim();
        }
      }
    }
    // Include any other nested map/list keys not already captured.
    for (final entry in _raw.entries) {
      if (payload.containsKey(entry.key)) continue;
      final value = entry.value;
      if ((value is Map && value.isNotEmpty) ||
          (value is List && value.isNotEmpty)) {
        payload[entry.key] = value;
      }
    }
    return payload;
  }

  Object? _tryDecodeJson(String text) {
    if (!text.startsWith('{') && !text.startsWith('[')) return null;
    try {
      return jsonDecode(text);
    } catch (_) {
      return null;
    }
  }

  String _fullCopyText() {
    final map = <String, Object?>{
      if (widget.id.isNotEmpty) 'id': widget.id,
      'title': _title,
      'severity': _severity,
      'time': _timestamp.toUtc().toIso8601String(),
      if (_deviceUid?.isNotEmpty == true) 'device_uid': _deviceUid,
      if (_deviceHostname?.isNotEmpty == true)
        'device_hostname': _deviceHostname,
      ..._raw,
    };
    return _prettyJson.convert(map);
  }

  void _copyToClipboard(String text, String message) {
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  List<_MetaEntry> _metadataEntries() {
    const consumedKeys = <String>{
      'id',
      'message',
      'title',
      'severity',
      'severity_id',
      'time',
      'timestamp',
      'source',
      'host',
      'hostname',
      'device_uid',
      'device_hostname',
      'log_name',
      'category_name',
      'class_name',
      'activity_name',
      'type_name',
      'status',
      'actor',
      'trace_id',
      'unmapped',
      'raw_data',
      'metadata',
      'attributes',
      'observables',
      'device',
    };

    final entries = <_MetaEntry>[];
    void add(String label, String? value, {String? copyValue}) {
      final clean = value?.trim() ?? '';
      if (clean.isEmpty) return;
      entries.add(_MetaEntry(label: label, value: clean, copyValue: copyValue));
    }

    final cleanSource = _cleanScalar(_source);
    final cleanHost = _cleanScalar(
      asString(_raw['host']) ?? asString(_raw['hostname']),
    );
    final logName = asString(_raw['log_name'])?.trim() ?? '';
    if (cleanSource.isNotEmpty && cleanSource != logName) {
      add('Source', cleanSource);
    }
    if (cleanHost.isNotEmpty && cleanHost != cleanSource) {
      add('Host', cleanHost);
    }
    add('Log name', logName);
    add('Category', asString(_raw['category_name']));
    add('Class', asString(_raw['class_name']));
    add('Activity', asString(_raw['activity_name']));
    add('Type', asString(_raw['type_name']));
    add('Status', asString(_raw['status']));
    add('Actor', _extractActor());
    final sevDisplay = _severityId != null
        ? '${_capitalize(_severity, fallback: 'Event')} (ID $_severityId)'
        : _capitalize(_severity, fallback: 'Event');
    add('Severity', sevDisplay);
    final traceId = asString(_raw['trace_id']);
    if (traceId != null && traceId.trim().isNotEmpty) {
      add(
        'Trace ID',
        traceId.trim().length > 16
            ? '${traceId.trim().substring(0, 16)}…'
            : traceId.trim(),
        copyValue: traceId.trim(),
      );
    }
    if (widget.id.trim().isNotEmpty) {
      final idTrim = widget.id.trim();
      final shortId = idTrim.length >= 32 && idTrim.contains('-')
          ? idTrim.substring(0, 8)
          : formatShortDeviceId(idTrim);
      add('Event ID', shortId, copyValue: idTrim);
    }

    // Add any remaining non-empty scalar keys from raw.
    final extras = _raw.keys.where((k) => !consumedKeys.contains(k)).toList()
      ..sort();
    for (final key in extras) {
      final val = _raw[key];
      if (val == null || val is Map || val is List) continue;
      final str = val.toString().trim();
      if (str.isEmpty) continue;
      final display = isRawSrDeviceId(str) ? formatShortDeviceId(str) : str;
      add(_humanizeKey(key), display);
    }

    return entries;
  }

  String _humanizeKey(String key) {
    final words = key
        .split(RegExp(r'[_\-]+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.isEmpty) return key;
    final first = '${words.first[0].toUpperCase()}${words.first.substring(1)}';
    return <String>[first, ...words.skip(1)].join(' ');
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final tone = _severityTone(palette);
    final now = (widget.now ?? DateTime.now()).toUtc();
    final localTs = _timestamp.toLocal();
    final age = formatScaleAge(_timestamp, now);
    final deviceUid = _deviceUid?.trim();
    final hasDevice = deviceUid != null && deviceUid.isNotEmpty;
    final deviceMap = asJsonMap(_raw['device']);
    final deviceLabel = hasDevice
        ? formatDisplayDeviceLabel(
            hostname: _deviceHostname,
            displayName: asString(deviceMap?['name']),
            ip: asString(deviceMap?['ip']),
            deviceUid: deviceUid,
          )
        : '';
    final shortDeviceId = hasDevice ? formatShortDeviceId(deviceUid) : '';
    final showSecondaryDeviceId =
        hasDevice && shortDeviceId.isNotEmpty && shortDeviceId != deviceLabel;
    final canOpenDevice = hasDevice && widget.onOpenDevice != null;

    final metadata = _metadataEntries();
    final payload = _payloadData();
    final payloadJson = payload.isEmpty ? null : _prettyJson.convert(payload);

    return Scaffold(
      key: const ValueKey<String>('event_detail_screen'),
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            title: 'Event',
            trailing: <Widget>[
              ShiftCircleButton(
                icon: Icons.copy_rounded,
                tooltip: 'Copy event',
                onPressed: () =>
                    _copyToClipboard(_fullCopyText(), 'Copied event details'),
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: tone.bg,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: tone.dot,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              tone.label,
                              style: ShiftTypography.label.toTextStyle(
                                color: tone.fg,
                                platform: palette.platform,
                                weightOverride: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: ShiftSpacing.small),
                      SelectableText(
                        _title,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                      if (_hydrating) ...<Widget>[
                        const SizedBox(height: ShiftSpacing.xsmall),
                        Text(
                          'Loading full event details…',
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const ShiftSectionHeader(title: 'Timestamp'),
                ScaleSectionSurface(
                  children: <Widget>[
                    ScaleSummaryRow(
                      title: _localFullFormat.format(localTs),
                      subtitle: '${_utcFormat.format(_timestamp.toUtc())} UTC',
                      value: age.isNotEmpty ? age : null,
                    ),
                  ],
                ),
                if (hasDevice) ...<Widget>[
                  const ShiftSectionHeader(title: 'Device'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      ShiftRow(
                        key: const ValueKey<String>('event_detail_device_card'),
                        leading: Icon(
                          Icons.dns_outlined,
                          size: 20,
                          color: palette.colors.muted,
                        ),
                        title: deviceLabel,
                        subtitle: showSecondaryDeviceId ? shortDeviceId : null,
                        trailing: canOpenDevice
                            ? ShiftTrailing.chevron
                            : ShiftTrailing.none,
                        onTap: canOpenDevice
                            ? () => widget.onOpenDevice!(deviceUid)
                            : null,
                      ),
                    ],
                  ),
                ],
                if (metadata.isNotEmpty) ...<Widget>[
                  const ShiftSectionHeader(title: 'Event details'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      for (var i = 0; i < metadata.length; i++) ...<Widget>[
                        if (i > 0) const ShiftHairlineDivider(),
                        _MetadataRow(
                          entry: metadata[i],
                          onCopy: metadata[i].copyValue == null
                              ? null
                              : () => _copyToClipboard(
                                  metadata[i].copyValue!,
                                  'Copied ${metadata[i].label}',
                                ),
                        ),
                      ],
                    ],
                  ),
                ],
                if (payloadJson != null) ...<Widget>[
                  const ShiftSectionHeader(title: 'Raw data'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      InkWell(
                        key: const ValueKey<String>(
                          'event_detail_payload_toggle',
                        ),
                        onTap: () => setState(
                          () => _payloadExpanded = !_payloadExpanded,
                        ),
                        splashColor: palette.colors.selected,
                        highlightColor: palette.colors.selected,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: ShiftSpacing.side,
                            vertical: 14,
                          ),
                          child: Row(
                            children: <Widget>[
                              Icon(
                                Icons.data_object_rounded,
                                size: 20,
                                color: palette.colors.muted,
                              ),
                              const SizedBox(width: ShiftSpacing.small),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(
                                      'Attributes & payload',
                                      style: ShiftTypography.body.toTextStyle(
                                        color: palette.colors.ink,
                                        platform: palette.platform,
                                        weightOverride: FontWeight.w500,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      _payloadExpanded
                                          ? 'Tap to hide raw JSON'
                                          : '${payload.length} ${payload.length == 1 ? 'section' : 'sections'} · Tap to expand',
                                      style: ShiftTypography.caption
                                          .toTextStyle(
                                            color: palette.colors.muted,
                                            platform: palette.platform,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                _payloadExpanded
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                size: 22,
                                color: palette.colors.muted,
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (_payloadExpanded) ...<Widget>[
                        const ShiftHairlineDivider(),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            ShiftSpacing.side,
                            ShiftSpacing.small,
                            ShiftSpacing.side,
                            ShiftSpacing.medium,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton.icon(
                                  key: const ValueKey<String>(
                                    'event_detail_copy_json_button',
                                  ),
                                  onPressed: () => _copyToClipboard(
                                    payloadJson,
                                    'Copied JSON payload',
                                  ),
                                  icon: const Icon(
                                    Icons.copy_rounded,
                                    size: 16,
                                  ),
                                  label: const Text('Copy JSON'),
                                  style: TextButton.styleFrom(
                                    foregroundColor: palette.colors.brand,
                                    visualDensity: VisualDensity.compact,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                ),
                              ),
                              const SizedBox(height: ShiftSpacing.xsmall),
                              Container(
                                key: const ValueKey<String>(
                                  'event_detail_json_card',
                                ),
                                width: double.infinity,
                                padding: const EdgeInsets.all(
                                  ShiftSpacing.medium,
                                ),
                                decoration: BoxDecoration(
                                  color: palette.colors.subtle,
                                  borderRadius: BorderRadius.circular(
                                    ShiftRadii.surface,
                                  ),
                                  border: Border.all(
                                    color: palette.colors.line,
                                  ),
                                ),
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: SelectableText(
                                    payloadJson,
                                    style: ShiftTypography.caption
                                        .toTextStyle(
                                          color: palette.colors.ink,
                                          platform: palette.platform,
                                        )
                                        .copyWith(
                                          fontFamily: 'monospace',
                                          height: 1.45,
                                        ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
                if (widget.onViewAllEvents != null) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.large),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.side,
                    ),
                    child: OutlinedButton(
                      key: const ValueKey<String>(
                        'event_detail_view_all_button',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: palette.colors.ink,
                        side: BorderSide(color: palette.colors.outline),
                        shape: const StadiumBorder(),
                        minimumSize: Size(palette.minTapTarget, 44),
                      ),
                      onPressed: widget.onViewAllEvents,
                      child: const Text('View all events'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SeverityTone {
  const _SeverityTone({
    required this.label,
    required this.dot,
    required this.fg,
    required this.bg,
  });

  final String label;
  final Color dot;
  final Color fg;
  final Color bg;
}

class _MetaEntry {
  const _MetaEntry({required this.label, required this.value, this.copyValue});

  final String label;
  final String value;
  final String? copyValue;
}

class _MetadataRow extends StatelessWidget {
  const _MetadataRow({required this.entry, this.onCopy});

  final _MetaEntry entry;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final row = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 12,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 108,
            child: Text(
              entry.label,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          Expanded(
            child: Text(
              entry.value,
              style: ShiftTypography.body.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          if (onCopy != null) ...<Widget>[
            const SizedBox(width: ShiftSpacing.xsmall),
            Icon(Icons.copy_rounded, size: 15, color: palette.colors.muted),
          ],
        ],
      ),
    );
    if (onCopy == null) return row;
    return InkWell(
      onTap: onCopy,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: row,
    );
  }
}
