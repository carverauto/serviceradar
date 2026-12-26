import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../core/models/dashboard.dart';
import '../../core/network/api_auth.dart';
import '../../core/network/serviceradar_api.dart';
import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';
import 'question_builder_sheet.dart';
import 'question_results_screen.dart';
import 'traffic_screen.dart';

/// Explore landing screen — **Traffic stands FIRST** (owner decision A5).
///
/// Matches the Shift mockup: borderless condensed header with history button,
/// pill search field, full-bleed Traffic stacked area preview, horizontal
/// Dashboards preview carousel, Your questions, and hairline topic sections.
/// Never includes a flat "Ports of all devices" entry.
class ExploreScreen extends StatefulWidget {
  const ExploreScreen({
    super.key,
    this.bootstrap,
    this.flowsStarRocksAvailable,
    this.trafficDataSource,
    this.questionDataSource,
    this.savedQuestions,
    this.api,
    this.baseUri,
    this.auth,
    this.clock,
    this.onOpenTraffic,
    this.onOpenDashboards,
    this.onOpenDashboard,
    this.onOpenScalePage,
    this.onOpenQuestion,
    this.onShareStarRocksGuide,
  });

  final BootstrapInfo? bootstrap;

  /// Explicit override for whether flow recording (StarRocks) is available.
  /// When `null`, checks [bootstrap] `flows` feature status.
  final bool? flowsStarRocksAvailable;
  final TrafficDataSource? trafficDataSource;
  final QuestionResultsDataSource? questionDataSource;
  final SavedQuestionsController? savedQuestions;
  final ServiceRadarApi? api;
  final Uri? baseUri;
  final ApiAuth? auth;
  final DateTime Function()? clock;

  final VoidCallback? onOpenTraffic;
  final VoidCallback? onOpenDashboards;
  final ValueChanged<DashboardSummary>? onOpenDashboard;
  final ValueChanged<ExploreScaleTopic>? onOpenScalePage;
  final ValueChanged<SentenceQuestion>? onOpenQuestion;
  final VoidCallback? onShareStarRocksGuide;

  @override
  State<ExploreScreen> createState() => _ExploreScreenState();
}

class _ExploreScreenState extends State<ExploreScreen> {
  final TextEditingController _searchController = TextEditingController();
  String? _searchError;

  DateTime get _now => (widget.clock ?? DateTime.now)();
  TrafficBreakdown? _trafficPreview;
  bool _trafficLoading = false;
  bool _trafficUnavailable = false;
  List<DashboardSummary> _dashboards = const <DashboardSummary>[];

  int _dashboardsGeneration = 0;
  int _trafficGeneration = 0;

  bool get _starRocksRequired => _starRocksRequiredFor(widget);

  static bool _starRocksRequiredFor(ExploreScreen widget) {
    if (widget.flowsStarRocksAvailable != null) {
      return !widget.flowsStarRocksAvailable!;
    }
    final info = widget.bootstrap;
    if (info == null) return false;
    final status = info.features[MobileFeatureId.flows.wireName];
    if (status == null) return false;
    return !status.available &&
        status.reason == FeatureUnavailableReason.starrocksRequired;
  }

  @override
  void initState() {
    super.initState();
    widget.savedQuestions?.addListener(_onSavedQuestionsChanged);
    _trafficUnavailable = _starRocksRequired;
    if (!_starRocksRequired && widget.trafficDataSource != null) {
      _loadTrafficPreview();
    }
    _loadDashboards();
  }

