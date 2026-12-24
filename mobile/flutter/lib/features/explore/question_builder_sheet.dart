import 'package:material_ui/material_ui.dart';

import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import 'explore_models.dart';
import 'srql_escape_sheet.dart';

/// Closed header showing tappable underlined sentence words,
/// `Change (N conditions)`, and a `Star` toggle button.
class SentenceQuestionClosedBar extends StatelessWidget {
  const SentenceQuestionClosedBar({
    super.key,
    required this.question,
    required this.isStarred,
    required this.onEdit,
    required this.onToggleStar,
    required this.onOpenSrql,
    this.now,
  });

  final SentenceQuestion question;
  final bool isStarred;
  final VoidCallback onEdit;
  final VoidCallback onToggleStar;
  final VoidCallback onOpenSrql;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final conditionCount =
        question.conditions.length +
        question.extra.length +
        (question.time != null ? 1 : 0);
    final sentence = question.describe(now: now);

    return Container(
      key: const ValueKey<String>('question_closed_bar'),
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.small,
        ShiftSpacing.medium,
      ),
      decoration: BoxDecoration(
        color: palette.colors.surface,
        border: Border(bottom: BorderSide(color: palette.colors.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: InkWell(
                  key: const ValueKey<String>('question_sentence_tap'),
                  onTap: onEdit,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      sentence,
                      style: ShiftTypography.narrow.sentenceWord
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
              IconButton(
                key: const ValueKey<String>('question_star_button'),
                tooltip: isStarred
                    ? 'Remove from Your questions'
                    : 'Save question',
                onPressed: onToggleStar,
                icon: Icon(
                  isStarred ? Icons.star_rounded : Icons.star_outline_rounded,
                  color: isStarred
                      ? palette.status.warning.foreground
                      : palette.colors.muted,
                ),
              ),
              PopupMenuButton<String>(
                key: const ValueKey<String>('question_more_menu'),
                tooltip: 'More options',
                onSelected: (value) {
                  if (value == 'srql') onOpenSrql();
                },
                itemBuilder: (_) => const <PopupMenuEntry<String>>[
                  PopupMenuItem<String>(
                    value: 'srql',
                    child: Text('This question as SRQL'),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: ShiftSpacing.small),
          OutlinedButton.icon(
            key: const ValueKey<String>('question_change_button'),
            onPressed: onEdit,
            icon: const Icon(Icons.tune_rounded, size: 16),
            label: Text(
              'Change ($conditionCount condition${conditionCount == 1 ? '' : 's'})',
            ),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.medium,
                vertical: 6,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Interactive no-SRQL sentence builder sheet backed by [SentenceQuestion].
class QuestionBuilderSheet extends StatefulWidget {
  const QuestionBuilderSheet({
    super.key,
    required this.initialQuestion,
    this.resultCount,
    this.now,
  });

  final SentenceQuestion initialQuestion;
  final int? resultCount;
  final DateTime? now;

  static Future<SentenceQuestion?> show(
    BuildContext context, {
    required SentenceQuestion initialQuestion,
    int? resultCount,
    DateTime? now,
  }) {
    return showModalBottomSheet<SentenceQuestion>(
      context: context,
      isScrollControlled: true,
      builder: (_) => QuestionBuilderSheet(
        initialQuestion: initialQuestion,
        resultCount: resultCount,
        now: now,
      ),
    );
  }

  @override
  State<QuestionBuilderSheet> createState() => _QuestionBuilderSheetState();
}

class _QuestionBuilderSheetState extends State<QuestionBuilderSheet> {
  late SentenceQuestion _draft;

  static const List<(String label, String token)> _timePresets =
      <(String, String)>[
        ('30m', 'time:last_30m'),
        ('1h', 'time:last_1h'),
        ('6h', 'time:last_6h'),
        ('24h', 'time:last_24h'),
        ('7d', 'time:last_7d'),
        ('30d', 'time:last_30d'),
      ];

  @override
  void initState() {
    super.initState();
    _draft = widget.initialQuestion;
  }

  void _setKind(QuestionKind kind) {
    setState(() {
      _draft = SentenceQuestion(
        kind: kind,
        time: _draft.time,
        view: const QuestionView.list(),
        extra: _draft.extra,
      );
    });
  }

  void _removeCondition(String key) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions)
      ..remove(key);
    setState(() => _draft = _draft.copyWith(conditions: next));
  }

  void _addCondition(String key, QuestionCondition cond) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions)
      ..[key] = cond;
    setState(() => _draft = _draft.copyWith(conditions: next));
  }

  void _setViewMode(QuestionViewMode mode) {
    final nextView = switch (mode) {
      QuestionViewMode.list => const QuestionView.list(),
      QuestionViewMode.group => QuestionView.group(
        _defaultGroupBy(_draft.kind),
      ),
      QuestionViewMode.time => const QuestionView.time('1h'),
    };
    setState(() => _draft = _draft.copyWith(view: nextView));
  }

  String _defaultGroupBy(QuestionKind kind) => switch (kind) {
    QuestionKind.logs => 'level',
    QuestionKind.alerts => 'device',
    QuestionKind.cameras => 'maker',
    QuestionKind.ports => 'if_name',
    QuestionKind.devices => 'type',
    QuestionKind.events => 'severity',
    QuestionKind.agents => 'status',
  };

  List<(String key, String label, QuestionCondition defaultCond)>
  _availableFacets() {
    return switch (_draft.kind) {
      QuestionKind.logs => const [
        ('level', 'Errors only', QuestionCondition(values: ['error'])),
        ('level', 'Warnings only', QuestionCondition(values: ['warning'])),
        ('text', 'Contains "timeout"', QuestionCondition(values: ['timeout'])),
      ],
      QuestionKind.alerts => const [
        ('severity', 'Critical', QuestionCondition(values: ['critical'])),
        ('state', 'Open', QuestionCondition(values: ['open'])),
      ],
      QuestionKind.cameras => const [
        ('state', 'Offline', QuestionCondition(values: ['offline'])),
        ('maker', 'Vendor filter', QuestionCondition(values: ['Generic'])),
      ],
      QuestionKind.ports => const [
        ('state', 'Down (admin up)', QuestionCondition(values: ['down'])),
      ],
      QuestionKind.devices => const [
        ('state', 'Offline', QuestionCondition(values: ['offline'])),
        ('added', 'Added in 7 days', QuestionCondition(values: ['week'])),
      ],
      QuestionKind.events => const [
        ('severity', 'High and above', QuestionCondition(values: ['high'])),
      ],
      QuestionKind.agents => const [
        ('state', 'Not connected', QuestionCondition(values: ['offline'])),
      ],
    };
  }

  Future<void> _openSrqlSheet() async {
    final updated = await SrqlEscapeSheet.show(context, question: _draft);
    if (!mounted || updated == null) return;
    setState(() => _draft = updated);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final noun = nounForQuestionKind(_draft.kind);
    final ctaLabel = widget.resultCount != null
        ? 'Show ${widget.resultCount} $noun'
        : 'Show $noun';

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          ShiftSpacing.medium,
          ShiftSpacing.side,
          ShiftSpacing.large,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Edit question',
                    style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  key: const ValueKey<String>('builder_more_menu'),
                  onSelected: (v) {
                    if (v == 'srql') _openSrqlSheet();
                  },
                  itemBuilder: (_) => const <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'srql',
                      child: Text('This question as SRQL'),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.small),
            Text(
              _draft.describe(now: widget.now),
              key: const ValueKey<String>('builder_preview_sentence'),
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Subject',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.small,
              runSpacing: ShiftSpacing.small,
              children: <Widget>[
                for (final kind in QuestionKind.values)
                  ChoiceChip(
                    key: ValueKey<String>('builder_kind_${kind.wireName}'),
                    label: Text(kind.wireName),
                    selected: _draft.kind == kind,
                    showCheckmark: false,
                    onSelected: (_) => _setKind(kind),
                    shape: const StadiumBorder(),
                  ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Conditions',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.small,
              runSpacing: ShiftSpacing.small,
              children: <Widget>[
                for (final entry in _draft.conditions.entries)
                  InputChip(
                    key: ValueKey<String>('builder_chip_${entry.key}'),
                    label: Text(
                      '${entry.key}: ${entry.value.values.join(', ')}',
                    ),
                    onDeleted: () => _removeCondition(entry.key),
                    shape: const StadiumBorder(),
                  ),
                if (_draft.extra.isNotEmpty)
                  InputChip(
                    key: const ValueKey<String>('builder_extra_chip'),
                    label: Text(
                      '${_draft.extra.length} more condition${_draft.extra.length == 1 ? '' : 's'}',
                    ),
                    onDeleted: () => setState(
                      () => _draft = _draft.copyWith(extra: const []),
                    ),
                    shape: const StadiumBorder(),
                  ),
                for (final facet in _availableFacets())
                  ActionChip(
                    key: ValueKey<String>(
                      'builder_add_${facet.$1}_${facet.$2}',
                    ),
                    avatar: const Icon(Icons.add_rounded, size: 16),
                    label: Text(facet.$2),
                    onPressed: () => _addCondition(facet.$1, facet.$3),
                    shape: const StadiumBorder(),
                  ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Time',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.small,
              runSpacing: ShiftSpacing.small,
              children: <Widget>[
                for (final preset in _timePresets)
                  ChoiceChip(
                    key: ValueKey<String>('builder_time_${preset.$1}'),
                    label: Text(preset.$1),
                    selected: _draft.time == preset.$2,
                    showCheckmark: false,
                    onSelected: (_) => setState(
                      () => _draft = _draft.copyWith(time: preset.$2),
                    ),
                    shape: const StadiumBorder(),
                  ),
                ChoiceChip(
                  key: const ValueKey<String>('builder_time_any'),
                  label: const Text('Any time'),
                  selected: _draft.time == null,
                  showCheckmark: false,
                  onSelected: (_) =>
                      setState(() => _draft = _draft.copyWith(clearTime: true)),
                  shape: const StadiumBorder(),
                ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Show as',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.small,
              children: <Widget>[
                ChoiceChip(
                  key: const ValueKey<String>('builder_view_list'),
                  label: const Text('List'),
                  selected: _draft.view.mode == QuestionViewMode.list,
                  showCheckmark: false,
                  onSelected: (_) => _setViewMode(QuestionViewMode.list),
                  shape: const StadiumBorder(),
                ),
                ChoiceChip(
                  key: const ValueKey<String>('builder_view_group'),
                  label: const Text('Groups'),
                  selected: _draft.view.mode == QuestionViewMode.group,
                  showCheckmark: false,
                  onSelected: (_) => _setViewMode(QuestionViewMode.group),
                  shape: const StadiumBorder(),
                ),
                ChoiceChip(
                  key: const ValueKey<String>('builder_view_time'),
                  label: const Text('By time'),
                  selected: _draft.view.mode == QuestionViewMode.time,
                  showCheckmark: false,
                  onSelected: (_) => _setViewMode(QuestionViewMode.time),
                  shape: const StadiumBorder(),
                ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.large),
            FilledButton(
              key: const ValueKey<String>('builder_show_button'),
              onPressed: () => Navigator.of(context).pop(_draft),
              child: Text(ctaLabel),
            ),
          ],
        ),
      ),
    );
  }
}
