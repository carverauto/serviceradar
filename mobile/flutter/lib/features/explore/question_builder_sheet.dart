import 'package:material_ui/material_ui.dart';

import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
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

enum _BuilderSlot { subject, conditions, time }

/// Interactive no-SRQL sentence builder sheet backed by [SentenceQuestion],
/// matching the Shift pill-sentence token + picker + sticky CTA bar layout.
class QuestionBuilderSheet extends StatefulWidget {
  const QuestionBuilderSheet({
    super.key,
    required this.initialQuestion,
    this.resultCount,
    this.now,
    this.isStarred = false,
    this.onToggleStar,
  });

  final SentenceQuestion initialQuestion;
  final int? resultCount;
  final DateTime? now;
  final bool isStarred;
  final ValueChanged<SentenceQuestion>? onToggleStar;

  static Future<SentenceQuestion?> show(
    BuildContext context, {
    required SentenceQuestion initialQuestion,
    int? resultCount,
    DateTime? now,
    bool isStarred = false,
    ValueChanged<SentenceQuestion>? onToggleStar,
  }) {
    return showModalBottomSheet<SentenceQuestion>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => QuestionBuilderSheet(
        initialQuestion: initialQuestion,
        resultCount: resultCount,
        now: now,
        isStarred: isStarred,
        onToggleStar: onToggleStar,
      ),
    );
  }

  @override
  State<QuestionBuilderSheet> createState() => _QuestionBuilderSheetState();
}

class _QuestionBuilderSheetState extends State<QuestionBuilderSheet> {
  late SentenceQuestion _draft;
  late bool _starred;
  _BuilderSlot _activeSlot = _BuilderSlot.conditions;
  final TextEditingController _filterController = TextEditingController();
  String _filterQuery = '';

  static const List<(String shortLabel, String longLabel, String token)>
  _timePresets = <(String, String, String)>[
    ('30m', 'last 30 min', 'time:last_30m'),
    ('1h', 'last hour', 'time:last_1h'),
    ('6h', 'last 6 hours', 'time:last_6h'),
    ('24h', 'last 24 hours', 'time:last_24h'),
    ('7d', 'last 7 days', 'time:last_7d'),
    ('30d', 'last 30 days', 'time:last_30d'),
  ];