  @override
  void didUpdateWidget(covariant ExploreScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.savedQuestions != widget.savedQuestions) {
      oldWidget.savedQuestions?.removeListener(_onSavedQuestionsChanged);
      widget.savedQuestions?.addListener(_onSavedQuestionsChanged);
    }
    if (oldWidget.api != widget.api ||
        oldWidget.baseUri != widget.baseUri ||
        oldWidget.auth != widget.auth) {
      _loadDashboards();
    }
    final wasRequired = _starRocksRequiredFor(oldWidget);
    final hadSource = oldWidget.trafficDataSource != null;
    if (wasRequired != _starRocksRequired ||
        hadSource != (widget.trafficDataSource != null)) {
      _trafficGeneration++;
      _trafficUnavailable = _starRocksRequired;
      _trafficPreview = null;
      _trafficLoading = false;
      if (!_starRocksRequired && widget.trafficDataSource != null) {
        _loadTrafficPreview();
      }
    }
  }

  Future<void> _loadDashboards() async {
    final api = widget.api;
    final baseUri = widget.baseUri;
    final auth = widget.auth;
    if (api == null || baseUri == null || auth == null) return;
    final generation = ++_dashboardsGeneration;
    try {
      final page = await auth.run(
        (token) => api.listDashboards(baseUri: baseUri, accessToken: token),
      );
      if (!mounted || generation != _dashboardsGeneration) return;
      final seen = <String>{};
      final combined = <DashboardSummary>[];
      for (final item in <DashboardSummary>[
        ...page.favorites,
        ...page.dashboards,
      ]) {
        if (item.id.isNotEmpty && seen.add(item.id)) {
          combined.add(item);
        }
      }
      setState(
        () => _dashboards = List<DashboardSummary>.unmodifiable(combined),
      );
    } catch (_) {
      // Dashboard preview carousel is best-effort; "All" remains accessible.
    }
  }

  void _onSavedQuestionsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.savedQuestions?.removeListener(_onSavedQuestionsChanged);
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadTrafficPreview() async {
    final source = widget.trafficDataSource;
    if (source == null || _starRocksRequired) return;
    final now = _now;
    final generation = ++_trafficGeneration;
    bool isCurrent() => mounted && generation == _trafficGeneration;
    if (!_trafficLoading) {
      _trafficLoading = true;
    }
    try {
      final breakdown = source is SrqlTrafficDataSource
          ? await source.loadDimensionBreakdown(
              dimension: TrafficBreakdownDimension.receiver,
              range: TrafficTimeRange.last1h,
              now: now,
              onRevalidated: (fresh) {
                if (!isCurrent()) return;
                setState(() => _trafficPreview = fresh);
              },
              onStarRocksRequired: () {
                if (!isCurrent()) return;
                setState(() {
                  _trafficPreview = null;
                  _trafficUnavailable = true;
                });
              },
            )
          : await source.loadBreakdown(
              split: TrafficSplit.talkers,
              range: TrafficTimeRange.last1h,
              now: now,
            );
      if (!isCurrent()) return;
      setState(() {
        _trafficPreview = breakdown;
        _trafficLoading = false;
      });
    } on TrafficStarRocksRequiredException {
      if (!isCurrent()) return;
      setState(() {
        _trafficPreview = null;
        _trafficUnavailable = true;
        _trafficLoading = false;
      });
    } catch (_) {
      // Preview load is best-effort; tapping Traffic displays full recovery UI.
      if (!isCurrent()) return;
      setState(() => _trafficLoading = false);
    }
  }

  void _openTraffic() {
    if (widget.onOpenTraffic != null) {
      widget.onOpenTraffic!();
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrafficScreen(
          starRocksRequired: _trafficUnavailable,
          dataSource: widget.trafficDataSource,
          initialBreakdown: _trafficPreview,
          clock: widget.clock,
          onShareGuide: widget.onShareStarRocksGuide,
        ),
      ),
    );
  }

  void _openQuestion(SentenceQuestion question) {
    if (widget.onOpenQuestion != null) {
      widget.onOpenQuestion!(question);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => QuestionResultsScreen(
          initialQuestion: question,
          dataSource: widget.questionDataSource,
          savedQuestions: widget.savedQuestions,
          now: _now,
        ),
      ),
    );
  }

  Future<void> _openBuilder() async {
    final initial = SentenceQuestion(
      kind: QuestionKind.logs,
      time: 'time:last_1h',
    );
    final store = widget.savedQuestions;
    final dataSource = widget.questionDataSource;
    final built = await QuestionBuilderSheet.show(
      context,
      initialQuestion: initial,
      now: _now,
      loadCatalog: dataSource is SrqlQuestionResultsDataSource
          ? dataSource.loadCatalog
          : null,
      isStarred: store == null ? null : (q) => store.containsSrql(q.toSrql()),
      onToggleStar: store == null ? null : (q) => store.toggle(q, now: _now),
    );
    if (!mounted || built == null) return;
    _openQuestion(built);
  }

  void _submitSearch(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.toLowerCase().startsWith('in:')) {
      final parsed = SentenceQuestion.parseAny(trimmed);
      if (parsed == null) {
        setState(() => _searchError = 'Enter a single in:<entity> query');
        return;
      }
      setState(() => _searchError = null);
      _openQuestion(parsed);
      return;
    }
    if (_searchError != null) setState(() => _searchError = null);
    final question = SentenceQuestion(
      kind: QuestionKind.logs,
      conditions: <String, QuestionCondition>{
        'text': QuestionCondition(values: <String>[trimmed]),
      },
      time: 'time:last_1h',
    );
    _openQuestion(question);
  }

  void _openHistorySheet() {
    final saved = widget.savedQuestions?.items ?? const <SavedQuestion>[];
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const SizedBox(height: ShiftSpacing.small),
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: ShiftPalette.of(sheetContext).colors.outline
                      .withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.medium,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'Recent questions',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            if (saved.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                  ShiftSpacing.side,
                  ShiftSpacing.large,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'No saved questions yet. Star a question to keep it here.',
                      style: ShiftTypography.detail.toTextStyle(
                        color: ShiftPalette.of(sheetContext).colors.muted,
                        platform: ShiftPalette.of(sheetContext).platform,
                      ),
                    ),
                    const SizedBox(height: ShiftSpacing.medium),
                    FilledButton(
                      onPressed: () {
                        Navigator.of(sheetContext).pop();
                        _openBuilder();
                      },
                      child: const Text('Ask a question'),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: saved.length,
                  separatorBuilder: (_, _) => const ShiftHairlineDivider(),
                  itemBuilder: (_, index) {
                    final item = saved[index];
                    return ShiftRow(
                      title: item.title,
                      leading: Icon(
                        Icons.star_rounded,
                        size: 18,
                        color: ShiftPalette.of(sheetContext)
                            .status
                            .warning
                            .foreground,
                      ),
                      trailing: ShiftTrailing.chevron,
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        final parsed = SentenceQuestion.parseAny(item.srql);
                        if (parsed != null) _openQuestion(parsed);
                      },
                    );
                  },
                ),
              ),
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
  }

  void _openTopic(ExploreScaleTopic topic) {
    widget.onOpenScalePage?.call(topic);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final savedItems = widget.savedQuestions?.items ?? const <SavedQuestion>[];

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: ListView(
          key: const ValueKey<String>('explore_list'),
          padding: const EdgeInsets.only(bottom: 96),
          children: <Widget>[
            ShiftPageHeader(
              title: 'Explore',
              trailing: <Widget>[
                ShiftCircleButton(
                  icon: Icons.history_rounded,
                  tooltip: 'Recent questions',
                  onPressed: _openHistorySheet,
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                ShiftSpacing.medium,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ShiftPillSearchField(
                    controller: _searchController,
                    hintText: 'Device, address, alert or log text',
                    onSubmitted: _submitSearch,
                  ),
                  if (_searchError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: ShiftSpacing.xsmall),
                      child: Text(
                        _searchError!,
                        key: const ValueKey<String>('explore_search_error'),
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.status.critical.foreground,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                ],
              ),
            ),

            // Traffic stands FIRST (owner decision A5).
            _TrafficPreviewSection(
              breakdown: _trafficPreview,
              loading: _trafficLoading,
              starRocksRequired: _trafficUnavailable,
              onTap: _openTraffic,
            ),

            // Dashboards horizontal carousel right below Traffic.
            const SizedBox(height: ShiftSpacing.aboveSection),
            _DashboardsCarouselSection(
              dashboards: _dashboards,
              onOpenDashboards: widget.onOpenDashboards,
              onOpenDashboard: widget.onOpenDashboard,
            ),

            // Saved "Your questions" (local-only, max 100).
            ShiftSectionHeader(
              title: 'Your questions',
              trailing: TextButton(
                key: const ValueKey<String>('explore_new_question_button'),
                onPressed: _openBuilder,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 36),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: Text(
                  'Ask',
                  style: ShiftTypography.label
                      .toTextStyle(
                        color: palette.colors.brand,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            if (savedItems.isEmpty)
              ShiftRow(
                key: const ValueKey<String>('explore_empty_saved_questions'),
                title: 'Ask a question',
                subtitle: 'Logs, alerts, devices, ports and events',
                leading: Icon(
                  Icons.chat_bubble_outline_rounded,
                  size: 20,
                  color: palette.colors.ink,
                ),
                trailing: ShiftTrailing.chevron,
                onTap: _openBuilder,
              )
            else
              for (var i = 0; i < savedItems.length; i++) ...<Widget>[
                ShiftRow(
                  key: ValueKey<String>('saved_question_${savedItems[i].id}'),
                  title: savedItems[i].title,
                  leading: Icon(
                    Icons.star_rounded,
                    size: 18,
                    color: palette.status.warning.foreground,
                  ),
                  trailing: ShiftTrailing.chevron,
                  onTap: () {
                    final parsed = SentenceQuestion.parseAny(
                      savedItems[i].srql,
                    );
                    if (parsed != null) _openQuestion(parsed);
                  },
                ),
                if (i < savedItems.length - 1) const ShiftHairlineDivider(),
              ],

            const ShiftSectionHeader(title: 'Is it working'),
            _TopicRow(
              topic: ExploreScaleTopic.openAlerts,
              subtitle: 'Grouped by cause, device, site and age',
              icon: Icons.notifications_active_outlined,
              onTap: () => _openTopic(ExploreScaleTopic.openAlerts),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.services,
              titleOverride: 'Services and checks',
              subtitle: 'Checks and uptime',
              icon: Icons.monitor_heart_outlined,
              onTap: () => _openTopic(ExploreScaleTopic.services),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.requests,
              subtitle: 'Latency and failed calls',
              icon: Icons.route_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.requests),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.websites,
              subtitle: 'Speed for real visitors',
              icon: Icons.language_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.websites),
            ),

            // Network section — intentionally NEVER includes "Ports of all devices".
            const ShiftSectionHeader(title: 'Network'),
            _TopicRow(
              topic: ExploreScaleTopic.portsThatMatter,
              subtitle: 'Important ports down, errors and load',
              icon: Icons.settings_ethernet_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.portsThatMatter),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.bgpPeers,
              subtitle: 'Went down or came back',
              icon: Icons.hub_outlined,
              onTap: () => _openTopic(ExploreScaleTopic.bgpPeers),
            ),

            const ShiftSectionHeader(title: 'Records'),
            _TopicRow(
              topic: ExploreScaleTopic.logs,
              subtitle: 'Recent lines and errors',
              icon: Icons.subject_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.logs),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.events,
              subtitle: 'State changes and audit',
              icon: Icons.bolt_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.events),
            ),
            const ShiftHairlineDivider(),
            _TopicRow(
              topic: ExploreScaleTopic.anomalies,
              subtitle: 'Unusual values, before they are alerts',
              icon: Icons.show_chart_rounded,
              onTap: () => _openTopic(ExploreScaleTopic.anomalies),
            ),
            const ShiftHairlineDivider(),
            ShiftRow(
              key: const ValueKey<String>('explore_topic_query'),
              title: 'Query',
              subtitle: 'By tapping, or in SRQL',
              leading: Icon(
                Icons.code_rounded,
                size: 20,
                color: palette.colors.ink,
              ),
              trailing: ShiftTrailing.chevron,
              onTap: _openBuilder,
            ),

            const ShiftSectionHeader(title: 'Security'),
            _TopicRow(
              topic: ExploreScaleTopic.weaknesses,
              titleOverride: 'Findings and weaknesses',
              subtitle: 'Used in attacks first',
              icon: Icons.shield_outlined,
              onTap: () => _openTopic(ExploreScaleTopic.weaknesses),
            ),

            const ShiftSectionHeader(title: 'ServiceRadar itself'),
            _TopicRow(
              topic: ExploreScaleTopic.agentsGateways,
              titleOverride: 'Agents and gateways',
              subtitle: 'Silent ones first',
              icon: Icons.router_outlined,
              onTap: () => _openTopic(ExploreScaleTopic.agentsGateways),
            ),
          ],
        ),
      ),
    );
  }
}

