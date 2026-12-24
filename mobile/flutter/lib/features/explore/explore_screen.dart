import 'package:material_ui/material_ui.dart';

import '../../core/models/bootstrap.dart';
import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import 'explore_models.dart';
import 'question_results_screen.dart';
import 'traffic_screen.dart';

/// Explore landing screen — **Traffic stands FIRST** (owner decision A5).
///
/// Never includes a flat "Ports of all devices" entry.
class ExploreScreen extends StatelessWidget {
  const ExploreScreen({
    super.key,
    this.bootstrap,
    this.flowsStarRocksAvailable,
    this.trafficDataSource,
    this.questionDataSource,
    this.savedQuestions,
    this.now,
    this.onOpenTraffic,
    this.onOpenDashboards,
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
  final DateTime? now;

  final VoidCallback? onOpenTraffic;
  final VoidCallback? onOpenDashboards;
  final ValueChanged<ExploreScaleTopic>? onOpenScalePage;
  final ValueChanged<SentenceQuestion>? onOpenQuestion;
  final VoidCallback? onShareStarRocksGuide;

  bool get _starRocksRequired {
    if (flowsStarRocksAvailable != null) {
      return !flowsStarRocksAvailable!;
    }
    final info = bootstrap;
    if (info == null) return false;
    final status = info.features[MobileFeatureId.flows.wireName];
    if (status == null) return false;
    return !status.available &&
        status.reason == FeatureUnavailableReason.starrocksRequired;
  }

  void _openTraffic(BuildContext context) {
    if (onOpenTraffic != null) {
      onOpenTraffic!();
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrafficScreen(
          starRocksRequired: _starRocksRequired,
          dataSource: trafficDataSource,
          now: now,
          onShareGuide: onShareStarRocksGuide,
        ),
      ),
    );
  }

  void _openQuestion(BuildContext context, SentenceQuestion question) {
    if (onOpenQuestion != null) {
      onOpenQuestion!(question);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => QuestionResultsScreen(
          initialQuestion: question,
          dataSource: questionDataSource,
          savedQuestions: savedQuestions,
          now: now,
        ),
      ),
    );
  }

  void _openTopic(ExploreScaleTopic topic) {
    onOpenScalePage?.call(topic);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final savedItems = savedQuestions?.items ?? const <SavedQuestion>[];

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: const Text('Explore')),
      body: ListView(
        key: const ValueKey<String>('explore_list'),
        padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
        children: <Widget>[
          // Traffic stands FIRST (owner decision A5).
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.small,
              ShiftSpacing.side,
              0,
            ),
            child: _TrafficHeroCard(
              starRocksRequired: _starRocksRequired,
              onTap: () => _openTraffic(context),
            ),
          ),

