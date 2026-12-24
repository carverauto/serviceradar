import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';
import 'question_builder_sheet.dart';
import 'srql_escape_sheet.dart';

/// Displays results for a [SentenceQuestion] with:
/// - Borderless Shift header (`<` back + `...` menu opening `"This question as SRQL"`)
/// - Tappable underlined sentence headline (`ShiftTypography.narrow.sentence`)
/// - `List` (<=100 rows), `Groups` (`ShiftGroupRow`), or `By time` (24-bar
///   hourly histogram with incomplete current hour **outlined**)
/// - Empty-result one-tap condition relaxation chips from [SentenceQuestion.relax]
/// - Sticky bottom bar with `Change (N conditions)` and `Star`.
class QuestionResultsScreen extends StatefulWidget {
  const QuestionResultsScreen({
    super.key,
    required this.initialQuestion,
    this.dataSource,
    this.initialResults,
    this.savedQuestions,
    this.now,
  });

  final SentenceQuestion initialQuestion;
  final QuestionResultsDataSource? dataSource;
  final QuestionResultsData? initialResults;
  final SavedQuestionsController? savedQuestions;
  final DateTime? now;

  @override
  State<QuestionResultsScreen> createState() => _QuestionResultsScreenState();
}

class _QuestionResultsScreenState extends State<QuestionResultsScreen> {
  late SentenceQuestion _question;
  QuestionResultsData? _results;
  bool _loading = false;
  String? _error;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _question = widget.initialQuestion;
    _results = widget.initialResults;
    if (_results == null && widget.dataSource != null) {
      _runQuery();
    }
  }

  Future<void> _runQuery() async {
    final source = widget.dataSource;
    if (source == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await source.runQuestion(_question, now: _now);
      if (!mounted) return;
      setState(() {
        _results = data;
        _loading = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  Future<void> _openBuilder() async {
    final updated = await QuestionBuilderSheet.show(
      context,
      initialQuestion: _question,
      resultCount: _results?.totalCount,
      now: _now,
    );
    if (!mounted || updated == null) return;
    setState(() => _question = updated);
    _runQuery();
  }

  Future<void> _openSrql() async {
    final updated = await SrqlEscapeSheet.show(context, question: _question);
    if (!mounted || updated == null) return;
    setState(() => _question = updated);
    _runQuery();
  }

  void _showMoreMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox(height: ShiftSpacing.small),
            ListTile(
              leading: const Icon(Icons.code_rounded),
              title: const Text('This question as SRQL'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _openSrql();
              },
            ),
            if (widget.dataSource != null)
              ListTile(
                leading: const Icon(Icons.refresh_rounded),
                title: const Text('Refresh results'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _runQuery();
                },
              ),
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
  }

  void _toggleStar() {
    final store = widget.savedQuestions;
    if (store == null) return;
    setState(() {
      store.toggle(_question, now: _now);
    });
  }

  void _applyRelaxation(RelaxationOption option) {
    setState(() => _question = option.question);
    _runQuery();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isStarred =
        widget.savedQuestions?.containsSrql(_question.toSrql()) ?? false;
    final conditionCount =
        _question.conditions.length +
        _question.extra.length +
        (_question.time != null ? 1 : 0);
    final sentence = _question.describe(now: _now);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  ShiftCircleButton(
                    key: const ValueKey<String>('question_more_menu'),
                    icon: Icons.more_horiz_rounded,
                    tooltip: 'More options',
                    onPressed: _showMoreMenu,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                ShiftSpacing.medium,
              ),
              child: InkWell(
                key: const ValueKey<String>('question_sentence_tap'),
                borderRadius: BorderRadius.circular(ShiftRadii.small),
                onTap: _openBuilder,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    sentence,
                    style: ShiftTypography.narrow.sentence
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(
                          decoration: TextDecoration.underline,
                          decorationColor: palette.colors.brand,
                          decorationThickness: 2,
                        ),
                  ),
                ),
              ),
            ),
            const ShiftHairlineDivider(indent: 0),
            Expanded(child: _buildResults(palette)),
            _QuestionStickyBar(
              conditionCount: conditionCount,
              isStarred: isStarred,
              onEdit: _openBuilder,
              onToggleStar: _toggleStar,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResults(ShiftPalette palette) {
    if (_loading) {
      return ListView.separated(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        itemCount: 5,
        separatorBuilder: (_, _) => const SizedBox(height: ShiftSpacing.medium),
        itemBuilder: (_, _) => ShiftSkeleton.block(height: 52),
      );
    }
    if (_error != null) {
      return ShiftErrorView(message: _error!, onRetry: _runQuery);
    }

    final data = _results;
    if (data == null || data.totalCount == 0) {
      return _EmptyWithRelaxation(
        question: _question,
        onRelax: _applyRelaxation,
      );
    }

    switch (_question.view.mode) {
      case QuestionViewMode.group:
        final maxCount = data.groups.fold<int>(
          1,
          (acc, g) => g.count > acc ? g.count : acc,
        );
        return ListView.separated(
          key: const ValueKey<String>('question_results_groups'),
          padding: const EdgeInsets.symmetric(vertical: ShiftSpacing.small),
          itemCount: data.groups.length,
          separatorBuilder: (_, _) => const ShiftHairlineDivider(),
          itemBuilder: (context, index) {
            final group = data.groups[index];
            return ShiftGroupRow(
              label: group.label,
              count: group.count,
              fraction: group.count / maxCount,
              barColor: palette.chart[0],
            );
          },
        );
      case QuestionViewMode.time:
        return _HourlyHistogramView(hourly: data.hourly);
      case QuestionViewMode.list:
        final visible = data.rows.take(maxExploreListRows).toList();
        return ListView.separated(
          key: const ValueKey<String>('question_results_list'),
          padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
          itemCount: visible.length,
          separatorBuilder: (_, _) => const ShiftHairlineDivider(),
          itemBuilder: (context, index) {
            final row = visible[index];
            final title =
                row['title']?.toString() ??
                row['body']?.toString() ??
                row['message']?.toString() ??
                row['hostname']?.toString() ??
                row['if_name']?.toString() ??
                row['display_name']?.toString() ??
                row['id']?.toString() ??
                'Item ${index + 1}';
            final subtitle =
                row['severity']?.toString() ??
                row['status']?.toString() ??
                row['ip']?.toString();
            return ShiftRow(title: title, subtitle: subtitle);
          },
        );
    }
  }
}

class _QuestionStickyBar extends StatelessWidget {
  const _QuestionStickyBar({
    required this.conditionCount,
    required this.isStarred,
    required this.onEdit,
    required this.onToggleStar,
  });

  final int conditionCount;
  final bool isStarred;
  final VoidCallback onEdit;
  final VoidCallback onToggleStar;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      key: const ValueKey<String>('question_closed_bar'),
      decoration: BoxDecoration(
        color: palette.colors.surface,
        border: Border(top: BorderSide(color: palette.colors.line)),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          ShiftSpacing.betweenButtons,
          ShiftSpacing.side,
          ShiftSpacing.betweenButtons,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: FilledButton.icon(
                key: const ValueKey<String>('question_change_button'),
                onPressed: onEdit,
                icon: const Icon(Icons.tune_rounded, size: 18),
                label: Text(
                  'Change ($conditionCount condition${conditionCount == 1 ? '' : 's'})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: ShiftSpacing.betweenButtons),
            OutlinedButton.icon(
              key: const ValueKey<String>('question_star_button'),
              onPressed: onToggleStar,
              icon: Icon(
                isStarred ? Icons.star_rounded : Icons.star_outline_rounded,
                size: 18,
                color: isStarred
                    ? palette.status.warning.foreground
                    : palette.colors.ink,
              ),
              label: Text(isStarred ? 'Starred' : 'Star'),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyWithRelaxation extends StatelessWidget {
  const _EmptyWithRelaxation({required this.question, required this.onRelax});

  final SentenceQuestion question;
  final ValueChanged<RelaxationOption> onRelax;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final options = question.relax();
    return Center(
      key: const ValueKey<String>('question_empty_state'),
      child: Padding(
        padding: const EdgeInsets.all(ShiftSpacing.large),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.search_off_rounded,
              size: 32,
              color: palette.colors.muted,
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'No matches for this question',
              textAlign: TextAlign.center,
              style: ShiftTypography.title.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            if (options.isNotEmpty) ...<Widget>[
              const SizedBox(height: ShiftSpacing.small),
              Text(
                'Try relaxing one condition:',
                textAlign: TextAlign.center,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.medium),
              Wrap(
                spacing: ShiftSpacing.small,
                runSpacing: ShiftSpacing.small,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  for (final opt in options)
                    ActionChip(
                      key: ValueKey<String>('relax_${opt.label}'),
                      label: Text(opt.label),
                      onPressed: () => onRelax(opt),
                      shape: const StadiumBorder(),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HourlyHistogramView extends StatelessWidget {
  const _HourlyHistogramView({required this.hourly});

  final List<QuestionHourBucket> hourly;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bars = hourly.length >= 24
        ? hourly.sublist(hourly.length - 24)
        : hourly;
    final peak = bars.fold<int>(1, (acc, b) => b.count > acc ? b.count : acc);

    return Padding(
      key: const ValueKey<String>('question_results_time'),
      padding: const EdgeInsets.all(ShiftSpacing.side),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            'By hour (last 24 h)',
            style: ShiftTypography.heading.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          SizedBox(
            height: 200,
            child: BarChart(
              BarChartData(
                maxY: (peak * 1.2).clamp(2.0, double.infinity),
                gridData: const FlGridData(show: false),
                titlesData: const FlTitlesData(show: false),
                borderData: FlBorderData(show: false),
                barGroups: <BarChartGroupData>[
                  for (var i = 0; i < bars.length; i++)
                    BarChartGroupData(
                      x: i,
                      barRods: <BarChartRodData>[
                        BarChartRodData(
                          toY: bars[i].count.toDouble(),
                          width: 8,
                          borderRadius: BorderRadius.circular(2),
                          // Incomplete current hour is outlined rather than solid filled.
                          color: bars[i].isCurrentHourIncomplete
                              ? Colors.transparent
                              : palette.chart[0],
                          borderSide: bars[i].isCurrentHourIncomplete
                              ? BorderSide(color: palette.chart[0], width: 1.5)
                              : BorderSide.none,
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          Text(
            'Outlined bar shows the current hour still in progress.',
            style: ShiftTypography.caption.toTextStyle(
              color: palette.colors.muted,
              platform: palette.platform,
            ),
          ),
        ],
      ),
    );
  }
}
