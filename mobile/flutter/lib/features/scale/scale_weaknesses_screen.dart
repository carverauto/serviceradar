import 'package:material_ui/material_ui.dart';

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

/// Enriched weakness assessment wrapping CNPG `VulnerabilityAssessment` with
/// exploit flag, package name, fixed version, and device name.
class ScaleWeaknessRecord {
  const ScaleWeaknessRecord({
    required this.assessment,
    this.exploitAvailable = false,
    this.packageName,
    this.fixedVersion,
    this.deviceName,
  });

  final VulnerabilityAssessment assessment;
  final bool exploitAvailable;
  final String? packageName;
  final String? fixedVersion;
  final String? deviceName;

  String get displayDevice => (deviceName?.trim().isNotEmpty == true)
      ? deviceName!.trim()
      : (assessment.deviceUid?.trim().isNotEmpty == true
            ? assessment.deviceUid!.trim()
            : 'Unknown device');

  String get displayPackage => (packageName?.trim().isNotEmpty == true)
      ? packageName!.trim()
      : 'Unknown package';

  String get displayFix {
    final fix = fixedVersion?.trim();
    if (fix == null || fix.isEmpty) return 'No fix listed';
    return 'Fix: $fix';
  }

  String get packageFixKey => '$displayPackage · $displayFix';

  String get normalizedSeverity =>
      assessment.severity?.trim().toLowerCase() ?? 'unknown';

  ScaleWeaknessTier get tier {
    if (assessment.kev) return ScaleWeaknessTier.kev;
    if (exploitAvailable) return ScaleWeaknessTier.exploitAvailable;
    if (normalizedSeverity == 'critical' || normalizedSeverity == 'high') {
      return ScaleWeaknessTier.criticalHigh;
    }
    return ScaleWeaknessTier.other;
  }
}

/// Scaled Weaknesses / Findings page (`in:endpoint_vulnerability_assessments`).
///
/// Key invariants:
/// - NO `"All"` tab.
/// - Distinct CVE count and distinct affected device count are reported
///   separately so duplicate CVE/device/package rows never inflate counts.
/// - KEV, exploit-available, and critical/high groups sorted worst-first.
/// - Package / fixed-version drill-in lets operators see fixes closing
///   multiple CVEs across multiple devices.
/// - When StarRocks exposure data is unavailable (`starRocksAvailable == false`),
///   shows a graceful StarRocks-required banner while keeping CNPG
///   vulnerability assessments fully usable.
class ScaleWeaknessesScreen extends StatefulWidget {
  const ScaleWeaknessesScreen({
    super.key,
    required this.assessments,
    this.starRocksAvailable = true,
    this.initialGroupBy = ScaleWeaknessGroupBy.cve,
    this.staleSince,
    this.offline = false,
  });

  final List<ScaleWeaknessRecord> assessments;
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

  static int _distinctCves(Iterable<ScaleWeaknessRecord> list) {
    return list
        .map((r) => r.assessment.cveId.trim().toUpperCase())
        .where((id) => id.isNotEmpty)
        .toSet()
        .length;
  }

  static int _distinctDevices(Iterable<ScaleWeaknessRecord> list) {
    return list
        .map((r) => r.assessment.deviceUid?.trim() ?? '')
        .where((uid) => uid.isNotEmpty)
        .toSet()
        .length;
  }

  ScaleWeaknessTier _worstTier(Iterable<ScaleWeaknessRecord> list) {
    var best = ScaleWeaknessTier.other;
    for (final item in list) {
      if (item.tier.priority > best.priority) best = item.tier;
    }
    return best;
  }

