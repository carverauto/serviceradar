import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_shared.dart';

/// Priority grouping for weaknesses (`in:endpoint_vulnerability_assessments`).
/// Intentionally has NO `"All"` tab.
enum ScaleWeaknessGroupBy {
  cve('By CVE'),
  packageFix('By package fix');

  const ScaleWeaknessGroupBy(this.label);
  final String label;
}

/// Risk tier for grouping vulnerability assessments.
enum ScaleWeaknessTier {
  kev('Known exploited (KEV)', 4),
  exploitAvailable('Exploit available', 3),
  criticalHigh('Critical & High', 2),
  other('Medium & Low', 1);

  const ScaleWeaknessTier(this.label, this.priority);
  final String label;
  final int priority;
}

ScaleWeaknessTier scaleWeaknessTierOf({
  required bool kev,
  required bool exploitAvailable,
  String? severity,
}) {
  if (kev) return ScaleWeaknessTier.kev;
  if (exploitAvailable) return ScaleWeaknessTier.exploitAvailable;
  final normalized = severity?.trim().toLowerCase();
  if (normalized == 'critical' || normalized == 'high') {
    return ScaleWeaknessTier.criticalHigh;
  }
  return ScaleWeaknessTier.other;
}

String _packageFixLabel(String? packageName, String? fixedVersion) {
  final pkg = packageName?.trim();
  final fix = fixedVersion?.trim();
  final pkgLabel = pkg == null || pkg.isEmpty ? 'Unknown package' : pkg;
  final fixLabel = fix == null || fix.isEmpty ? 'No fix listed' : 'Fix: $fix';
  return '$pkgLabel · $fixLabel';
}

/// Enriched weakness assessment wrapping CNPG `VulnerabilityAssessment` with
/// exploit flag, package name and fixed version. Used when an older server
/// cannot compute grouped distinct counts.
class ScaleWeaknessRecord {
  const ScaleWeaknessRecord({
    required this.assessment,
    this.exploitAvailable = false,
    this.packageName,
    this.fixedVersion,
  });

  factory ScaleWeaknessRecord.fromJson(Map<String, Object?> json) {
    return ScaleWeaknessRecord(
      assessment: VulnerabilityAssessment.fromJson(json),
      exploitAvailable: asBool(json['exploit_available']) ?? false,
      packageName: asString(json['package_name']),
      fixedVersion: asString(json['fixed_version']),
    );
  }

  final VulnerabilityAssessment assessment;
  final bool exploitAvailable;
  final String? packageName;
  final String? fixedVersion;

  String get packageFixKey => _packageFixLabel(packageName, fixedVersion);

  ScaleWeaknessTier get tier => scaleWeaknessTierOf(
    kev: assessment.kev,
    exploitAvailable: exploitAvailable,
    severity: assessment.severity,
  );
}

/// One CVE or package/fixed-version group with distinct CVE and device
/// counts.
class ScaleWeaknessGroup {
  const ScaleWeaknessGroup({
    required this.title,
    required this.rows,
    required this.cves,
    required this.devices,
    this.tier,
  });

  final String title;
  final int rows;
  final int cves;
  final int devices;

  /// Worst tier in the group; `null` when the server does not report it.
  final ScaleWeaknessTier? tier;
}

/// Server-side (or, for older servers, client-side) distinct weakness counts.
class ScaleWeaknessSummary {
  const ScaleWeaknessSummary({
    required this.rows,
    required this.cves,
    required this.devices,
    this.kevCves = 0,
    this.missingDeviceRows = 0,
    this.missingFixRows = 0,
    this.byCve = const <ScaleWeaknessGroup>[],
    this.byPackageFix = const <ScaleWeaknessGroup>[],
  });