class _TrafficPreviewSection extends StatelessWidget {
  const _TrafficPreviewSection({
    required this.breakdown,
    required this.loading,
    required this.starRocksRequired,
    required this.onTap,
  });

  final TrafficBreakdown? breakdown;
  final bool loading;
  final bool starRocksRequired;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final b = breakdown;
    final ext = b is ExtendedTrafficBreakdown ? b : null;

    String leftSubtitle = '';
    String topLabel = '';
    String topPctSuffix = '';
    String rightSubtitle = '';
    List<double> shares = const <double>[0.30, 0.24, 0.14, 0.32];
    String leftTime = '-1h';
    String centerTime = '-30m';
    String rightTime = 'now';
    Duration seriesBucket = const Duration(minutes: 1);
    double? fallbackPeakBps;

    final showSkeleton =
        loading && !starRocksRequired && (b == null || b.visibleBars.isEmpty);

    if (starRocksRequired) {
      leftSubtitle = 'Not recorded on this server';
    } else if (b != null && b.visibleBars.isNotEmpty) {
      final bars = b.visibleBars;
      final total = b.totalBytes;
      final top = bars.first;
      final pct = total > BigInt.zero
          ? ((top.bytes.toDouble() / total.toDouble()) * 100.0).round()
          : 0;
      topLabel = top.label;
      topPctSuffix = top.label.length <= 10 ? ' receives $pct%' : ' · $pct%';
      final secs = math.max(1, b.windowEnd.difference(b.windowStart).inSeconds);
      final avgBps = (total.toDouble() * 8.0) / secs;
      final rate = formatBitRate(avgBps);
      rightSubtitle = '$rate, last hour';
      seriesBucket = ext?.seriesBucket ?? Duration(seconds: secs);
      final hasPositiveSeries =
          ext != null && ext.series.any((p) => p.totalBytes > BigInt.zero);
      fallbackPeakBps = !hasPositiveSeries && total > BigInt.zero
          ? avgBps
          : null;
      if (total > BigInt.zero) {
        final t = total.toDouble();
        final s0 = bars.isNotEmpty ? (bars[0].bytes.toDouble() / t) : 0.0;
        final s1 = bars.length > 1 ? (bars[1].bytes.toDouble() / t) : 0.0;
        final s2 = bars.length > 2 ? (bars[2].bytes.toDouble() / t) : 0.0;
        shares = <double>[s0, s1, s2, math.max(0.0, 1.0 - s0 - s1 - s2)];
      }
      final mid = b.windowStart.add(Duration(seconds: secs ~/ 2));
      leftTime = formatClockLabel(b.windowStart);
      centerTime = formatClockLabel(mid);
      rightTime = formatClockLabel(b.windowEnd);
    } else {
      leftSubtitle = 'Tap to open NetFlow & traffic';
    }