          // Saved "Your questions" (local-only, max 100).
          ShiftSectionHeader(
            title: 'Your questions',
            trailing: TextButton(
              key: const ValueKey<String>('explore_new_question_button'),
              onPressed: () => _openQuestion(
                context,
                SentenceQuestion(kind: QuestionKind.logs, time: 'time:last_1h'),
              ),
              child: const Text('Ask'),
            ),
          ),
          if (savedItems.isEmpty)
            ShiftRow(
              key: const ValueKey<String>('explore_empty_saved_questions'),
              title: 'Build a question in plain language',
              subtitle: 'Logs, alerts, devices, ports, cameras, events, agents',
              leading: Icon(
                Icons.chat_bubble_outline_rounded,
                size: 20,
                color: palette.colors.muted,
              ),
              trailing: ShiftTrailing.chevron,
              onTap: () => _openQuestion(
                context,
                SentenceQuestion(kind: QuestionKind.logs, time: 'time:last_1h'),
              ),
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
                  final parsed = SentenceQuestion.parse(savedItems[i].srql);
                  if (parsed != null) {
                    _openQuestion(context, parsed);
                  }
                },
              ),
              if (i < savedItems.length - 1) const ShiftHairlineDivider(),
            ],

          if (onOpenDashboards != null) ...<Widget>[
            const ShiftSectionHeader(title: 'Dashboards'),
            ShiftRow(
              key: const ValueKey<String>('explore_dashboards_row'),
              title: 'Dashboards',
              subtitle: 'Saved views and maps',
              leading: Icon(
                Icons.dashboard_outlined,
                size: 20,
                color: palette.colors.ink,
              ),
              trailing: ShiftTrailing.chevron,
              onTap: onOpenDashboards,
            ),
          ],

          const ShiftSectionHeader(title: 'Is it working'),
          _TopicRow(
            topic: ExploreScaleTopic.services,
            icon: Icons.dns_outlined,
            onTap: () => _openTopic(ExploreScaleTopic.services),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.requests,
            icon: Icons.timeline_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.requests),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.websites,
            icon: Icons.language_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.websites),
          ),

          // Network section — intentionally NEVER includes "Ports of all devices".
          const ShiftSectionHeader(title: 'Network'),
          _TopicRow(
            topic: ExploreScaleTopic.pathTraces,
            icon: Icons.alt_route_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.pathTraces),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.bgpPeers,
            icon: Icons.hub_outlined,
            onTap: () => _openTopic(ExploreScaleTopic.bgpPeers),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.atlas,
            icon: Icons.map_outlined,
            onTap: () => _openTopic(ExploreScaleTopic.atlas),
          ),

          const ShiftSectionHeader(title: 'Records'),
          _TopicRow(
            topic: ExploreScaleTopic.logs,
            icon: Icons.subject_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.logs),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.events,
            icon: Icons.bolt_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.events),
          ),
          const ShiftHairlineDivider(),
          _TopicRow(
            topic: ExploreScaleTopic.anomalies,
            icon: Icons.show_chart_rounded,
            onTap: () => _openTopic(ExploreScaleTopic.anomalies),
          ),
          const ShiftHairlineDivider(),
          ShiftRow(
            key: const ValueKey<String>('explore_topic_query'),
            title: 'Query',
            subtitle: 'Sentence builder',
            leading: Icon(
              Icons.tune_rounded,
              size: 20,
              color: palette.colors.ink,
            ),
            trailing: ShiftTrailing.chevron,
            onTap: () => _openQuestion(
              context,
              SentenceQuestion(
                kind: QuestionKind.alerts,
                time: 'time:last_24h',
              ),
            ),
          ),

          const ShiftSectionHeader(title: 'Security'),
          _TopicRow(
            topic: ExploreScaleTopic.weaknesses,
            icon: Icons.shield_outlined,
            onTap: () => _openTopic(ExploreScaleTopic.weaknesses),
          ),

          const ShiftSectionHeader(title: 'ServiceRadar itself'),
          _TopicRow(
            topic: ExploreScaleTopic.agentsGateways,
            icon: Icons.router_outlined,
            onTap: () => _openTopic(ExploreScaleTopic.agentsGateways),
          ),
        ],
      ),
    );
  }
}

class _TrafficHeroCard extends StatelessWidget {
  const _TrafficHeroCard({
    required this.starRocksRequired,
    required this.onTap,
  });

  final bool starRocksRequired;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: palette.colors.surface,
      borderRadius: BorderRadius.circular(ShiftRadii.surface),
      child: InkWell(
        key: const ValueKey<String>('explore_traffic_card'),
        borderRadius: BorderRadius.circular(ShiftRadii.surface),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(ShiftSpacing.medium),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(ShiftRadii.surface),
            border: Border.all(color: palette.colors.line),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: palette.colors.subtle,
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                ),
                child: Icon(
                  Icons.swap_horiz_rounded,
                  size: 22,
                  color: starRocksRequired
                      ? palette.colors.muted
                      : palette.chart[0],
                ),
              ),
              const SizedBox(width: ShiftSpacing.medium),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Traffic',
                      style: ShiftTypography.narrow.section.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                    Text(
                      starRocksRequired
                          ? 'Not recorded on this server'
                          : 'Talkers, apps, protocols, and sites',
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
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
      ),
    );
  }
}

class _TopicRow extends StatelessWidget {
  const _TopicRow({
    required this.topic,
    required this.icon,
    required this.onTap,
  });

  final ExploreScaleTopic topic;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return ShiftRow(
      key: ValueKey<String>('explore_topic_${topic.name}'),
      title: topic.label,
      leading: Icon(icon, size: 20, color: palette.colors.ink),
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}