  /// Builds the summary from grouped `in:endpoint_vulnerability_assessments`
  /// stats rows:
  /// - [totals]: `count() as rows, count(distinct cve_id) as cves,
  ///   count(distinct device_uid) as devices`
  /// - [kevTotals]: the same aggregates filtered by `kev:true`
  /// - [cveRows]: `count(distinct device_uid) as devices, count() as rows
  ///   by cve_id,severity,kev,exploit_available`
  /// - [packageRows]: `count(distinct device_uid) as devices,
  ///   count(distinct cve_id) as cves, count() as rows
  ///   by package_name,fixed_version`
  factory ScaleWeaknessSummary.fromStats({
    required Map<String, Object?> totals,
    Map<String, Object?>? kevTotals,
    required List<Map<String, Object?>> cveRows,
    required List<Map<String, Object?>> packageRows,
  }) {
    final cveGroups = <String, ScaleWeaknessGroup>{};
    for (final row in cveRows) {
      final cve = asString(row['cve_id'])?.trim().toUpperCase() ?? '';
      if (cve.isEmpty) continue;
      final tier = scaleWeaknessTierOf(
        kev: asBool(row['kev']) ?? false,
        exploitAvailable: asBool(row['exploit_available']) ?? false,
        severity: asString(row['severity']),
      );
      final rows = asInt(row['rows']) ?? 0;
      final devices = asInt(row['devices']) ?? 0;
      final existing = cveGroups[cve];
      cveGroups[cve] = existing == null
          ? ScaleWeaknessGroup(
              title: cve,
              rows: rows,
              cves: 1,
              devices: devices,
              tier: tier,
            )
          : ScaleWeaknessGroup(
              title: cve,
              rows: existing.rows + rows,
              cves: 1,
              devices: existing.devices > devices ? existing.devices : devices,
              tier: existing.tier!.priority >= tier.priority
                  ? existing.tier
                  : tier,
            );
    }
    var missingFixRows = 0;
    final packageGroups = <ScaleWeaknessGroup>[];
    for (final row in packageRows) {
      final fixed = asString(row['fixed_version']);
      final rows = asInt(row['rows']) ?? 0;
      if (fixed == null || fixed.trim().isEmpty) missingFixRows += rows;
      packageGroups.add(
        ScaleWeaknessGroup(
          title: _packageFixLabel(asString(row['package_name']), fixed),
          rows: rows,
          cves: asInt(row['cves']) ?? 0,
          devices: asInt(row['devices']) ?? 0,
        ),
      );
    }
    return ScaleWeaknessSummary(
      rows: asInt(totals['rows']) ?? 0,
      cves: asInt(totals['cves']) ?? 0,
      devices: asInt(totals['devices']) ?? 0,
      kevCves: kevTotals == null ? 0 : asInt(kevTotals['cves']) ?? 0,
      missingFixRows: missingFixRows,
      byCve: cveGroups.values.toList(),
      byPackageFix: packageGroups,
    );
  }

  /// Computes the same distinct counts client-side from raw assessment rows.
  factory ScaleWeaknessSummary.fromRecords(List<ScaleWeaknessRecord> records) {
    final active = records
        .where((r) => r.assessment.status.trim().toLowerCase() != 'resolved')
        .toList();

    String cveOf(ScaleWeaknessRecord r) =>
        r.assessment.cveId.trim().toUpperCase();
    String deviceOf(ScaleWeaknessRecord r) =>
        r.assessment.deviceUid?.trim() ?? '';

    List<ScaleWeaknessGroup> groupBy(
      String Function(ScaleWeaknessRecord) keyOf,
    ) {
      final grouped = <String, List<ScaleWeaknessRecord>>{};
      for (final r in active) {
        final key = keyOf(r);
        if (key.isEmpty) continue;
        grouped.putIfAbsent(key, () => <ScaleWeaknessRecord>[]).add(r);
      }
      return grouped.entries.map((e) {
        var tier = ScaleWeaknessTier.other;
        for (final r in e.value) {
          if (r.tier.priority > tier.priority) tier = r.tier;
        }
        return ScaleWeaknessGroup(
          title: e.key,
          rows: e.value.length,
          cves: e.value.map(cveOf).where((c) => c.isNotEmpty).toSet().length,
          devices: e.value
              .map(deviceOf)
              .where((d) => d.isNotEmpty)
              .toSet()
              .length,
          tier: tier,
        );
      }).toList();
    }

    return ScaleWeaknessSummary(
      rows: active.length,
      cves: active.map(cveOf).where((c) => c.isNotEmpty).toSet().length,
      devices: active.map(deviceOf).where((d) => d.isNotEmpty).toSet().length,
      kevCves: active
          .where((r) => r.assessment.kev)
          .map(cveOf)
          .where((c) => c.isNotEmpty)
          .toSet()
          .length,
      missingDeviceRows: active.where((r) => deviceOf(r).isEmpty).length,
      missingFixRows: active
          .where(
            (r) => r.fixedVersion == null || r.fixedVersion!.trim().isEmpty,
          )
          .length,
      byCve: groupBy(cveOf),
      byPackageFix: groupBy((r) => r.packageFixKey),
    );
  }

