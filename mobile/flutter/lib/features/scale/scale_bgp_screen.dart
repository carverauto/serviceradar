import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_shared.dart';

/// Grouping axis for the scaled BGP peers page.
enum ScaleBgpGroupBy {
  state('State'),
  router('Router'),
  asn('ASN');

  const ScaleBgpGroupBy(this.label);
  final String label;
}

/// Effective display state for a BGP peer session after checking `confidence`
/// BEFORE `state`.
enum ScaleBgpEffectiveState {
  unknown('Unknown', 2),
  down('Down', 3),
  up('Up', 1);

  const ScaleBgpEffectiveState(this.label, this.sortPriority);
  final String label;
  final int sortPriority;
}

/// Evaluates `confidence` STRICTLY BEFORE `state` / `eventType`.
///
/// Any session whose `confidence` is `unknown`, `low`, `unverified`,
/// `uncertain`, or `stale` returns [ScaleBgpEffectiveState.unknown] even when
/// a stale `state` still reads `up` / `established` / `peer_up` or `down`.
ScaleBgpEffectiveState classifyBgpPeerSession(BgpPeerSession session) {
  final conf = session.confidence?.trim().toLowerCase();
  if (conf == 'unknown' ||
      conf == 'low' ||
      conf == 'unverified' ||
      conf == 'uncertain' ||
      conf == 'stale') {
    return ScaleBgpEffectiveState.unknown;
  }
  final normalizedState = (session.state ?? session.eventType)
      ?.trim()
      .toLowerCase();
  if (normalizedState == 'peer_down' ||
      normalizedState == 'down' ||
      normalizedState == 'idle') {
    return ScaleBgpEffectiveState.down;
  }
  if (normalizedState == 'peer_up' ||
      normalizedState == 'up' ||
      normalizedState == 'established') {
    return ScaleBgpEffectiveState.up;
  }
  return ScaleBgpEffectiveState.unknown;
}

/// Enriched BGP peer session row matching `platform.bmp_peer_sessions` plus
/// event-derived flap counts.
class ScaleBgpPeer {
  const ScaleBgpPeer({
    required this.session,
    this.routerName,
    this.asnName,
    this.flapCount = 0,
    this.unknownOrDownSince,
    this.routerSilent = false,
  });

  final BgpPeerSession session;
  final String? routerName;
  final String? asnName;
  final int flapCount;
  final DateTime? unknownOrDownSince;
  final bool routerSilent;

  /// Builds peers from `in:bmp_peer_sessions` rows, attaching `flaps` counts
  /// from grouped `in:bmp_events` stats keyed by `router_ip` + `peer_ip`.
  static List<ScaleBgpPeer> fromSessionRows(
    List<Map<String, Object?>> sessionRows,
    List<Map<String, Object?>> flapRows,
  ) {
    final flaps = <String, int>{};
    for (final row in flapRows) {
      final key = _peerKey(
        asString(row['router_ip']),
        asString(row['peer_ip']),
      );
      flaps[key] = (flaps[key] ?? 0) + (asInt(row['flaps']) ?? 0);
    }
    return sessionRows.map((row) {
      final session = BgpPeerSession.fromJson(row);
      return ScaleBgpPeer(
        session: session,
        flapCount: flaps[_peerKey(session.routerIp, session.peerIp)] ?? 0,
        unknownOrDownSince: asDateTime(row['unknown_or_down_since']),
      );
    }).toList();
  }

  /// Builds peers from raw `in:bmp_events` rows (older servers without
  /// `bmp_peer_sessions`): the newest event per peer becomes its session and
  /// `peer_down` events count as flaps.
  static List<ScaleBgpPeer> fromEventRows(List<Map<String, Object?>> rows) {
    final latest = <String, BgpPeerSession>{};
    final flaps = <String, int>{};
    for (final row in rows) {
      final session = BgpPeerSession.fromJson(row);
      if (session.peerIp.trim().isEmpty) continue;
      final key = _peerKey(session.routerIp, session.peerIp);
      if (session.eventType?.trim().toLowerCase() == 'peer_down') {
        flaps[key] = (flaps[key] ?? 0) + 1;
      }
      final existing = latest[key];
      final existingAt = existing?.lastChangedAt;
      final at = session.lastChangedAt;
      if (existing == null ||
          (at != null && (existingAt == null || at.isAfter(existingAt)))) {
        latest[key] = session;
      }
    }
    return latest.entries
        .map(
          (e) => ScaleBgpPeer(session: e.value, flapCount: flaps[e.key] ?? 0),
        )
        .toList();
  }

