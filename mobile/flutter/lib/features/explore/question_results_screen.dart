import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';
import 'question_builder_sheet.dart';
import 'srql_escape_sheet.dart';

const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');
final DateFormat _clockWithSeconds = DateFormat('HH:mm:ss');
final DateFormat _localFullFormat = DateFormat('EEE, MMM d, y · HH:mm:ss');
final DateFormat _utcFullFormat = DateFormat('y-MM-dd HH:mm:ss');

/// Displays results for a [SentenceQuestion] (including arbitrary catalog
/// entities via [SentenceQuestion.customSource]) with:
/// - Borderless Shift header (`<` back + `...` menu opening `"This question as SRQL"`)
/// - Tappable underlined sentence headline (`ShiftTypography.narrow.sentence`)
/// - High-signal Shift log cards + tap-to-inspect [LogDetailScreen]
/// - Rich generic result cards + tap-to-inspect [ResultRowDetailScreen]
/// - `Groups` (`ShiftGroupRow`) for grouped/`stats:` queries
/// - Empty-result one-tap condition relaxation chips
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
  int _queryGeneration = 0;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _question = widget.initialQuestion;
    _results = widget.initialResults;
    widget.savedQuestions?.addListener(_onSavedQuestionsChanged);
    if (_results == null && widget.dataSource != null) {
      _runQuery();
    }
  }

  @override
  void dispose() {
    widget.savedQuestions?.removeListener(_onSavedQuestionsChanged);
    super.dispose();
  }

  void _onSavedQuestionsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant QuestionResultsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.savedQuestions, widget.savedQuestions)) {
      oldWidget.savedQuestions?.removeListener(_onSavedQuestionsChanged);
      widget.savedQuestions?.addListener(_onSavedQuestionsChanged);
    }
    if (oldWidget.initialQuestion.toSrql() != widget.initialQuestion.toSrql()) {
      _question = widget.initialQuestion;
      _results = widget.initialResults;
      if (_results == null && widget.dataSource != null) {
        _runQuery();
      }
    }
  }

  Future<void> _runQuery() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_queryGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final srql = _question.toSrql();
      final isGrouped =
          _question.view.mode == QuestionViewMode.group ||
          srql.contains('stats:');
      final data =
          _question.isCustomEntity && source is SrqlQuestionResultsDataSource
          ? await source.runRawSrql(srql, now: _now, grouped: isGrouped)
          : await source.runQuestion(_question, now: _now);
      if (!mounted || generation != _queryGeneration) return;
      setState(() {
        _results = data;
        _loading = false;
      });
    } catch (err) {
      if (!mounted || generation != _queryGeneration) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  Future<void> _openBuilder() async {
    final source = widget.dataSource;
    final updated = await QuestionBuilderSheet.show(
      context,
      initialQuestion: _question,
      resultCount: _results?.totalCount,
      now: _now,
      loadCatalog: source is SrqlQuestionResultsDataSource
          ? source.loadCatalog
          : null,
      isStarred: widget.savedQuestions == null
          ? null
          : (q) => widget.savedQuestions!.containsSrql(q.toSrql()),
      onToggleStar: widget.savedQuestions == null
          ? null
          : (q) => widget.savedQuestions!.toggle(q, now: _now),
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
    widget.savedQuestions?.toggle(_question, now: _now);
  }

  void _applyRelaxation(RelaxationOption option) {
    setState(() => _question = option.question);
    _runQuery();
  }

  void _openRowDetail(Map<String, Object?> row, int index) {
    final screen = _isLogRow(row, _question)
        ? LogDetailScreen(row: row, now: _now)
        : ResultRowDetailScreen(
            entityLabel: _question.sourceEntity,
            row: row,
            fallbackTitle: 'Item ${index + 1}',
            now: _now,
          );
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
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
        itemBuilder: (_, _) => ShiftSkeleton.block(height: 68),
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

    final showGroups =
        _question.view.mode == QuestionViewMode.group ||
        (data.groups.isNotEmpty && data.rows.isEmpty);
    if (showGroups) {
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
    }

    final visible = data.rows.take(maxExploreListRows).toList();
    return ListView.separated(
      key: const ValueKey<String>('question_results_list'),
      padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
      itemCount: visible.length,
      separatorBuilder: (_, _) => const ShiftHairlineDivider(indent: 16),
      itemBuilder: (context, index) {
        final row = visible[index];
        if (_isLogRow(row, _question)) {
          return _LogResultRow(
            key: ValueKey<String>('log_result_row_$index'),
            row: row,
            now: _now,
            onTap: () => _openRowDetail(row, index),
          );
        }
        return _GenericResultRow(
          key: ValueKey<String>('result_row_$index'),
          row: row,
          fallbackTitle: 'Item ${index + 1}',
          now: _now,
          onTap: () => _openRowDetail(row, index),
        );
      },
    );
  }
}

class _LogResultRow extends StatelessWidget {
  const _LogResultRow({
    super.key,
    required this.row,
    required this.now,
    required this.onTap,
  });

  final Map<String, Object?> row;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final severity = _resolveSeverity(row);
    final tone = _severityTone(palette, severity);
    final source = _extractLogSource(row);
    final ts = _extractTimestamp(row);
    final body = _extractLogBody(row);
    final chips = _extractLogChips(row, body);

    return InkWell(
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          12,
          ShiftSpacing.side,
          12,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                _SeverityPill(label: tone.label, tone: tone),
                if (source.isNotEmpty) ...<Widget>[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      source,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                  ),
                ] else
                  const Spacer(),
                if (ts != null) ...<Widget>[
                  const SizedBox(width: 8),
                  Text(
                    '${_clockWithSeconds.format(ts.toLocal())} · ${_relativeAge(ts, now)}',
                    maxLines: 1,
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 6),
            Text(
              body,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.body
                  .toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  )
                  .copyWith(height: 1.35),
            ),
            if (chips.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  for (final chip in chips)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: palette.colors.subtle,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        chip,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption
                            .toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            )
                            .copyWith(fontFamily: 'monospace', fontSize: 11),
                      ),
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

class _GenericResultRow extends StatelessWidget {
  const _GenericResultRow({
    super.key,
    required this.row,
    required this.fallbackTitle,
    required this.now,
    required this.onTap,
  });

  final Map<String, Object?> row;
  final String fallbackTitle;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final title = _extractGenericTitle(row, fallbackTitle);
    final severity = _nonEmpty(row['severity']) ?? _nonEmpty(row['status']);
    final ts = _extractTimestamp(row);
    final parts = <String>[
      ?severity,
      ?_nonEmpty(row['service_name']),
      if (_nonEmpty(row['hostname']) case final h?) _cleanId(h),
      if (_nonEmpty(row['host']) case final h?) _cleanId(h),
      ?_nonEmpty(row['ip']),
      if (_nonEmpty(row['src_endpoint_ip']) case final src?)
        '$src → ${_nonEmpty(row['dst_endpoint_ip']) ?? ''}'.trim(),
      if (_nonEmpty(row['device_uid']) case final uid?) _cleanId(uid),
    ];
    final seen = <String>{title};
    final subtitle = parts
        .where((p) => p.isNotEmpty && seen.add(p))
        .join(' · ');

    return ShiftRow(
      title: title,
      subtitle: subtitle.isEmpty ? null : subtitle,
      value: ts == null ? null : _clockWithSeconds.format(ts.toLocal()),
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}

/// Full-page Shift log inspector pushed when tapping a log row.
class LogDetailScreen extends StatelessWidget {
  const LogDetailScreen({super.key, required this.row, this.now});

  final Map<String, Object?> row;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final refNow = now ?? DateTime.now();
    final severity = _resolveSeverity(row);
    final tone = _severityTone(palette, severity);
    final body = _extractLogBody(row);
    final ts = _extractTimestamp(row);
    final metadata = _logMetadataEntries(row);
    final payload = _extractNestedPayload(row);
    final payloadJson = _prettyJson.convert(payload.isEmpty ? row : payload);

    return Scaffold(
      key: const ValueKey<String>('log_detail_screen'),
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            _DetailTopBar(
              title: 'Log entry',
              onCopy: () =>
                  _copy(context, _prettyJson.convert(row), 'Copied log JSON'),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                  ShiftSpacing.side,
                  ShiftSpacing.large,
                ),
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      _SeverityPill(label: tone.label, tone: tone),
                      if (ts != null)
                        Text(
                          _relativeAge(ts, refNow),
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                    ],
                  ),
                  if (ts != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      _localFullFormat.format(ts.toLocal()),
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '${_utcFullFormat.format(ts.toUtc())} UTC',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                  const SizedBox(height: ShiftSpacing.medium),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(ShiftSpacing.medium),
                    decoration: BoxDecoration(
                      color: palette.colors.surface,
                      borderRadius: BorderRadius.circular(ShiftRadii.surface),
                      border: Border.all(color: palette.colors.line),
                    ),
                    child: SelectableText(
                      body,
                      key: const ValueKey<String>('log_detail_body'),
                      style: ShiftTypography.body
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(height: 1.45),
                    ),
                  ),
                  if (metadata.isNotEmpty) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    _KeyValueCard(entries: metadata),
                  ],
                  const SizedBox(height: ShiftSpacing.medium),
                  _JsonExpansionCard(
                    tileKey: const ValueKey<String>(
                      'log_detail_attributes_tile',
                    ),
                    title: 'Attributes & resource',
                    subtitle: 'Tap to inspect raw JSON',
                    jsonText: payloadJson,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-page Shift inspector for non-log result rows.
class ResultRowDetailScreen extends StatelessWidget {
  const ResultRowDetailScreen({
    super.key,
    required this.entityLabel,
    required this.row,
    required this.fallbackTitle,
    this.now,
  });

  final String entityLabel;
  final Map<String, Object?> row;
  final String fallbackTitle;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final title = _extractGenericTitle(row, fallbackTitle);
    final entries = <(String, String, String?)>[];
    final sortedKeys = row.keys.toList()..sort();
    for (final key in sortedKeys) {
      final value = row[key];
      if (value == null || value is Map || value is List) continue;
      final str = value.toString().trim();
      if (str.isEmpty) continue;
      entries.add((_humanizeKey(key), _cleanId(str), str));
    }

    return Scaffold(
      key: const ValueKey<String>('result_row_detail_screen'),
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            _DetailTopBar(
              title: _humanizeKey(entityLabel),
              onCopy: () =>
                  _copy(context, _prettyJson.convert(row), 'Copied row JSON'),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                  ShiftSpacing.side,
                  ShiftSpacing.large,
                ),
                children: <Widget>[
                  SelectableText(
                    title,
                    style: ShiftTypography.narrow.pageTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  if (entries.isNotEmpty) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    _KeyValueCard(entries: entries),
                  ],
                  const SizedBox(height: ShiftSpacing.medium),
                  _JsonExpansionCard(
                    tileKey: const ValueKey<String>('result_detail_json_tile'),
                    title: 'Raw JSON',
                    subtitle: 'Tap to inspect raw fields',
                    jsonText: _prettyJson.convert(row),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DetailTopBar extends StatelessWidget {
  const _DetailTopBar({required this.title, required this.onCopy});

  final String title;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        ShiftSpacing.xsmall,
      ),
      child: Row(
        children: <Widget>[
          ShiftCircleButton(
            icon: Icons.chevron_left_rounded,
            tooltip: 'Back',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.heading.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          ShiftCircleButton(
            icon: Icons.copy_rounded,
            tooltip: 'Copy JSON',
            onPressed: onCopy,
          ),
        ],
      ),
    );
  }
}

class _KeyValueCard extends StatelessWidget {
  const _KeyValueCard({required this.entries});

  final List<(String label, String value, String? copyValue)> entries;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.colors.surface,
        borderRadius: BorderRadius.circular(ShiftRadii.surface),
        border: Border.all(color: palette.colors.line),
      ),
      child: Column(
        children: <Widget>[
          for (var i = 0; i < entries.length; i++) ...<Widget>[
            if (i > 0) const ShiftHairlineDivider(indent: 14),
            InkWell(
              onTap: entries[i].$3 == null
                  ? null
                  : () => _copy(
                      context,
                      entries[i].$3!,
                      'Copied ${entries[i].$1}',
                    ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 11,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 96,
                      child: Text(
                        entries[i].$1,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                    Expanded(
                      child: SelectableText(
                        entries[i].$2,
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _JsonExpansionCard extends StatelessWidget {
  const _JsonExpansionCard({
    required this.tileKey,
    required this.title,
    required this.subtitle,
    required this.jsonText,
  });

  final Key tileKey;
  final String title;
  final String subtitle;
  final String jsonText;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: palette.colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.surface),
        side: BorderSide(color: palette.colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: tileKey,
          initiallyExpanded: false,
          tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
          leading: Icon(
            Icons.data_object_rounded,
            size: 20,
            color: palette.colors.muted,
          ),
          title: Text(
            title,
            style: ShiftTypography.body.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
              weightOverride: FontWeight.w500,
            ),
          ),
          subtitle: Text(
            subtitle,
            style: ShiftTypography.caption.toTextStyle(
              color: palette.colors.muted,
              platform: palette.platform,
            ),
          ),
          children: <Widget>[
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () => _copy(context, jsonText, 'Copied JSON'),
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: const Text('Copy JSON'),
              ),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: palette.colors.subtle,
                borderRadius: BorderRadius.circular(ShiftRadii.small),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(
                  jsonText,
                  style: ShiftTypography.caption
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontFamily: 'monospace', height: 1.4),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SeverityPill extends StatelessWidget {
  const _SeverityPill({required this.label, required this.tone});

  final String label;
  final _LogTone tone;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: tone.bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: ShiftTypography.caption
            .toTextStyle(
              color: tone.fg,
              platform: palette.platform,
              weightOverride: FontWeight.w700,
            )
            .copyWith(fontSize: 10, letterSpacing: 0.4),
      ),
    );
  }
}

class _LogTone {
  const _LogTone({required this.label, required this.fg, required this.bg});
  final String label;
  final Color fg;
  final Color bg;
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

bool _isLogRow(Map<String, Object?> row, SentenceQuestion question) {
  if (!question.isCustomEntity && question.kind == QuestionKind.logs) {
    return true;
  }
  return row.containsKey('body') ||
      row.containsKey('raw_body') ||
      row.containsKey('severity_text') ||
      row.containsKey('observed_timestamp') ||
      (row.containsKey('service_name') && row.containsKey('severity_number'));
}

String _resolveSeverity(Map<String, Object?> row) {
  final text = _nonEmpty(row['severity_text']) ?? _nonEmpty(row['severity']);
  if (text != null) return text.toUpperCase();
  final num = asInt(row['severity_number']);
  if (num == null) return 'INFO';
  if (num >= 21) return 'FATAL';
  if (num >= 17) return 'ERROR';
  if (num >= 13) return 'WARN';
  if (num >= 9) return 'INFO';
  if (num >= 5) return 'DEBUG';
  return 'TRACE';
}

_LogTone _severityTone(ShiftPalette palette, String severity) {
  final s = severity.toUpperCase();
  if (s.contains('FATAL') ||
      s.contains('EMERG') ||
      s.contains('CRIT') ||
      s.contains('ERR')) {
    return _LogTone(
      label: s.length > 8 ? 'ERROR' : s,
      fg: palette.status.critical.foreground,
      bg: palette.status.critical.background,
    );
  }
  if (s.contains('WARN')) {
    return _LogTone(
      label: 'WARN',
      fg: palette.status.warning.foreground,
      bg: palette.status.warning.background,
    );
  }
  if (s.contains('DEBUG') || s.contains('TRACE')) {
    return _LogTone(
      label: s.length > 8 ? 'DEBUG' : s,
      fg: palette.colors.muted,
      bg: palette.colors.subtle,
    );
  }
  return _LogTone(
    label: s.length > 8 ? 'INFO' : s,
    fg: palette.colors.brand,
    bg: palette.colors.brand.withValues(alpha: 0.12),
  );
}

String _extractLogSource(Map<String, Object?> row) {
  final parts = <String>[];
  for (final raw in <String?>[
    _nonEmpty(row['service_name']),
    _nonEmpty(row['hostname']) ?? _nonEmpty(row['host']),
    _nonEmpty(row['scope_name']),
  ]) {
    if (raw == null) continue;
    final clean = _cleanId(raw);
    if (!parts.contains(clean)) parts.add(clean);
    if (parts.length == 2) break;
  }
  return parts.join(' · ');
}

String _extractLogBody(Map<String, Object?> row) {
  for (final key in const <String>[
    'body',
    'message',
    'raw_body',
    'summary',
    'event_name',
    'title',
  ]) {
    final val = _nonEmpty(row[key]);
    if (val != null && !isRawSrDeviceId(val)) return val;
  }
  final attrs =
      asJsonMap(row['attributes']) ?? asJsonMap(row['resource_attributes']);
  if (attrs != null && attrs.isNotEmpty) {
    final preview = attrs.entries
        .where((e) => e.value != null && e.value.toString().trim().isNotEmpty)
        .take(4)
        .map((e) => '${e.key}=${e.value}')
        .join(' ');
    if (preview.isNotEmpty) return preview;
  }
  final fallbackName =
      _nonEmpty(row['event_name']) ?? _nonEmpty(row['log_name']);
  if (fallbackName != null) return fallbackName;
  return '(empty log message)';
}

List<String> _extractLogChips(Map<String, Object?> row, String body) {
  final chips = <String>[];
  void addChip(String label, String? raw) {
    if (chips.length >= 3 || raw == null || raw.isEmpty) return;
    if (body.contains('$label=$raw') ||
        (raw.length >= 6 && body.contains(raw))) {
      return;
    }
    chips.add('$label=${_truncate(raw, 28)}');
  }

  final attrs = asJsonMap(row['attributes']);
  if (attrs != null) {
    for (final entry in attrs.entries) {
      if (chips.length >= 3) break;
      final v = entry.value;
      if (v == null || v is Map || v is List) continue;
      final s = v.toString().trim();
      if (s.isEmpty) continue;
      addChip(entry.key, s);
    }
  }
  addChip('host', _nonEmpty(row['host']) ?? _nonEmpty(row['hostname']));
  addChip('trace_id', _shortHex(_nonEmpty(row['trace_id'])));
  return chips;
}

List<(String, String, String?)> _logMetadataEntries(Map<String, Object?> row) {
  final entries = <(String, String, String?)>[];
  void add(String label, Object? raw, {bool copyable = false}) {
    final s = _nonEmpty(raw);
    if (s == null) return;
    entries.add((label, _cleanId(s), copyable ? s : null));
  }

  add('Service', row['service_name']);
  add('Host', row['hostname'] ?? row['host']);
  add('Scope', row['scope_name']);
  final sevText = _resolveSeverity(row);
  final sevNum = asInt(row['severity_number']);
  entries.add((
    'Severity',
    sevNum != null ? '$sevText ($sevNum)' : sevText,
    null,
  ));
  add('Trace ID', row['trace_id'], copyable: true);
  add('Span ID', row['span_id'], copyable: true);
  add('Device', row['device_hostname'] ?? row['device_uid'], copyable: true);
  add('Event name', row['event_name']);
  return entries;
}

Map<String, Object?> _extractNestedPayload(Map<String, Object?> row) {
  final out = <String, Object?>{};
  for (final key in const <String>[
    'attributes',
    'resource_attributes',
    'metadata',
    'unmapped',
    'raw_data',
  ]) {
    final v = row[key];
    if (v == null) continue;
    if (v is Map && v.isNotEmpty) {
      out[key] = v;
    } else if (v is List && v.isNotEmpty) {
      out[key] = v;
    } else if (v is String && v.trim().isNotEmpty) {
      out[key] = v.trim();
    }
  }
  return out;
}

String _extractGenericTitle(Map<String, Object?> row, String fallback) {
  for (final key in const <String>[
    'title',
    'body',
    'message',
    'hostname',
    'if_name',
    'display_name',
    'name',
    'service_name',
    'id',
  ]) {
    final val = _nonEmpty(row[key]);
    if (val != null) return _cleanId(val);
  }
  return fallback;
}

DateTime? _extractTimestamp(Map<String, Object?> row) =>
    asDateTime(row['timestamp']) ??
    asDateTime(row['observed_timestamp']) ??
    asDateTime(row['time']) ??
    asDateTime(row['triggered_at']) ??
    asDateTime(row['last_seen']);

String _relativeAge(DateTime ts, DateTime now) {
  final diff = now.toUtc().difference(ts.toUtc());
  if (diff.isNegative || diff.inSeconds < 60) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 48) return '${diff.inHours}h ago';
  return '${diff.inDays}d ago';
}

String _cleanId(String raw) =>
    isRawSrDeviceId(raw) ? formatShortDeviceId(raw) : raw;

String? _shortHex(String? raw) {
  if (raw == null) return null;
  return raw.length > 12 ? '${raw.substring(0, 12)}…' : raw;
}

String _truncate(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max - 1)}…';

String? _nonEmpty(Object? value) {
  final s = value?.toString().trim();
  return (s == null || s.isEmpty) ? null : s;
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

void _copy(BuildContext context, String text, String message) {
  unawaited(Clipboard.setData(ClipboardData(text: text)));
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
  );
}