  final int rows;
  final int cves;
  final int devices;
  final int kevCves;
  final int missingDeviceRows;
  final int missingFixRows;
  final List<ScaleWeaknessGroup> byCve;
  final List<ScaleWeaknessGroup> byPackageFix;
}

/// Scaled Weaknesses / Findings page (`in:endpoint_vulnerability_assessments`).
///
/// Key invariants:
/// - NO `"All"` tab.
/// - Distinct CVE count and distinct affected device count are reported
///   separately so duplicate CVE/device/package rows never inflate counts.
/// - KEV, exploit-available, and critical/high groups sorted worst-first.
/// - Package / fixed-version groups show fixes closing multiple CVEs across
///   multiple devices.
/// - When StarRocks exposure data is unavailable (`starRocksAvailable == false`),
///   shows a graceful StarRocks-required banner while keeping CNPG
///   vulnerability assessments fully usable.
class ScaleWeaknessesScreen extends StatefulWidget {
  const ScaleWeaknessesScreen({
    super.key,
    required this.summary,
    this.starRocksAvailable = true,
    this.initialGroupBy = ScaleWeaknessGroupBy.cve,
    this.staleSince,
    this.offline = false,
  });

  final ScaleWeaknessSummary summary;
  final bool starRocksAvailable;
  final ScaleWeaknessGroupBy initialGroupBy;
  final DateTime? staleSince;
  final bool offline;

  @override
  State<ScaleWeaknessesScreen> createState() => _ScaleWeaknessesScreenState();
}

