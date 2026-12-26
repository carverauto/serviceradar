import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/srql_result.dart';
import '../../core/queries/query_builder.dart';
import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import 'explore_models.dart';
import 'srql_escape_sheet.dart';

enum _BuilderSlot { subject, conditions, addFilter, time, sort, limit }

enum _FilterOp {
  eq('=', ':'),
  neq('!=', '!:'),
  contains('contains', ':'),
  gt('>', ':>'),
  gte('>=', ':>='),
  lt('<', ':<'),
  lte('<=', ':<=');

  const _FilterOp(this.label, this.syntax);
  final String label;
  final String syntax;
}

/// Interactive web-style SRQL query builder adapted to Shift mobile.
///
/// Keeps full compatibility with [SentenceQuestion] while supporting server
/// catalog metadata (`/api/srql/catalog`), built-in fallbacks for core
/// ServiceRadar entities, a live editable SRQL bar, removable/editable filter
/// pills, and a working `+` filter composer.
class QuestionBuilderSheet extends StatefulWidget {
  const QuestionBuilderSheet({
    super.key,
    required this.initialQuestion,
    this.resultCount,
    this.now,
    this.isStarred,
    this.onToggleStar,
    this.catalog,
    this.loadCatalog,
  });

  final SentenceQuestion initialQuestion;
  final int? resultCount;
  final DateTime? now;
  final bool Function(SentenceQuestion question)? isStarred;
  final ValueChanged<SentenceQuestion>? onToggleStar;
  final SrqlCatalog? catalog;
  final Future<SrqlCatalog?> Function()? loadCatalog;

  static Future<SentenceQuestion?> show(
    BuildContext context, {
    required SentenceQuestion initialQuestion,
    int? resultCount,
    DateTime? now,
    bool Function(SentenceQuestion question)? isStarred,
    ValueChanged<SentenceQuestion>? onToggleStar,
    SrqlCatalog? catalog,
    Future<SrqlCatalog?> Function()? loadCatalog,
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
        catalog: catalog,
        loadCatalog: loadCatalog,
      ),
    );
  }

  @override
  State<QuestionBuilderSheet> createState() => _QuestionBuilderSheetState();
}

class _QuestionBuilderSheetState extends State<QuestionBuilderSheet> {
  late SentenceQuestion _draft;
  late List<SrqlEntityCatalogEntry> _entities;
  _BuilderSlot _activeSlot = _BuilderSlot.conditions;
  final TextEditingController _filterController = TextEditingController();
  final TextEditingController _srqlController = TextEditingController();
  final TextEditingController _fieldController = TextEditingController();
  final TextEditingController _valueController = TextEditingController();
  String _filterQuery = '';
  String? _srqlError;
  bool _copiedSrql = false;

  _FilterOp _selectedOp = _FilterOp.eq;
  int? _editingExtraIndex;
  String _sortDir = 'desc';

  static const List<(String shortLabel, String longLabel, String token)>
  _timePresets = <(String, String, String)>[
    ('15m', 'last 15 min', 'time:last_15m'),
    ('30m', 'last 30 min', 'time:last_30m'),
    ('1h', 'last hour', 'time:last_1h'),
    ('6h', 'last 6 hours', 'time:last_6h'),
    ('24h', 'last 24 hours', 'time:last_24h'),
    ('7d', 'last 7 days', 'time:last_7d'),
    ('30d', 'last 30 days', 'time:last_30d'),
  ];

  static const List<int> _limitPresets = <int>[25, 50, 100, 250, 500];

  @override
  void initState() {
    super.initState();
    _draft = widget.initialQuestion;
    _entities = _mergeCatalog(widget.catalog);
    _srqlController.text = _draft.toSrql();
    _syncSortDirFromDraft();
    _seedDefaultComposerField();
    if (widget.catalog == null && widget.loadCatalog != null) {
      unawaited(_fetchCatalog());
    }
  }