  static String _peerKey(String? routerIp, String? peerIp) =>
      '${routerIp?.trim() ?? ''}|${peerIp?.trim() ?? ''}';

  /// Evaluates `confidence` before `state`.
  ScaleBgpEffectiveState get effectiveState => classifyBgpPeerSession(session);

  bool get isConfidenceUnknown {
    final conf = session.confidence?.trim().toLowerCase();
    return conf == 'unknown' ||
        conf == 'low' ||
        conf == 'unverified' ||
        conf == 'uncertain' ||
        conf == 'stale';
  }

  String get displayRouter => (routerName?.trim().isNotEmpty == true)
      ? routerName!.trim()
      : (session.routerIp.trim().isNotEmpty
            ? session.routerIp.trim()
            : 'Unknown router');

  String get displayAsn {
    final asn = session.peerAsn;
    if (asn == null) return 'Unknown ASN';
    if (asnName?.trim().isNotEmpty == true) {
      return 'AS$asn · ${asnName!.trim()}';
    }
    return 'AS$asn';
  }

  String get statusLabel {
    switch (effectiveState) {
      case ScaleBgpEffectiveState.unknown:
        if (routerSilent || isConfidenceUnknown) {
          return 'Unknown · silent router';
        }
        return 'Unknown';
      case ScaleBgpEffectiveState.down:
        return 'Down';
      case ScaleBgpEffectiveState.up:
        return 'Up';
    }
  }
}

/// Scaled BGP peers page (`in:bmp_peer_sessions` + flap counts).
///
/// Key invariants:
/// - Always evaluates `confidence` before `state`: `confidence == 'unknown'`
///   renders as Unknown / Silent router (grey), NEVER green Up or false Down.
/// - Grouped by router, ASN, or state with flap counts.
/// - Notes that sessions down or unknown for 7 days leave the list.
class ScaleBgpScreen extends StatefulWidget {
  const ScaleBgpScreen({
    super.key,
    required this.peers,
    this.now,
    this.initialGroupBy = ScaleBgpGroupBy.state,
    this.staleSince,
    this.offline = false,
    this.onPeerTap,
  });

  final List<ScaleBgpPeer> peers;
  final DateTime? now;
  final ScaleBgpGroupBy initialGroupBy;
  final DateTime? staleSince;
  final bool offline;
  final ValueChanged<ScaleBgpPeer>? onPeerTap;

  @override
  State<ScaleBgpScreen> createState() => _ScaleBgpScreenState();
}