class _ScaleWeaknessesScreenState extends State<ScaleWeaknessesScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleWeaknessGroupBy _groupBy;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _groupBy = widget.initialGroupBy;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Color _tierColor(ShiftPalette palette, ScaleWeaknessTier? tier) {
    return switch (tier) {
      ScaleWeaknessTier.kev => palette.status.critical.fill,
      ScaleWeaknessTier.exploitAvailable => palette.status.critical.foreground,
      ScaleWeaknessTier.criticalHigh => palette.status.warning.fill,
      ScaleWeaknessTier.other || null => palette.colors.muted,
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final summary = widget.summary;
    final q = _query.trim().toLowerCase();

    final tierCves = <ScaleWeaknessTier, int>{};
    final tierRows = <ScaleWeaknessTier, int>{};
    for (final group in summary.byCve) {
      final tier = group.tier ?? ScaleWeaknessTier.other;
      tierCves[tier] = (tierCves[tier] ?? 0) + 1;
      tierRows[tier] = (tierRows[tier] ?? 0) + group.rows;
    }
    final sortedTiers = tierCves.keys.toList()
      ..sort((a, b) => b.priority.compareTo(a.priority));

    final groups =
        (_groupBy == ScaleWeaknessGroupBy.cve
                ? summary.byCve
                : summary.byPackageFix)
            .where((g) => q.isEmpty || g.title.toLowerCase().contains(q))
            .toList()
          ..sort((a, b) {
            final tierCmp = (b.tier?.priority ?? 0).compareTo(
              a.tier?.priority ?? 0,
            );
            if (tierCmp != 0) return tierCmp;
            return b.devices.compareTo(a.devices);
          });
    final maxAffected = groups.fold<int>(
      1,
      (m, g) => g.devices > m ? g.devices : m,
    );

    final unknowns = <String>[
      if (summary.missingDeviceRows > 0)
        '${formatScaleCount(summary.missingDeviceRows)} findings lack a device ID',
      if (summary.missingFixRows > 0)
        '${formatScaleCount(summary.missingFixRows)} findings have no fixed version listed',
    ];

    final headline =
        '${formatScaleCount(summary.cves)} ${summary.cves == 1 ? 'CVE' : 'CVEs'} on ${formatScaleCount(summary.devices)} ${summary.devices == 1 ? 'device' : 'devices'}';

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search a CVE or package',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          if (!widget.starRocksAvailable) const _StarRocksExposureBanner(),
          Expanded(
            child: summary.rows == 0
                ? const ShiftEmptyView(
                    title: 'No active weaknesses',
                    message: 'Confirmed vulnerability assessments appear grouped by CVE and fix.',
                  )
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        detail: summary.kevCves > 0
                            ? '${formatScaleCount(summary.kevCves)} known exploited (KEV) · ${formatScaleCount(summary.rows)} total assessment rows'
                            : '${formatScaleCount(summary.rows)} total assessment rows',
                        unknownsNotes: unknowns,
                        accentColor: summary.kevCves > 0
                            ? palette.status.critical.foreground
                            : null,
                      ),
                      if (sortedTiers.isNotEmpty) ...<Widget>[
                        const ShiftSectionHeader(title: 'Priority tiers'),
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (
                              var i = 0;
                              i < sortedTiers.length;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              ScaleSummaryRow(
                                title: sortedTiers[i].label,
                                subtitle:
                                    '${formatScaleCount(tierRows[sortedTiers[i]] ?? 0)} assessment rows',
                                value:
                                    '${formatScaleCount(tierCves[sortedTiers[i]] ?? 0)} CVEs',
                                leading: Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _tierColor(palette, sortedTiers[i]),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                      const ShiftSectionHeader(title: 'Grouped weaknesses'),
                      ScaleFilterBar<ScaleWeaknessGroupBy>(
                        options: ScaleWeaknessGroupBy.values,
                        selected: _groupBy,
                        labelOf: (g) => g.label,
                        onSelected: (g) => setState(() => _groupBy = g),
                      ),
                      if (groups.isEmpty && q.isNotEmpty)
                        ScaleNoMatchesView(query: _query)
                      else
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (var i = 0; i < groups.length; i++) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _buildWeaknessGroup(
                                palette,
                                groups[i],
                                maxAffected,
                              ),
                            ],
                          ],
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeaknessGroup(
    ShiftPalette palette,
    ScaleWeaknessGroup group,
    int maxAffected,
  ) {
    final subtitleParts = <String>[
      if (_groupBy == ScaleWeaknessGroupBy.packageFix)
        '${formatScaleCount(group.cves)} ${group.cves == 1 ? 'CVE' : 'CVEs'}',
      if (group.tier != null) group.tier!.label,
      '${formatScaleCount(group.rows)} rows',
    ];
    return ScaleMetricBarRow(
      label: group.title,
      subtitle: subtitleParts.join(' · '),
      value: group.devices.toDouble(),
      maxValue: maxAffected.toDouble(),
      formattedValue:
          '${formatScaleCount(group.devices)} ${group.devices == 1 ? 'device' : 'devices'}',
      barColor: _tierColor(palette, group.tier),
    );
  }
}

class _StarRocksExposureBanner extends StatelessWidget {
  const _StarRocksExposureBanner();

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey<String>('scale_weaknesses_starrocks_banner'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: ShiftSpacing.small,
        ),
        decoration: BoxDecoration(
          color: palette.colors.subtle,
          border: Border(
            bottom: BorderSide(color: palette.colors.line, width: 1),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.info_outline_rounded,
              size: 16,
              color: palette.colors.muted,
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Text(
                'Exposure intelligence requires StarRocks on this server. Vulnerability assessments below remain available.',
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