  @override
  void dispose() {
    _filterController.dispose();
    _srqlController.dispose();
    _fieldController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  Future<void> _fetchCatalog() async {
    try {
      final loaded = await widget.loadCatalog?.call();
      if (!mounted || loaded == null || loaded.entities.isEmpty) return;
      setState(() {
        _entities = _mergeCatalog(loaded);
        if (_fieldController.text.trim().isEmpty) {
          _seedDefaultComposerField();
        }
      });
    } catch (_) {
      // Fallback catalog remains active on error.
    }
  }

  List<SrqlEntityCatalogEntry> _mergeCatalog(SrqlCatalog? remote) {
    final byName = <String, SrqlEntityCatalogEntry>{
      for (final entry in _fallbackCatalog) entry.name: entry,
    };
    if (remote != null) {
      for (final entry in remote.entities) {
        if (entry.name.isEmpty) continue;
        final fallback = byName[entry.name];
        byName[entry.name] = SrqlEntityCatalogEntry(
          name: entry.name,
          label: entry.label ?? fallback?.label,
          fields: entry.fields.isNotEmpty
              ? entry.fields
              : (fallback?.fields ?? const <String>[]),
          knownValues: entry.knownValues.isNotEmpty
              ? entry.knownValues
              : (fallback?.knownValues ?? const <String, List<String>>{}),
          defaultTime: entry.defaultTime ?? fallback?.defaultTime,
          defaultSortField:
              entry.defaultSortField ?? fallback?.defaultSortField,
          defaultSortDir: entry.defaultSortDir ?? fallback?.defaultSortDir,
          defaultFilterField:
              entry.defaultFilterField ?? fallback?.defaultFilterField,
          description: entry.description ?? fallback?.description,
        );
      }
    }
    return byName.values.toList(growable: false);
  }

  SrqlEntityCatalogEntry get _currentEntry {
    final name = _draft.sourceEntity;
    for (final entry in _entities) {
      if (entry.name == name) return entry;
    }
    return SrqlEntityCatalogEntry(name: name);
  }

  void _syncSortDirFromDraft() {
    final sort = _draft.sort;
    if (sort != null && sort.endsWith(':asc')) {
      _sortDir = 'asc';
    } else if (sort != null && sort.endsWith(':desc')) {
      _sortDir = 'desc';
    } else {
      _sortDir = _currentEntry.defaultSortDir ?? 'desc';
    }
  }

  void _seedDefaultComposerField() {
    final entry = _currentEntry;
    final defaultField =
        entry.defaultFilterField ??
        (entry.fields.isNotEmpty ? entry.fields.first : '');
    _fieldController.text = defaultField;
  }

  void _updateDraft(SentenceQuestion next) {
    final srql = next.toSrql();
    setState(() {
      _draft = next;
      _srqlError = null;
      _copiedSrql = false;
      if (_srqlController.text != srql) {
        _srqlController.text = srql;
        _srqlController.selection = TextSelection.collapsed(
          offset: srql.length,
        );
      }
    });
  }

  void _onSrqlEdited(String raw) {
    final parsed = SentenceQuestion.parseAny(raw);
    setState(() {
      _copiedSrql = false;
      if (parsed == null) {
        _srqlError = 'Enter a single in:<entity> query';
        return;
      }
      _draft = parsed;
      _srqlError = null;
      _syncSortDirFromDraft();
    });
  }

  Future<void> _copySrql() async {
    await Clipboard.setData(ClipboardData(text: _srqlController.text));
    if (!mounted) return;
    setState(() => _copiedSrql = true);
  }

  void _setSlot(_BuilderSlot slot) {
    setState(() {
      _activeSlot = slot;
      _filterController.clear();
      _filterQuery = '';
      if (slot != _BuilderSlot.addFilter) {
        _editingExtraIndex = null;
      }
    });
  }

  void _openAddFilterComposer({int? editIndex}) {
    setState(() {
      _activeSlot = _BuilderSlot.addFilter;
      _editingExtraIndex = editIndex;
      _filterController.clear();
      _filterQuery = '';
      if (editIndex != null &&
          editIndex >= 0 &&
          editIndex < _draft.extra.length) {
        final parsed = _parseFilterToken(_draft.extra[editIndex]);
        _fieldController.text = parsed.field;
        _selectedOp = parsed.op;
        _valueController.text = parsed.value;
      } else {
        _selectedOp = _FilterOp.eq;
        _valueController.clear();
        _seedDefaultComposerField();
      }
    });
  }

  void _submitFilterComposer() {
    final field = _fieldController.text.trim();
    final value = _valueController.text.trim();
    if (field.isEmpty || value.isEmpty) return;
    final token = _buildFilterToken(field, _selectedOp, value);
    final nextExtra = List<String>.of(_draft.extra);
    final editIdx = _editingExtraIndex;
    if (editIdx != null && editIdx >= 0 && editIdx < nextExtra.length) {
      nextExtra[editIdx] = token;
    } else {
      nextExtra.add(token);
    }
    _editingExtraIndex = null;
    _valueController.clear();
    _updateDraft(_draft.copyWith(extra: nextExtra));
    setState(() => _activeSlot = _BuilderSlot.conditions);
  }

  void _removeExtraAt(int index) {
    if (index < 0 || index >= _draft.extra.length) return;
    final nextExtra = List<String>.of(_draft.extra)..removeAt(index);
    _updateDraft(_draft.copyWith(extra: nextExtra));
  }

  void _selectEntity(SrqlEntityCatalogEntry entry) {
    final knownKind = QuestionKind.fromSource('in:${entry.name}');
    final sort = entry.defaultSortField != null
        ? 'sort:${entry.defaultSortField}:${entry.defaultSortDir ?? 'desc'}'
        : null;
    final time = _draft.time ?? entry.defaultTime;
    final next = SentenceQuestion(
      kind: knownKind ?? QuestionKind.events,
      customSource: knownKind == null ? 'in:${entry.name}' : null,
      time: time,
      view: const QuestionView.list(),
      sort: sort,
      extra: _draft.extra.where((t) => t.startsWith('limit:')).toList(),
    );
    _sortDir = entry.defaultSortDir ?? 'desc';
    _updateDraft(next);
    _seedDefaultComposerField();
  }

  String _conditionText(QuestionCondition cond) =>
      '${cond.negated ? 'not ' : ''}${cond.values.join(', ')}';

  bool _isConditionSelected(String key, QuestionCondition cond) =>
      _draft.conditions[key] == cond;

  void _toggleCondition(String key, QuestionCondition cond) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions);
    if (_isConditionSelected(key, cond)) {
      next.remove(key);
    } else {
      next[key] = cond;
    }
    _updateDraft(_draft.copyWith(conditions: next));
  }

  void _removeCondition(String key) {
    final next = Map<String, QuestionCondition>.of(_draft.conditions)
      ..remove(key);
    _updateDraft(_draft.copyWith(conditions: next));
  }

  void _setViewMode(QuestionViewMode mode) {
    if (_draft.isCustomEntity) return;
    final nextView = switch (mode) {
      QuestionViewMode.list => const QuestionView.list(),
      QuestionViewMode.group => QuestionView.group(
        _defaultGroupBy(_draft.kind),
      ),
    };
    _updateDraft(_draft.copyWith(view: nextView));
  }

  String _defaultGroupBy(QuestionKind kind) => switch (kind) {
    QuestionKind.logs => 'level',
    QuestionKind.alerts => 'device',
    QuestionKind.ports => 'device',
    QuestionKind.devices => 'type',
    QuestionKind.events => 'severity',
    QuestionKind.agents => 'status',
  };

  int? _currentLimit() {
    for (final token in _draft.extra.reversed) {
      if (token.startsWith('limit:')) {
        return int.tryParse(token.substring('limit:'.length));
      }
    }
    return null;
  }

  void _setLimit(int? value) {
    final nextExtra = _draft.extra
        .where((t) => !t.startsWith('limit:'))
        .toList();
    if (value != null) {
      nextExtra.add('limit:$value');
    }
    _updateDraft(_draft.copyWith(extra: nextExtra));
  }

  void _setSort(String? field, String dir) {
    if (field == null || field.isEmpty) {
      _updateDraft(_draft.copyWith(clearSort: true));
      return;
    }
    _sortDir = dir;
    _updateDraft(_draft.copyWith(sort: 'sort:$field:$dir'));
  }

  String _currentSortLabel() {
    final raw = _draft.sort;
    if (raw == null || raw.isEmpty) return 'Default';
    final trimmed = raw.replaceFirst('sort:', '');
    final first = trimmed.split(',').first;
    final parts = first.split(':');
    if (parts.length >= 2) return '${parts[0]} ${parts[1]}';
    return first;
  }

  String _timeTokenLabel() {
    final current = _draft.time;
    if (current == null) return 'any time';
    for (final preset in _timePresets) {
      if (preset.$3 == current) return preset.$1;
    }
    return current.replaceFirst('time:', '').replaceAll('_', ' ');
  }

  String _nounLabel() {
    if (_draft.isCustomEntity) {
      return _currentEntry.displayLabel.toLowerCase();
    }
    return nounForQuestionKind(_draft.kind);
  }

  String _viewModeLabel(QuestionViewMode mode) => switch (mode) {
    QuestionViewMode.list => 'List',
    QuestionViewMode.group => 'Groups',
  };

  IconData _viewModeIcon(QuestionViewMode mode) => switch (mode) {
    QuestionViewMode.list => Icons.view_agenda_outlined,
    QuestionViewMode.group => Icons.bar_chart_rounded,
  };

  List<(String key, String label, String meta, QuestionCondition cond)>
  _availableFacets() {
    if (_draft.isCustomEntity) return const [];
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
    _updateDraft(updated);
    _syncSortDirFromDraft();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final starred = widget.isStarred?.call(_draft) ?? false;
    final noun = _nounLabel();
    final resultCount = _draft.toSrql() == widget.initialQuestion.toSrql()
        ? widget.resultCount
        : null;
    final ctaLabel = resultCount != null
        ? 'Show $resultCount $noun'
        : 'Show $noun';
    final media = MediaQuery.of(context);
    final maxHeight = media.size.height * 0.88;
    final limitVal = _currentLimit();

    return Material(
      color: palette.colors.surface,
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(ShiftRadii.sheet),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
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
                const SizedBox(height: 10),

                // Live editable monospace SRQL query bar.
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: ShiftSpacing.side,
                  ),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                    decoration: BoxDecoration(
                      color: palette.colors.canvas,
                      borderRadius: BorderRadius.circular(ShiftRadii.control),
                      border: Border.all(
                        color: _srqlError != null
                            ? palette.status.critical.foreground
                            : palette.colors.line,
                      ),
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            key: const ValueKey<String>('builder_srql_bar'),
                            controller: _srqlController,
                            maxLines: 2,
                            minLines: 1,
                            onChanged: _onSrqlEdited,
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(
                                  fontFamily: 'monospace',
                                  height: 1.35,
                                ),
                            decoration: InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: EdgeInsets.zero,
                              filled: false,
                              hintText: 'in:logs time:last_1h',
                              hintStyle: ShiftTypography.caption
                                  .toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontFamily: 'monospace'),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Copy SRQL',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            _copiedSrql
                                ? Icons.check_rounded
                                : Icons.copy_rounded,
                            size: 16,
                            color: _copiedSrql
                                ? palette.colors.brand
                                : palette.colors.muted,
                          ),
                          onPressed: _copySrql,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_srqlError != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      ShiftSpacing.side,
                      4,
                      ShiftSpacing.side,
                      0,
                    ),
                    child: Text(
                      _srqlError!,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.status.critical.foreground,
                        platform: palette.platform,
                      ),
                    ),
                  ),

                const SizedBox(height: 10),

                // Web-style structured SRQL query pills row.
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: ShiftSpacing.side,
                  ),
                  child: Row(
                    children: <Widget>[
                      _SentenceTokenPill(
                        key: const ValueKey<String>('builder_entity_pill'),
                        label: 'In: ${_currentEntry.displayLabel}',
                        active: _activeSlot == _BuilderSlot.subject,
                        onTap: () => _setSlot(_BuilderSlot.subject),
                      ),
                      const SizedBox(width: 6),
                      _SentenceTokenPill(
                        key: const ValueKey<String>('builder_time_pill'),
                        label: _timeTokenLabel(),
                        active: _activeSlot == _BuilderSlot.time,
                        onTap: () => _setSlot(_BuilderSlot.time),
                      ),
                      const SizedBox(width: 6),
                      for (final entry
                          in _draft.conditions.entries) ...<Widget>[
                        _SentenceTokenPill(
                          key: ValueKey<String>('builder_chip_${entry.key}'),
                          label: _conditionText(entry.value),
                          active: _activeSlot == _BuilderSlot.conditions,
                          onTap: () => _setSlot(_BuilderSlot.conditions),
                          onRemove: () => _removeCondition(entry.key),
                        ),
                        const SizedBox(width: 6),
                      ],
                      for (var i = 0; i < _draft.extra.length; i++)
                        if (!_draft.extra[i].startsWith('limit:') &&
                            !_draft.extra[i].startsWith('stats:')) ...<Widget>[
                          _SentenceTokenPill(
                            key: ValueKey<String>('builder_filter_pill_$i'),
                            label: _draft.extra[i],
                            active:
                                _activeSlot == _BuilderSlot.addFilter &&
                                _editingExtraIndex == i,
                            onTap: () => _openAddFilterComposer(editIndex: i),
                            onRemove: () => _removeExtraAt(i),
                          ),
                          const SizedBox(width: 6),
                        ],
                      if (_draft.extra.isNotEmpty) ...<Widget>[
                        _SentenceTokenPill(
                          key: const ValueKey<String>('builder_extra_chip'),
                          label:
                              '${_draft.extra.length} more condition${_draft.extra.length == 1 ? '' : 's'}',
                          active: _activeSlot == _BuilderSlot.conditions,
                          onTap: () => _setSlot(_BuilderSlot.conditions),
                        ),
                        const SizedBox(width: 6),
                      ],
                      _SentenceTokenPill(
                        key: const ValueKey<String>('builder_sort_pill'),
                        label: 'Sort: ${_currentSortLabel()}',
                        active: _activeSlot == _BuilderSlot.sort,
                        onTap: () => _setSlot(_BuilderSlot.sort),
                      ),
                      const SizedBox(width: 6),
                      _SentenceTokenPill(
                        key: const ValueKey<String>('builder_limit_pill'),
                        label: 'Limit: ${limitVal ?? 100}',
                        active: _activeSlot == _BuilderSlot.limit,
                        onTap: () => _setSlot(_BuilderSlot.limit),
                      ),
                      const SizedBox(width: 6),
                      _AddTokenButton(
                        key: const ValueKey<String>('builder_add_token_button'),
                        active: _activeSlot == _BuilderSlot.addFilter,
                        onTap: () => _openAddFilterComposer(),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 10),
                const ShiftHairlineDivider(indent: 0),

                // Slot header row.
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    6,
                    ShiftSpacing.small,
                    4,
                  ),
                  child: Row(
                    children: <Widget>[
                      Text(
                        switch (_activeSlot) {
                          _BuilderSlot.subject => 'Entity',
                          _BuilderSlot.conditions => 'Filters',
                          _BuilderSlot.addFilter =>
                            _editingExtraIndex != null
                                ? 'Edit filter'
                                : 'Add filter',
                          _BuilderSlot.time => 'Time range',
                          _BuilderSlot.sort => 'Sort',
                          _BuilderSlot.limit => 'Limit',
                        },
                        style: ShiftTypography.heading
                            .toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                            )
                            .copyWith(fontWeight: FontWeight.w700),
                      ),
                      const Spacer(),
                      if (_activeSlot == _BuilderSlot.conditions)
                        TextButton.icon(
                          key: const ValueKey<String>('builder_inline_add_btn'),
                          onPressed: () => _openAddFilterComposer(),
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: const Text('Add filter'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            foregroundColor: palette.colors.brand,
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

                if (_activeSlot != _BuilderSlot.addFilter &&
                    _activeSlot != _BuilderSlot.limit)
                  _buildSearchBox(palette),

                Flexible(child: _buildActivePanel(palette)),

                Offstage(
                  child: Text(
                    _draft.describe(now: widget.now),
                    key: const ValueKey<String>('builder_preview_sentence'),
                  ),
                ),

                const ShiftHairlineDivider(indent: 0),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    10,
                    ShiftSpacing.side,
                    10,
                  ),
                  child: Row(
                    children: <Widget>[
                      Material(
                        color: palette.colors.subtle,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () {
                            widget.onToggleStar?.call(_draft);
                            setState(() {});
                          },
                          customBorder: const CircleBorder(),
                          child: SizedBox(
                            width: 44,
                            height: 44,
                            child: Icon(
                              starred
                                  ? Icons.star_rounded
                                  : Icons.star_outline_rounded,
                              size: 22,
                              color: starred
                                  ? palette.status.warning.foreground
                                  : palette.colors.ink,
                            ),
                          ),
                        ),
                      ),
                      if (!_draft.isCustomEntity) ...<Widget>[
                        const SizedBox(width: 8),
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
                              ],
                          child: Container(
                            height: 44,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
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
                      ],
                      const SizedBox(width: 8),
                      Expanded(
                        child: SizedBox(
                          height: 44,
                          child: FilledButton(
                            key: const ValueKey<String>('builder_show_button'),
                            onPressed: _srqlError != null
                                ? null
                                : () => Navigator.of(context).pop(_draft),
                            style: FilledButton.styleFrom(
                              backgroundColor: palette.colors.brandFill,
                              foregroundColor: palette.colors.onBrand,
                              shape: const StadiumBorder(),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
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
        ),
      ),
    );
  }

  Widget _buildSearchBox(ShiftPalette palette) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        0,
        ShiftSpacing.side,
        8,
      ),
      child: Container(
        height: 40,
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
            Icon(Icons.search_rounded, size: 18, color: palette.colors.muted),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _filterController,
                onChanged: (v) =>
                    setState(() => _filterQuery = v.trim().toLowerCase()),
                style: ShiftTypography.body.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
                decoration: InputDecoration(
                  hintText: switch (_activeSlot) {
                    _BuilderSlot.subject => 'Search entities',
                    _BuilderSlot.conditions => 'Filter presets or clauses',
                    _BuilderSlot.time => 'Filter time windows',
                    _BuilderSlot.sort => 'Filter sort fields',
                    _ => 'Search',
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
    );
  }

  Widget _buildActivePanel(ShiftPalette palette) {
    if (_activeSlot == _BuilderSlot.addFilter) {
      return _buildAddFilterComposer(palette);
    }
    if (_activeSlot == _BuilderSlot.limit) {
      return _buildLimitPicker(palette);
    }

    final rows = <Widget>[];
    switch (_activeSlot) {
      case _BuilderSlot.subject:
        for (final entry in _entities) {
          final haystack =
              '${entry.displayLabel} ${entry.name} ${entry.description ?? ''}'
                  .toLowerCase();
          if (_filterQuery.isNotEmpty && !haystack.contains(_filterQuery)) {
            continue;
          }
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_kind_${entry.name}'),
              title: entry.displayLabel,
              meta: 'in:${entry.name}',
              selected: _draft.sourceEntity == entry.name,
              onTap: () => _selectEntity(entry),
            ),
          );
        }
      case _BuilderSlot.conditions:
        for (final entry in _draft.conditions.entries) {
          final label = '${entry.key}: ${_conditionText(entry.value)}';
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
              meta: 'Tap to clear all',
              selected: true,
              onTap: () => _updateDraft(_draft.copyWith(extra: const [])),
            ),
          );
        }
        for (final facet in _availableFacets()) {
          if (_filterQuery.isNotEmpty &&
              !facet.$2.toLowerCase().contains(_filterQuery) &&
              !facet.$3.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_add_${facet.$1}_${facet.$2}'),
              title: facet.$2,
              meta: facet.$3,
              selected: _isConditionSelected(facet.$1, facet.$4),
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
              onTap: () => _updateDraft(_draft.copyWith(time: preset.$3)),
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
              onTap: () => _updateDraft(_draft.copyWith(clearTime: true)),
            ),
          );
        }
      case _BuilderSlot.sort:
        rows.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              6,
            ),
            child: Row(
              children: <Widget>[
                for (final dir in const ['desc', 'asc']) ...<Widget>[
                  ChoiceChip(
                    key: ValueKey<String>('builder_sort_dir_$dir'),
                    label: Text(
                      dir == 'desc' ? 'Newest / high' : 'Oldest / low',
                    ),
                    selected: _sortDir == dir,
                    onSelected: (_) {
                      setState(() => _sortDir = dir);
                      final cur = _draft.sort;
                      if (cur != null && cur.startsWith('sort:')) {
                        final field = cur
                            .replaceFirst('sort:', '')
                            .split(',')
                            .first
                            .split(':')
                            .first;
                        _setSort(field, dir);
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
        );
        rows.add(
          _CheckboxPickerRow(
            key: const ValueKey<String>('builder_sort_default'),
            title: 'Default order',
            meta: 'auto',
            selected: _draft.sort == null,
            onTap: () => _setSort(null, _sortDir),
          ),
        );
        final sortFields = <String>{
          if (_currentEntry.defaultSortField != null)
            _currentEntry.defaultSortField!,
          ..._currentEntry.fields,
        };
        for (final field in sortFields) {
          if (_filterQuery.isNotEmpty &&
              !field.toLowerCase().contains(_filterQuery)) {
            continue;
          }
          final active = _draft.sort?.startsWith('sort:$field:') == true;
          rows.add(
            _CheckboxPickerRow(
              key: ValueKey<String>('builder_sort_field_$field'),
              title: field,
              meta: _sortDir,
              selected: active,
              onTap: () => _setSort(field, _sortDir),
            ),
          );
        }
      case _BuilderSlot.addFilter:
      case _BuilderSlot.limit:
        break;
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

  Widget _buildLimitPicker(ShiftPalette palette) {
    final current = _currentLimit();
    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: _limitPresets.length,
      separatorBuilder: (_, _) => const ShiftHairlineDivider(indent: 54),
      itemBuilder: (_, index) {
        final limit = _limitPresets[index];
        return _CheckboxPickerRow(
          key: ValueKey<String>('builder_limit_$limit'),
          title: '$limit rows',
          meta: 'limit:$limit',
          selected: (current ?? 100) == limit,
          onTap: () => _setLimit(limit),
        );
      },
    );
  }

  Widget _buildAddFilterComposer(ShiftPalette palette) {
    final entry = _currentEntry;
    final fieldName = _fieldController.text.trim();
    final knownValues = entry.knownValues[fieldName] ?? const <String>[];
    final preview =
        fieldName.isNotEmpty && _valueController.text.trim().isNotEmpty
        ? _buildFilterToken(
            fieldName,
            _selectedOp,
            _valueController.text.trim(),
          )
        : null;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        4,
        ShiftSpacing.side,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (entry.fields.isNotEmpty) ...<Widget>[
            Text(
              'Field',
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
                weightOverride: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  for (final f in entry.fields) ...<Widget>[
                    ChoiceChip(
                      key: ValueKey<String>('builder_field_chip_$f'),
                      label: Text(f),
                      selected: fieldName == f,
                      onSelected: (_) => setState(() {
                        _fieldController.text = f;
                      }),
                      visualDensity: VisualDensity.compact,
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
          TextField(
            key: const ValueKey<String>('builder_filter_field_input'),
            controller: _fieldController,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Field name',
              hintText: 'e.g. severity_text, service_name',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ShiftRadii.control),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final op in _FilterOp.values)
                ChoiceChip(
                  key: ValueKey<String>('builder_op_${op.name}'),
                  label: Text(op.label),
                  selected: _selectedOp == op,
                  onSelected: (_) => setState(() => _selectedOp = op),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            key: const ValueKey<String>('builder_filter_value_input'),
            controller: _valueController,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submitFilterComposer(),
            decoration: InputDecoration(
              labelText: 'Value',
              hintText: _selectedOp == _FilterOp.contains
                  ? 'Substring to match'
                  : 'Filter value',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ShiftRadii.control),
              ),
            ),
          ),
          if (knownValues.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final val in knownValues)
                  ActionChip(
                    key: ValueKey<String>('builder_known_val_$val'),
                    label: Text(val),
                    onPressed: () => setState(() {
                      _valueController.text = val;
                    }),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
          ],
          if (preview != null) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: palette.colors.canvas,
                borderRadius: BorderRadius.circular(ShiftRadii.small),
                border: Border.all(color: palette.colors.line),
              ),
              child: Text(
                preview,
                style: ShiftTypography.caption
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontFamily: 'monospace'),
              ),
            ),
          ],
          const SizedBox(height: 8),
          FilledButton.icon(
            key: const ValueKey<String>('builder_add_filter_submit'),
            onPressed: preview == null ? null : _submitFilterComposer,
            icon: Icon(
              _editingExtraIndex != null
                  ? Icons.check_rounded
                  : Icons.add_rounded,
              size: 18,
            ),
            label: Text(
              _editingExtraIndex != null ? 'Update filter' : 'Add filter',
            ),
          ),
        ],
      ),
    );
  }
}