    final leftStyle = ShiftTypography.detail.toTextStyle(
      color: starRocksRequired ? palette.colors.muted : palette.colors.ink,
      platform: palette.platform,
    );

    return InkWell(
      key: const ValueKey<String>('explore_traffic_card'),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.xsmall,
              ShiftSpacing.side,
              0,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    starRocksRequired ? 'Traffic' : 'Traffic · NetFlow',
                    style: ShiftTypography.narrow.section.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: palette.colors.muted,
                ),
              ],
            ),
          ),
          if (showSkeleton)
            Padding(
              key: const ValueKey<String>('explore_traffic_loading'),
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                0,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ShiftSkeleton.block(width: 180, height: 14),
                  const SizedBox(height: ShiftSpacing.small),
                  ShiftSkeleton.block(height: 70),
                  const SizedBox(height: 18),
                ],
              ),
            )
          else ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                2,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: _TrafficPreviewSubtitleRow(
                topLabel: topLabel,
                topPctSuffix: topPctSuffix,
                fallbackText: leftSubtitle,
                rightSubtitle: rightSubtitle,
                leftStyle: leftStyle,
                rightStyle: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ),
            TrafficStackedAreaChart(
              shares: shares,
              series: ext?.series ?? const <TrafficTimePoint>[],
              seriesBucket: seriesBucket,
              peakBitsPerSecond: fallbackPeakBps,
              height: 70,
              muted: starRocksRequired,
              leftLabel: leftTime,
              centerLabel: centerTime,
              rightLabel: rightTime,
            ),
          ],
        ],
      ),
    );
  }
}