  @override
  void initState() {
    super.initState();
    _draft = widget.initialQuestion;
    _starred = widget.isStarred;
  }

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  void _setSlot(_BuilderSlot slot) {
    setState(() {
      _activeSlot = slot;
      _filterController.clear();
      _filterQuery = '';
    });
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

  bool _isConditionSelected(String key, QuestionCondition cond) {
    final existing = _draft.conditions[key];
    if (existing == null) return false;
    if (existing.values.length != cond.values.length) return false;
    for (var i = 0; i < existing.values.length; i++) {
      if (existing.values[i] != cond.values[i]) return false;
    }
    return true;
  }

  void _toggleCondition(String key, QuestionCondition cond) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions);
    if (_isConditionSelected(key, cond)) {
      next.remove(key);
    } else {
      next[key] = cond;
    }
    setState(() => _draft = _draft.copyWith(conditions: next));
  }

  void _removeCondition(String key) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions)
      ..remove(key);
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

  String _subjectTokenLabel() {
    final raw = _draft.kind.wireName;
    if (raw.isEmpty) return 'Items';
    return '${raw[0].toUpperCase()}${raw.substring(1)}';
  }

  String _timeTokenLabel() {
    final current = _draft.time;
    if (current == null) return 'any time';
    for (final preset in _timePresets) {
      if (preset.$3 == current) return preset.$2;
    }
    return current.replaceFirst('time:', '').replaceAll('_', ' ');
  }

  String _viewModeLabel(QuestionViewMode mode) => switch (mode) {
    QuestionViewMode.list => 'List',
    QuestionViewMode.group => 'Groups',
    QuestionViewMode.time => 'By time',
  };

  IconData _viewModeIcon(QuestionViewMode mode) => switch (mode) {
    QuestionViewMode.list => Icons.view_agenda_outlined,
    QuestionViewMode.group => Icons.bar_chart_rounded,
    QuestionViewMode.time => Icons.schedule_rounded,
  };

  List<(String key, String label, String meta, QuestionCondition cond)>
  _availableFacets() {
    return switch (_draft.kind) {
      QuestionKind.logs => const [
        (
          'level',
          'Errors only',
          'Severity',
          QuestionCondition(values: ['error']),
        ),
        (
          'level',
          'Warnings only',
          'Severity',
          QuestionCondition(values: ['warning']),
        ),
        (
          'text',
          'Contains "timeout"',
          'Message',
          QuestionCondition(values: ['timeout']),
        ),
      ],
      QuestionKind.alerts => const [
        (
          'severity',
          'Critical',
          'Severity',
          QuestionCondition(values: ['critical']),
        ),
        ('state', 'Open', 'Status', QuestionCondition(values: ['open'])),
      ],
      QuestionKind.cameras => const [
        (
          'state',
          'Offline',
          'Availability',
          QuestionCondition(values: ['offline']),
        ),
        (
          'maker',
          'Vendor filter',
          'Manufacturer',
          QuestionCondition(values: ['Generic']),
        ),
      ],
      QuestionKind.ports => const [
        (
          'state',
          'Down (admin up)',
          'Link state',
          QuestionCondition(values: ['down']),
        ),
      ],
      QuestionKind.devices => const [
        (
          'state',
          'Offline',
          'Availability',
          QuestionCondition(values: ['offline']),
        ),
        (
          'added',
          'Added in 7 days',
          'Inventory',
          QuestionCondition(values: ['week']),
        ),
      ],
      QuestionKind.events => const [
        (
          'severity',
          'High and above',
          'Severity',
          QuestionCondition(values: ['high']),
        ),
      ],
      QuestionKind.agents => const [
        (
          'state',
          'Not connected',
          'Connection',
          QuestionCondition(values: ['offline']),
        ),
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
    final media = MediaQuery.of(context);
    final maxHeight = media.size.height * 0.78;

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: palette.colors.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const SizedBox(height: 10),
            Center(
              child: Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: palette.colors.outline.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 12),

            // Horizontal pill sentence token strip matching approved mockup.
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              child: Row(
                children: <Widget>[
                  _SentenceTokenPill(
                    label: _subjectTokenLabel(),
                    active: _activeSlot == _BuilderSlot.subject,
                    onTap: () => _setSlot(_BuilderSlot.subject),
                  ),
                  if (_draft.conditions.isNotEmpty ||
                      _draft.extra.isNotEmpty) ...<Widget>[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        'from',
                        style: ShiftTypography.body
                            .toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            )
                            .copyWith(fontWeight: FontWeight.w500),
                      ),
                    ),
                    for (final entry in _draft.conditions.entries) ...<Widget>[
                      _SentenceTokenPill(
                        key: ValueKey<String>('builder_chip_${entry.key}'),
                        label: entry.value.values.join(', '),
                        active: _activeSlot == _BuilderSlot.conditions,
                        onTap: () => _setSlot(_BuilderSlot.conditions),
                      ),
                      const SizedBox(width: 8),
                    ],
                    if (_draft.extra.isNotEmpty) ...<Widget>[
                      _SentenceTokenPill(
                        key: const ValueKey<String>('builder_extra_chip'),
                        label:
                            '${_draft.extra.length} more condition${_draft.extra.length == 1 ? '' : 's'}',
                        active: _activeSlot == _BuilderSlot.conditions,
                        onTap: () => _setSlot(_BuilderSlot.conditions),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ] else
                    const SizedBox(width: 8),
                  _SentenceTokenPill(
                    label: _timeTokenLabel(),
                    active: _activeSlot == _BuilderSlot.time,
                    onTap: () => _setSlot(_BuilderSlot.time),
                  ),
                  const SizedBox(width: 8),
                  _AddTokenButton(
                    key: const ValueKey<String>('builder_add_token_button'),
                    onTap: () => _setSlot(_BuilderSlot.conditions),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 12),
            const ShiftHairlineDivider(indent: 0),

            // Picker header row.
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side - 6,
                8,
                ShiftSpacing.small,
                6,
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.chevron_left_rounded,
                    size: 20,
                    color: palette.colors.muted,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    switch (_activeSlot) {
                      _BuilderSlot.subject => 'Subject',
                      _BuilderSlot.conditions => 'Conditions',
                      _BuilderSlot.time => 'Time',
                    },
                    style: ShiftTypography.heading
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontWeight: FontWeight.w700),
                  ),
                  const Spacer(),
                  Text(
                    switch (_activeSlot) {
                      _BuilderSlot.subject => 'Choose one',
                      _BuilderSlot.conditions => 'Tap to toggle',
                      _BuilderSlot.time => 'Window ending now',
                    },
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  PopupMenuButton<String>(
                    key: const ValueKey<String>('builder_more_menu'),
                    tooltip: 'More options',
                    icon: Icon(
                      Icons.more_horiz_rounded,
                      size: 20,
                      color: palette.colors.muted,
                    ),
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
            ),

            // Outlined pill search field matching mockup.
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                0,
                ShiftSpacing.side,
                10,
              ),
              child: Container(
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: palette.colors.surface,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: palette.colors.outline.withValues(alpha: 0.55),
                  ),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.search_rounded,
                      size: 18,
                      color: palette.colors.muted,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _filterController,
                        onChanged: (v) => setState(
                          () => _filterQuery = v.trim().toLowerCase(),
                        ),
                        style: ShiftTypography.body.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                        decoration: InputDecoration(
                          hintText: switch (_activeSlot) {
                            _BuilderSlot.subject => 'Filter subjects',
                            _BuilderSlot.conditions => 'Name or filter',
                            _BuilderSlot.time => 'Filter time windows',
                          },
                          hintStyle: ShiftTypography.body.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                          filled: false,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // Picker options list with square-rounded checkboxes.
            Flexible(child: _buildPickerList(palette)),

            // Hidden semantics/key hook for sentence preview text.
            Offstage(
              child: Text(
                _draft.describe(now: widget.now),
                key: const ValueKey<String>('builder_preview_sentence'),
              ),
            ),

            // Sticky bottom action bar: star circle + view pill + brand-green CTA.
            const ShiftHairlineDivider(indent: 0),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                12,
                ShiftSpacing.side,
                12,
              ),
              child: Row(
                children: <Widget>[
                  Material(
                    color: palette.colors.subtle,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () {
                        setState(() => _starred = !_starred);
                        widget.onToggleStar?.call(_draft);
                      },
                      customBorder: const CircleBorder(),
                      child: SizedBox(
                        width: 46,
                        height: 46,
                        child: Icon(
                          _starred
                              ? Icons.star_rounded
                              : Icons.star_outline_rounded,
                          size: 22,
                          color: _starred
                              ? palette.status.warning.foreground
                              : palette.colors.ink,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  PopupMenuButton<QuestionViewMode>(
                    initialValue: _draft.view.mode,
                    onSelected: _setViewMode,
                    itemBuilder: (_) =>
                        const <PopupMenuEntry<QuestionViewMode>>[
                          PopupMenuItem<QuestionViewMode>(
                            key: ValueKey<String>('builder_view_list'),
                            value: QuestionViewMode.list,
                            child: Text('List'),
                          ),
                          PopupMenuItem<QuestionViewMode>(
                            key: ValueKey<String>('builder_view_group'),
                            value: QuestionViewMode.group,
                            child: Text('Groups'),
                          ),
                          PopupMenuItem<QuestionViewMode>(
                            key: ValueKey<String>('builder_view_time'),
                            value: QuestionViewMode.time,
                            child: Text('By time'),
                          ),
                        ],
                    child: Container(
                      height: 46,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      decoration: BoxDecoration(
                        color: palette.colors.subtle,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            _viewModeIcon(_draft.view.mode),
                            size: 18,
                            color: palette.colors.ink,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _viewModeLabel(_draft.view.mode),
                            style: ShiftTypography.label
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SizedBox(
                      height: 46,
                      child: FilledButton(
                        key: const ValueKey<String>('builder_show_button'),
                        onPressed: () => Navigator.of(context).pop(_draft),
                        style: FilledButton.styleFrom(
                          backgroundColor: palette.colors.brandFill,
                          foregroundColor: palette.colors.onBrand,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                        ),
                        child: Text(
                          ctaLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPickerList(ShiftPalette palette) {
    final rows = <Widget>[];

    switch (_activeSlot) {
      case _BuilderSlot.subject:
        for (final kind in QuestionKind.values) {
          final label =
              '${kind.wireName[0].toUpperCase()}${kind.wireName.substring(1)}';
          if (_filterQuery.isNotEmpty &&
              !label.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_kind_${kind.wireName}'),
              title: label,
              meta: nounForQuestionKind(kind),
              selected: _draft.kind == kind,
              onTap: () => _setKind(kind),
            ),
          );
        }
      case _BuilderSlot.conditions:
        // Active condition entries not covered by preset facets.
        for (final entry in _draft.conditions.entries) {
          final label = '${entry.key}: ${entry.value.values.join(', ')}';
          final isPreset = _availableFacets().any(
            (f) => f.$1 == entry.key && _isConditionSelected(f.$1, f.$4),
          );
          if (isPreset) continue;
          if (_filterQuery.isNotEmpty &&
              !label.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          rows.add(
            _CheckboxPickerRow(
              title: label,
              meta: 'Active filter',
              selected: true,
              onTap: () => _removeCondition(entry.key),
            ),
          );
        }
        if (_draft.extra.isNotEmpty) {
          rows.add(
            _CheckboxPickerRow(
              title:
                  '${_draft.extra.length} extra filter${_draft.extra.length == 1 ? '' : 's'}',
              meta: 'Preserved',
              selected: true,
              onTap: () => setState(
                () => _draft = _draft.copyWith(extra: const <String>[]),
              ),
            ),
          );
        }
        for (final facet in _availableFacets()) {
          if (_filterQuery.isNotEmpty &&
              !facet.$2.toLowerCase().contains(_filterQuery) &&
              !facet.$3.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          final selected = _isConditionSelected(facet.$1, facet.$4);
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_add_${facet.$1}_${facet.$2}'),
              title: facet.$2,
              meta: facet.$3,
              selected: selected,
              onTap: () => _toggleCondition(facet.$1, facet.$4),
            ),
          );
        }
      case _BuilderSlot.time:
        for (final preset in _timePresets) {
          if (_filterQuery.isNotEmpty &&
              !preset.$2.toLowerCase().contains(_filterQuery) &&
              !preset.$1.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_time_${preset.$1}'),
              title: preset.$2,
              meta: preset.$1,
              selected: _draft.time == preset.$3,
              onTap: () =>
                  setState(() => _draft = _draft.copyWith(time: preset.$3)),
            ),
          );
        }
        if (_filterQuery.isEmpty || 'any time'.contains(_filterQuery)) {
          rows.add(
            _CheckboxPickerRow(
              key: const ValueKey<String>('builder_time_any'),
              title: 'Any time',
              meta: 'All history',
              selected: _draft.time == null,
              onTap: () =>
                  setState(() => _draft = _draft.copyWith(clearTime: true)),
            ),
          );
        }
    }

    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(ShiftSpacing.large),
        child: Text(
          'No matching options',
          textAlign: TextAlign.center,
          style: ShiftTypography.detail.toTextStyle(
            color: palette.colors.muted,
            platform: palette.platform,
          ),
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: rows.length,
      separatorBuilder: (_, _) => const ShiftHairlineDivider(indent: 54),
      itemBuilder: (_, index) => rows[index],
    );
  }
}

class _SentenceTokenPill extends StatelessWidget {
  const _SentenceTokenPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: active ? palette.colors.surface : palette.colors.subtle,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: active
            ? BorderSide(color: palette.colors.ink, width: 1.5)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Text(
            label,
            style: ShiftTypography.body
                .toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ),
    );
  }
}

class _AddTokenButton extends StatelessWidget {
  const _AddTokenButton({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: palette.colors.subtle,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 42,
          height: 40,
          child: Icon(Icons.add_rounded, size: 20, color: palette.colors.brand),
        ),
      ),
    );
  }
}

class _CheckboxPickerRow extends StatelessWidget {
  const _CheckboxPickerRow({
    super.key,
    required this.title,
    required this.meta,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String meta;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 13,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: selected ? palette.colors.ink : Colors.transparent,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: selected
                      ? palette.colors.ink
                      : palette.colors.outline.withValues(alpha: 0.7),
                  width: 1.5,
                ),
              ),
              child: selected
                  ? Icon(
                      Icons.check_rounded,
                      size: 16,
                      color: palette.colors.surface,
                    )
                  : null,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.body
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w500),
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            Text(
              meta,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