  Color _tierColor(ShiftPalette palette, ScaleWeaknessTier tier) {
    return switch (tier) {
      ScaleWeaknessTier.kev => palette.status.critical.fill,
      ScaleWeaknessTier.exploitAvailable => palette.status.critical.foreground,
      ScaleWeaknessTier.criticalHigh => palette.status.warning.fill,
      ScaleWeaknessTier.other => palette.colors.muted,
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final q = _query.trim().toLowerCase();
    final active = widget.assessments.where((r) {
      if (r.assessment.status.trim().toLowerCase() == 'resolved') return false;
      if (q.isEmpty) return true;
      final hay =
          '${r.assessment.cveId} ${r.assessment.title ?? ''} ${r.displayDevice} ${r.displayPackage} ${r.fixedVersion ?? ''}'
              .toLowerCase();
      return hay.contains(q);
    }).toList();

    final totalCves = _distinctCves(active);
    final totalDevices = _distinctDevices(active);
    final kevRecords = active
        .where((r) => r.tier == ScaleWeaknessTier.kev)
        .toList();
    final kevCves = _distinctCves(kevRecords);
    final missingDeviceCount = active
        .where(
          (r) =>
              r.assessment.deviceUid == null ||
              r.assessment.deviceUid!.trim().isEmpty,
        )
        .length;
    final missingFixCount = active
        .where((r) => r.fixedVersion == null || r.fixedVersion!.trim().isEmpty)
        .length;

    // Group active findings by KEV / exploit-available / critical-high / other.
    final byTier = <ScaleWeaknessTier, List<ScaleWeaknessRecord>>{};
    for (final r in active) {
      byTier.putIfAbsent(r.tier, () => <ScaleWeaknessRecord>[]).add(r);
    }
    final sortedTiers = byTier.keys.toList()
      ..sort((a, b) => b.priority.compareTo(a.priority));

    // Group by CVE or Package/Fix for ranked drill-in.
    final byKey = <String, List<ScaleWeaknessRecord>>{};
    for (final r in active) {
      final key = _groupBy == ScaleWeaknessGroupBy.cve
          ? r.assessment.cveId.trim().toUpperCase()
          : r.packageFixKey;
      if (key.isEmpty) continue;
      byKey.putIfAbsent(key, () => <ScaleWeaknessRecord>[]).add(r);
    }
    final sortedKeys = byKey.keys.toList()
      ..sort((a, b) {
        final tierCmp = _worstTier(byKey[b]!).priority
            .compareTo(_worstTier(byKey[a]!).priority);
        if (tierCmp != 0) return tierCmp;
        return _distinctDevices(byKey[b]!)
            .compareTo(_distinctDevices(byKey[a]!));
      });
    final maxAffected = sortedKeys.isEmpty
        ? 1
        : sortedKeys
              .map((k) => _distinctDevices(byKey[k]!))
              .fold<int>(1, (a, b) => a > b ? a : b);

    final unknowns = <String>[
      if (missingDeviceCount > 0)
        '${formatScaleCount(missingDeviceCount)} findings lack a device ID',
      if (missingFixCount > 0)
        '${formatScaleCount(missingFixCount)} findings have no fixed version listed',
    ];

    final headline =
        '${formatScaleCount(totalCves)} ${totalCves == 1 ? 'CVE' : 'CVEs'} on ${formatScaleCount(totalDevices)} ${totalDevices == 1 ? 'device' : 'devices'}';

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search a CVE, package or device',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          if (!widget.starRocksAvailable) const _StarRocksExposureBanner(),
          Expanded(
            child: active.isEmpty
                ? const ShiftEmptyView(
                    title: 'No active weaknesses',
                    message: 'Confirmed vulnerability assessments appear grouped by CVE and fix.',
                  )
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        detail: kevCves > 0
                            ? '${formatScaleCount(kevCves)} known exploited (KEV) · ${formatScaleCount(active.length)} total assessment rows'
                            : '${formatScaleCount(active.length)} total assessment rows',
                        unknownsNotes: unknowns,
                        accentColor: kevCves > 0
                            ? palette.status.critical.foreground
                            : null,
                      ),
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
                                  '${formatScaleCount(_distinctDevices(byTier[sortedTiers[i]]!))} devices affected',
                              value:
                                  '${formatScaleCount(_distinctCves(byTier[sortedTiers[i]]!))} CVEs',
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
                      const ShiftSectionHeader(title: 'Grouped weaknesses'),
                      ScaleFilterBar<ScaleWeaknessGroupBy>(
                        options: ScaleWeaknessGroupBy.values,
                        selected: _groupBy,
                        labelOf: (g) => g.label,
                        onSelected: (g) => setState(() => _groupBy = g),
                      ),
                      ScaleSectionSurface(
                        children: <Widget>[
                          for (
                            var i = 0;
                            i < sortedKeys.length;
                            i++
                          ) ...<Widget>[
                            if (i > 0) const ShiftHairlineDivider(),
                            _buildWeaknessGroup(
                              palette,
                              sortedKeys[i],
                              byKey[sortedKeys[i]]!,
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
    String key,
    List<ScaleWeaknessRecord> items,
    int maxAffected,
  ) {
    final affectedDevices = _distinctDevices(items);
    final distinctCves = _distinctCves(items);
    final worstTier = _worstTier(items);
    final subtitle = _groupBy == ScaleWeaknessGroupBy.cve
        ? '${worstTier.label} · ${items.first.packageFixKey}'
        : '${formatScaleCount(distinctCves)} ${distinctCves == 1 ? 'CVE' : 'CVEs'} · ${worstTier.label}';

    return ExpandableScaleGroup<ScaleWeaknessRecord>(
      title: key,
      subtitle: subtitle,
      totalCount: affectedDevices,
      countLabel:
          '${formatScaleCount(affectedDevices)} ${affectedDevices == 1 ? 'device' : 'devices'}',
      fraction: affectedDevices / maxAffected,
      barColor: _tierColor(palette, worstTier),
      members: items
          .map(
            (w) => ScaleGroupMember<ScaleWeaknessRecord>(
              id: '${w.assessment.cveId}:${w.assessment.deviceUid}:${w.displayPackage}',
              item: w,
              searchText:
                  '${w.assessment.cveId} ${w.displayDevice} ${w.displayPackage} ${w.fixedVersion ?? ''} ${w.assessment.title ?? ''}',
            ),
          )
          .toList(),
      memberBuilder: (ctx, item) => ShiftRow(
        title: _groupBy == ScaleWeaknessGroupBy.cve
            ? item.displayDevice
            : '${item.assessment.cveId} · ${item.displayDevice}',
        subtitle: '${item.displayPackage} · ${item.displayFix}',
        value: item.assessment.kev ? 'KEV' : item.normalizedSeverity,
        trailing: ShiftTrailing.none,
      ),
      subGroupAxisLabel: _groupBy == ScaleWeaknessGroupBy.cve
          ? 'package'
          : 'CVE',
      subGroupKeyOf: (w) => _groupBy == ScaleWeaknessGroupBy.cve
          ? w.packageFixKey
          : w.assessment.cveId,
      searchHint: 'Search CVE, package, or device',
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