class _TrafficPreviewSubtitleRow extends StatelessWidget {
  const _TrafficPreviewSubtitleRow({
    required this.topLabel,
    required this.topPctSuffix,
    required this.fallbackText,
    required this.rightSubtitle,
    required this.leftStyle,
    required this.rightStyle,
  });

  final String topLabel;
  final String topPctSuffix;
  final String fallbackText;
  final String rightSubtitle;
  final TextStyle leftStyle;
  final TextStyle rightStyle;

  double _measure(
    BuildContext context,
    String text,
    TextStyle style,
    TextDirection direction,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: direction,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  Widget _buildLeft() {
    if (topLabel.isEmpty) {
      return Text(
        fallbackText,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: leftStyle,
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Flexible(child: MiddleEllipsisText(topLabel, style: leftStyle)),
        Text(topPctSuffix, maxLines: 1, softWrap: false, style: leftStyle),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (rightSubtitle.isEmpty) return _buildLeft();

    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final rightW = _measure(context, rightSubtitle, rightStyle, direction);
        final pctW = topLabel.isNotEmpty
            ? _measure(context, topPctSuffix, leftStyle, direction)
            : 0.0;
        final minLabelW = topLabel.isNotEmpty
            ? _measure(
                context,
                topLabel.length <= 6 ? topLabel : '198.5…',
                leftStyle,
                direction,
              )
            : 0.0;
        final fitsOneLine =
            rightW + ShiftSpacing.small + pctW + minLabelW <=
            constraints.maxWidth;

        if (fitsOneLine) {
          return Row(
            children: <Widget>[
              Expanded(child: _buildLeft()),
              const SizedBox(width: ShiftSpacing.small),
              Text(
                rightSubtitle,
                maxLines: 1,
                softWrap: false,
                style: rightStyle,
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _buildLeft(),
            const SizedBox(height: 2),
            Text(
              rightSubtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: rightStyle,
            ),
          ],
        );
      },
    );
  }
}

enum _MiniChartStyle { lines, mirroredArea, bars }

class _DashboardsCarouselSection extends StatelessWidget {
  const _DashboardsCarouselSection({
    required this.dashboards,
    this.onOpenDashboards,
    this.onOpenDashboard,
  });

  final List<DashboardSummary> dashboards;
  final VoidCallback? onOpenDashboards;
  final ValueChanged<DashboardSummary>? onOpenDashboard;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final count = dashboards.length;
    final allLabel = count > 0 ? 'All $count' : 'All';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            0,
            ShiftSpacing.side,
            ShiftSpacing.small,
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Dashboards',
                  style: ShiftTypography.narrow.section.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
              ),
              if (onOpenDashboards != null || count > 0)
                InkWell(
                  key: const ValueKey<String>('explore_dashboards_row'),
                  borderRadius: BorderRadius.circular(999),
                  onTap: onOpenDashboards,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Text(
                      allLabel,
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.brand,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (dashboards.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: InkWell(
              borderRadius: BorderRadius.circular(ShiftRadii.surface),
              onTap: onOpenDashboards,
              child: Container(
                height: 82,
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.medium,
                ),
                decoration: BoxDecoration(
                  color: palette.colors.surface,
                  borderRadius: BorderRadius.circular(ShiftRadii.surface),
                  border: Border.all(color: palette.colors.line, width: 0.75),
                ),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: palette.colors.subtle,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.dashboard_outlined,
                        size: 20,
                        color: palette.colors.brand,
                      ),
                    ),
                    const SizedBox(width: ShiftSpacing.medium),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            onOpenDashboards != null
                                ? 'Browse dashboards'
                                : 'No dashboards yet',
                            style: ShiftTypography.body
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Saved views and packages from this server',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (onOpenDashboards != null)
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: palette.colors.muted,
                      ),
                  ],
                ),
              ),
            ),
          )
        else
          SizedBox(
            height: 144,
            child: ListView.separated(
              key: const ValueKey<String>('explore_dashboards_carousel'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              itemCount: dashboards.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(width: ShiftSpacing.medium),
              itemBuilder: (context, index) {
                final dashboard = dashboards[index];
                final style = _MiniChartStyle.values[index % 3];
                return InkWell(
                  key: ValueKey<String>('explore_dashboard_${dashboard.id}'),
                  borderRadius: BorderRadius.circular(ShiftRadii.surface),
                  onTap: () {
                    if (onOpenDashboard != null) {
                      onOpenDashboard!(dashboard);
                    } else {
                      onOpenDashboards?.call();
                    }
                  },
                  child: SizedBox(
                    width: 186,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Container(
                          height: 88,
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: palette.colors.surface,
                            borderRadius: BorderRadius.circular(
                              ShiftRadii.surface,
                            ),
                            border: Border.all(
                              color: palette.colors.line,
                              width: 0.75,
                            ),
                          ),
                          child: CustomPaint(
                            painter: _DashboardPreviewPainter(
                              style: style,
                              colors: <Color>[
                                palette.chart[0],
                                palette.chart[1],
                                palette.chart[2],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            if (dashboard.favorite) ...<Widget>[
                              Padding(
                                padding: const EdgeInsets.only(top: 3),
                                child: Icon(
                                  Icons.star_rounded,
                                  size: 15,
                                  color: palette.status.warning.foreground,
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                dashboard.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: ShiftTypography.body
                                    .toTextStyle(
                                      color: palette.colors.ink,
                                      platform: palette.platform,
                                    )
                                    .copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _DashboardPreviewPainter extends CustomPainter {
  _DashboardPreviewPainter({required this.style, required this.colors});

  final _MiniChartStyle style;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    switch (style) {
      case _MiniChartStyle.lines:
        _paintLine(canvas, w, h, 0.28, 0.0, colors[0]);
        _paintLine(canvas, w, h, 0.56, 1.4, colors[1]);
        _paintLine(canvas, w, h, 0.82, 2.7, colors[2]);
      case _MiniChartStyle.mirroredArea:
        final midY = h * 0.58;
        final upPath = Path()..moveTo(0, midY);
        final downPath = Path()..moveTo(0, midY);
        const steps = 28;
        for (var i = 0; i <= steps; i++) {
          final t = i / steps;
          final x = t * w;
          final up =
              math.sin(t * math.pi) * (h * 0.42) +
              math.sin(t * 17) * (h * 0.04);
          final down =
              math.sin(t * math.pi * 0.9 + 0.3) * (h * 0.22) +
              math.cos(t * 15) * (h * 0.03);
          upPath.lineTo(x, midY - math.max(2, up));
          downPath.lineTo(x, midY + math.max(2, down));
        }
        upPath
          ..lineTo(w, midY)
          ..close();
        downPath
          ..lineTo(w, midY)
          ..close();
        canvas.drawPath(
          upPath,
          Paint()..color = colors[0].withValues(alpha: 0.28),
        );
        canvas.drawPath(
          downPath,
          Paint()..color = colors[1].withValues(alpha: 0.24),
        );
        canvas.drawPath(
          upPath,
          Paint()
            ..color = colors[0]
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
        canvas.drawPath(
          downPath,
          Paint()
            ..color = colors[1]
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
      case _MiniChartStyle.bars:
        const bars = 14;
        final gap = 5.0;
        final barW = math.max(3.0, (w - gap * (bars - 1)) / bars);
        for (var i = 0; i < bars; i++) {
          final t = i / (bars - 1);
          final frac = 0.28 + 0.55 * (0.5 + 0.5 * math.sin(t * 5.2 + 0.4));
          final bh = h * frac;
          final rect = RRect.fromRectAndRadius(
            Rect.fromLTWH(i * (barW + gap), h - bh, barW, bh),
            const Radius.circular(3),
          );
          canvas.drawRRect(
            rect,
            Paint()..color = colors[i % 3].withValues(alpha: 0.85),
          );
        }
    }
  }

  void _paintLine(
    Canvas canvas,
    double w,
    double h,
    double baseFrac,
    double phase,
    Color color,
  ) {
    final path = Path();
    const steps = 28;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = t * w;
      final y =
          h * baseFrac -
          math.sin(t * 6.5 + phase) * (h * 0.09) -
          (t > 0.72 ? (t - 0.72) * h * 0.55 * (1.0 - baseFrac) : 0);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DashboardPreviewPainter oldDelegate) =>
      oldDelegate.style != style || oldDelegate.colors != colors;
}

class _TopicRow extends StatelessWidget {
  const _TopicRow({
    required this.topic,
    required this.subtitle,
    this.icon,
    this.titleOverride,
    required this.onTap,
  });

  final ExploreScaleTopic topic;
  final String subtitle;
  final IconData? icon;
  final String? titleOverride;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return ShiftRow(
      key: ValueKey<String>('explore_topic_${topic.name}'),
      title: titleOverride ?? topic.label,
      subtitle: subtitle,
      leading: Icon(
        icon ?? Icons.circle_outlined,
        size: 22,
        color: palette.colors.ink,
      ),
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}