class _SentenceTokenPill extends StatelessWidget {
  const _SentenceTokenPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.onRemove,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: active ? palette.colors.surface : palette.colors.subtle,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: active
            ? BorderSide(color: palette.colors.ink, width: 1.5)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(11, 7, onRemove == null ? 11 : 6, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: ShiftTypography.caption
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w600),
              ),
              if (onRemove != null) ...<Widget>[
                const SizedBox(width: 4),
                GestureDetector(
                  onTap: onRemove,
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: palette.colors.muted,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AddTokenButton extends StatelessWidget {
  const _AddTokenButton({super.key, required this.onTap, this.active = false});

  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: active
          ? palette.colors.brand.withValues(alpha: 0.14)
          : palette.colors.subtle,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: active
            ? BorderSide(color: palette.colors.brand, width: 1.5)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 38,
          height: 34,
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
          vertical: 11,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: selected ? palette.colors.ink : Colors.transparent,
                borderRadius: BorderRadius.circular(5),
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
                      size: 14,
                      color: palette.colors.surface,
                    )
                  : null,
            ),
            const SizedBox(width: 12),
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
              style: ShiftTypography.caption.toTextStyle(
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

final RegExp _bareVal = RegExp(r'^[A-Za-z0-9_.\-]+$');

String _buildFilterToken(String field, _FilterOp op, String rawValue) {
  String fmt(String v) => _bareVal.hasMatch(v) ? v : srqlQuote(v);
  return switch (op) {
    _FilterOp.eq => '$field:${fmt(rawValue)}',
    _FilterOp.neq => '!$field:${fmt(rawValue)}',
    _FilterOp.contains => '$field:${srqlQuote('%$rawValue%')}',
    _FilterOp.gt => '$field:>$rawValue',
    _FilterOp.gte => '$field:>=$rawValue',
    _FilterOp.lt => '$field:<$rawValue',
    _FilterOp.lte => '$field:<=$rawValue',
  };
}

({String field, _FilterOp op, String value}) _parseFilterToken(String token) {
  var raw = token.trim();
  var negated = false;
  if (raw.startsWith('!')) {
    negated = true;
    raw = raw.substring(1);
  }
  final colon = raw.indexOf(':');
  if (colon <= 0) {
    return (field: raw, op: _FilterOp.eq, value: '');
  }
  final field = raw.substring(0, colon);
  var val = raw.substring(colon + 1);
  if (val.length >= 2 && val.startsWith('"') && val.endsWith('"')) {
    val = val.substring(1, val.length - 1).replaceAll(r'\"', '"');
  }
  if (negated) {
    return (field: field, op: _FilterOp.neq, value: val);
  }
  if (val.startsWith('>=')) {
    return (field: field, op: _FilterOp.gte, value: val.substring(2));
  }
  if (val.startsWith('<=')) {
    return (field: field, op: _FilterOp.lte, value: val.substring(2));
  }
  if (val.startsWith('>')) {
    return (field: field, op: _FilterOp.gt, value: val.substring(1));
  }
  if (val.startsWith('<')) {
    return (field: field, op: _FilterOp.lt, value: val.substring(1));
  }
  if (val.startsWith('%') && val.endsWith('%') && val.length >= 2) {
    return (
      field: field,
      op: _FilterOp.contains,
      value: val.substring(1, val.length - 1),
    );
  }
  return (field: field, op: _FilterOp.eq, value: val);
}

const List<SrqlEntityCatalogEntry> _fallbackCatalog = <SrqlEntityCatalogEntry>[
  SrqlEntityCatalogEntry(
    name: 'logs',
    label: 'Logs',
    description: 'OTel and syslog log records',
    defaultTime: 'time:last_1h',
    defaultSortField: 'timestamp',
    defaultSortDir: 'desc',
    defaultFilterField: 'severity_text',
    fields: <String>[
      'severity_text',
      'severity_number',
      'service_name',
      'host',
      'body',
      'scope_name',
      'trace_id',
      'span_id',
      'device_id',
    ],
    knownValues: <String, List<String>>{
      'severity_text': <String>['FATAL', 'ERROR', 'WARN', 'INFO', 'DEBUG'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'events',
    label: 'Events',
    description: 'Security and platform events',
    defaultTime: 'time:last_24h',
    defaultSortField: 'time',
    defaultSortDir: 'desc',
    defaultFilterField: 'severity',
    fields: <String>[
      'severity',
      'severity_id',
      'category_name',
      'class_name',
      'log_name',
      'host',
      'message',
      'device_uid',
    ],
    knownValues: <String, List<String>>{
      'severity': <String>[
        'Fatal',
        'Critical',
        'High',
        'Medium',
        'Low',
        'Info',
      ],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'alerts',
    label: 'Alerts',
    description: 'Active and historical alerts',
    defaultTime: 'time:last_24h',
    defaultSortField: 'severity',
    defaultSortDir: 'desc',
    defaultFilterField: 'status',
    fields: <String>[
      'severity',
      'status',
      'title',
      'device_uid',
      'source_type',
      'acknowledged_by',
    ],
    knownValues: <String, List<String>>{
      'severity': <String>['emergency', 'critical', 'warning', 'info'],
      'status': <String>['pending', 'acknowledged', 'escalated', 'resolved'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'devices',
    label: 'Devices',
    description: 'Discovered inventory devices',
    defaultSortField: 'hostname',
    defaultSortDir: 'asc',
    defaultFilterField: 'availability',
    fields: <String>[
      'hostname',
      'ip',
      'availability',
      'is_available',
      'device_type',
      'vendor_name',
      'tags.site',
      'first_seen',
    ],
    knownValues: <String, List<String>>{
      'availability': <String>['available', 'unavailable', 'unknown'],
      'is_available': <String>['true', 'false'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'interfaces',
    label: 'Ports',
    description: 'Device network interfaces',
    defaultSortField: 'if_name',
    defaultSortDir: 'asc',
    defaultFilterField: 'if_oper_status',
    fields: <String>[
      'if_name',
      'if_admin_status',
      'if_oper_status',
      'device_id',
      'interface_kind',
      'speed_bps',
      'alias',
    ],
    knownValues: <String, List<String>>{
      'if_admin_status': <String>['1', '2'],
      'if_oper_status': <String>['1', '2'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'agents',
    label: 'Agents',
    description: 'Edge collection agents',
    defaultSortField: 'last_seen',
    defaultSortDir: 'desc',
    defaultFilterField: 'status',
    fields: <String>[
      'status',
      'name',
      'hostname',
      'gateway_id',
      'version',
      'last_seen',
    ],
    knownValues: <String, List<String>>{
      'status': <String>[
        'connected',
        'connecting',
        'disconnected',
        'unavailable',
      ],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'flows',
    label: 'Flows',
    description: 'NetFlow, sFlow, and IPFIX traffic',
    defaultTime: 'time:last_1h',
    defaultSortField: 'time',
    defaultSortDir: 'desc',
    defaultFilterField: 'protocol_name',
    fields: <String>[
      'src_endpoint_ip',
      'dst_endpoint_ip',
      'dst_endpoint_port',
      'protocol_name',
      'app',
      'sampler_address',
      'bytes_total',
      'dst_country_iso2',
    ],
    knownValues: <String, List<String>>{
      'protocol_name': <String>['TCP', 'UDP', 'ICMP'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'otel_traces',
    label: 'OTel traces',
    description: 'Distributed trace spans',
    defaultTime: 'time:last_1h',
    defaultSortField: 'timestamp',
    defaultSortDir: 'desc',
    defaultFilterField: 'service_name',
    fields: <String>[
      'service_name',
      'span_name',
      'status_code',
      'trace_id',
      'duration_ms',
      'span_kind',
    ],
    knownValues: <String, List<String>>{
      'status_code': <String>['ERROR', 'OK', 'UNSET'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'anomaly_episodes',
    label: 'Anomalies',
    description: 'Detected anomaly episodes',
    defaultTime: 'time:last_24h',
    defaultSortField: 'started_at',
    defaultSortDir: 'desc',
    defaultFilterField: 'status',
    fields: <String>[
      'status',
      'severity',
      'metric_name',
      'device_uid',
      'detector_kind',
      'score',
    ],
    knownValues: <String, List<String>>{
      'status': <String>['open', 'resolved'],
      'severity': <String>['critical', 'high', 'medium', 'low'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'camera_sources',
    label: 'Cameras',
    description: 'Registered camera streams',
    defaultSortField: 'name',
    defaultSortDir: 'asc',
    defaultFilterField: 'availability_state',
    fields: <String>[
      'availability_state',
      'vendor',
      'name',
      'device_uid',
      'site',
      'stream_protocol',
    ],
    knownValues: <String, List<String>>{
      'availability_state': <String>['available', 'unavailable', 'unknown'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'bmp_peer_sessions',
    label: 'BGP peers',
    description: 'BMP peer session state',
    defaultSortField: 'peer_ip',
    defaultSortDir: 'asc',
    defaultFilterField: 'state',
    fields: <String>[
      'peer_ip',
      'peer_asn',
      'state',
      'router_ip',
      'vrf',
      'prefix_count',
    ],
    knownValues: <String, List<String>>{
      'state': <String>['established', 'idle', 'active', 'connect'],
    },
  ),
  SrqlEntityCatalogEntry(
    name: 'services',
    label: 'Services',
    description: 'Monitored service checks',
    defaultSortField: 'name',
    defaultSortDir: 'asc',
    defaultFilterField: 'available',
    fields: <String>['name', 'type', 'available', 'gateway_id', 'agent_id'],
    knownValues: <String, List<String>>{
      'available': <String>['true', 'false'],
    },
  ),
];