class _ScaleBgpScreenState extends State<ScaleBgpScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleBgpGroupBy _groupBy;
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

  List<ScaleBgpPeer> get _filteredPeers {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.peers;
    return widget.peers.where((p) {
      final hay =
          '${p.session.peerIp} ${p.session.routerIp} ${p.displayRouter} ${p.displayAsn} ${p.statusLabel}'
              .toLowerCase();
      return hay.contains(q);
    }).toList();
  }

  DateTime get _now => (widget.now ?? DateTime.now()).toUtc();

  String _groupKey(ScaleBgpPeer peer, ScaleBgpGroupBy axis) {
    return switch (axis) {
      ScaleBgpGroupBy.state => peer.effectiveState.label,
      ScaleBgpGroupBy.router => peer.displayRouter,
      ScaleBgpGroupBy.asn => peer.displayAsn,
    };
  }

  String _secondaryKey(ScaleBgpPeer peer) {
    return switch (_groupBy) {
      ScaleBgpGroupBy.state => peer.displayRouter,
      ScaleBgpGroupBy.router => peer.effectiveState.label,
      ScaleBgpGroupBy.asn => peer.displayRouter,
    };
  }

  String _secondaryAxisLabel() {
    return switch (_groupBy) {
      ScaleBgpGroupBy.state => 'router',
      ScaleBgpGroupBy.router => 'state',
      ScaleBgpGroupBy.asn => 'router',
    };
  }

  ScaleBgpEffectiveState _worstState(List<ScaleBgpPeer> list) {
    var worst = ScaleBgpEffectiveState.up;
    for (final peer in list) {
      if (peer.effectiveState.sortPriority > worst.sortPriority) {
        worst = peer.effectiveState;
      }
    }
    return worst;
  }

  Color _stateColor(ShiftPalette palette, ScaleBgpEffectiveState state) {
    return switch (state) {
      ScaleBgpEffectiveState.down => palette.status.critical.fill,
      ScaleBgpEffectiveState.unknown => palette.status.unknown.fill,
      ScaleBgpEffectiveState.up => palette.status.ok.fill,
    };
  }

  Color _stateTextColor(ShiftPalette palette, ScaleBgpEffectiveState state) {
    return switch (state) {
      ScaleBgpEffectiveState.down => palette.status.critical.foreground,
      ScaleBgpEffectiveState.unknown => palette.status.unknown.foreground,
      ScaleBgpEffectiveState.up => palette.status.ok.foreground,
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final peers = _filteredPeers;
    final downPeers = peers
        .where((p) => p.effectiveState == ScaleBgpEffectiveState.down)
        .toList();
    final unknownPeers = peers
        .where((p) => p.effectiveState == ScaleBgpEffectiveState.unknown)
        .toList();
    final upPeers = peers
        .where((p) => p.effectiveState == ScaleBgpEffectiveState.up)
        .toList();
    final silentRouters = unknownPeers.map((p) => p.displayRouter).toSet();
    final flappingPeers = peers.where((p) => p.flapCount > 0).toList()
      ..sort((a, b) => b.flapCount.compareTo(a.flapCount));

    final grouped = <String, List<ScaleBgpPeer>>{};
    for (final peer in peers) {
      final key = _groupKey(peer, _groupBy);
      grouped.putIfAbsent(key, () => <ScaleBgpPeer>[]).add(peer);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) {
        final worstCmp = _worstState(grouped[b]!).sortPriority
            .compareTo(_worstState(grouped[a]!).sortPriority);
        if (worstCmp != 0) return worstCmp;
        return grouped[b]!.length.compareTo(grouped[a]!.length);
      });
    final maxCount = scaleMaxGroupCount(grouped.values);

    final unknowns = <String>[
      if (unknownPeers.isNotEmpty)
        '${formatScaleCount(unknownPeers.length)} peers on ${formatScaleCount(silentRouters.length)} silent ${silentRouters.length == 1 ? 'router' : 'routers'} are unknown (last state kept, never shown as up)',
      'Sessions down or unknown for 7 days leave this list',
    ];

    final headline = downPeers.isNotEmpty
        ? '${formatScaleCount(downPeers.length)} BGP ${downPeers.length == 1 ? 'peer is' : 'peers are'} down'
        : unknownPeers.isNotEmpty
        ? 'No confirmed BGP peers down · ${formatScaleCount(unknownPeers.length)} unknown'
        : 'All ${formatScaleCount(upPeers.length)} BGP peers are up';

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search a peer, AS or router',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          Expanded(
            child: peers.isEmpty
                ? (_query.trim().isNotEmpty
                      ? ScaleNoMatchesView(query: _query)
                      : const ShiftEmptyView(
                          title: 'No BGP sessions reported',
                          message:
                              'Sessions appear once routers send BMP updates.',
                        ))
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        detail:
                            '${formatScaleCount(upPeers.length)} up · ${formatScaleCount(downPeers.length)} down · ${formatScaleCount(unknownPeers.length)} unknown',
                        unknownsNotes: unknowns,
                        accentColor: downPeers.isNotEmpty
                            ? palette.status.critical.foreground
                            : null,
                      ),
                      if (flappingPeers.isNotEmpty) ...<Widget>[
                        const ShiftSectionHeader(title: 'Flapping peers'),
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (
                              var i = 0;
                              i < flappingPeers.length && i < 5;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _buildPeerRow(palette, flappingPeers[i]),
                            ],
                          ],
                        ),
                      ],
                      const ShiftSectionHeader(title: 'Peer groups'),
                      ScaleFilterBar<ScaleBgpGroupBy>(
                        options: ScaleBgpGroupBy.values,
                        selected: _groupBy,
                        labelOf: (axis) => axis.label,
                        onSelected: (axis) => setState(() => _groupBy = axis),
                      ),
                      ScaleSectionSurface(
                        children: <Widget>[
                          for (
                            var i = 0;
                            i < sortedKeys.length;
                            i++
                          ) ...<Widget>[
                            if (i > 0) const ShiftHairlineDivider(),
                            ExpandableScaleGroup<ScaleBgpPeer>(
                              title: sortedKeys[i],
                              subtitle: _groupSubtitle(grouped[sortedKeys[i]]!),
                              totalCount: grouped[sortedKeys[i]]!.length,
                              fraction:
                                  grouped[sortedKeys[i]]!.length / maxCount,
                              barColor: _stateColor(
                                palette,
                                _worstState(grouped[sortedKeys[i]]!),
                              ),
                              members: grouped[sortedKeys[i]]!
                                  .map(
                                    (p) => ScaleGroupMember<ScaleBgpPeer>(
                                      id: '${p.session.routerIp}:${p.session.peerIp}',
                                      item: p,
                                      searchText:
                                          '${p.session.peerIp} ${p.displayRouter} ${p.displayAsn} ${p.statusLabel}',
                                    ),
                                  )
                                  .toList(),
                              memberBuilder: (ctx, item) =>
                                  _buildPeerRow(palette, item),
                              subGroupAxisLabel: _secondaryAxisLabel(),
                              subGroupKeyOf: _secondaryKey,
                              searchHint: 'Search peers in ${sortedKeys[i]}',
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

  String _groupSubtitle(List<ScaleBgpPeer> list) {
    final flaps = list.fold<int>(0, (sum, p) => sum + p.flapCount);
    final unknownCount = list
        .where((p) => p.effectiveState == ScaleBgpEffectiveState.unknown)
        .length;
    final parts = <String>[
      if (unknownCount > 0) '$unknownCount unknown',
      if (flaps > 0) '${formatScaleCount(flaps)} flaps',
    ];
    return parts.join(' · ');
  }

  Widget _buildPeerRow(ShiftPalette palette, ScaleBgpPeer peer) {
    final state = peer.effectiveState;
    final since = peer.unknownOrDownSince ?? peer.session.lastChangedAt;
    final age = formatScaleAge(since, _now);
    final subtitleParts = <String>[
      peer.displayRouter,
      peer.displayAsn,
      if (peer.flapCount > 0) 'Dropped ${formatScaleCount(peer.flapCount)}×',
      if (age.isNotEmpty) age,
    ];

    return ShiftRow(
      key: ValueKey<String>(
        'scale_bgp_peer_${peer.session.routerIp}_${peer.session.peerIp}',
      ),
      title: peer.session.peerIp,
      subtitle: subtitleParts.join(' · '),
      value: peer.statusLabel,
      leading: Container(
        key: ValueKey<String>(
          'scale_bgp_dot_${peer.session.peerIp}_${state.name}',
        ),
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: _stateColor(palette, state),
        ),
      ),
      trailing: widget.onPeerTap != null
          ? ShiftTrailing.chevron
          : ShiftTrailing.none,
      onTap: widget.onPeerTap != null ? () => widget.onPeerTap!(peer) : null,
      semanticsLabel:
          '${peer.session.peerIp}, ${peer.statusLabel}, ${_stateTextColor(palette, state) == palette.status.ok.foreground ? 'confirmed up' : 'not confirmed up'}',
    );
  }
}
