import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/queries/question_model.dart';
import '../../theme/shift_theme.dart';

/// Bottom sheet showing `"This question as SRQL"` with copy and safe round-trip
/// edit support (unknown clauses remain preserved as `"N more condition(s)"`).
class SrqlEscapeSheet extends StatefulWidget {
  const SrqlEscapeSheet({super.key, required this.question});

  final SentenceQuestion question;

  static Future<SentenceQuestion?> show(
    BuildContext context, {
    required SentenceQuestion question,
  }) {
    return showModalBottomSheet<SentenceQuestion>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SrqlEscapeSheet(question: question),
    );
  }

  @override
  State<SrqlEscapeSheet> createState() => _SrqlEscapeSheetState();
}

class _SrqlEscapeSheetState extends State<SrqlEscapeSheet> {
  late final TextEditingController _controller;
  String? _parseError;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.question.toSrql());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _controller.text));
    if (!mounted) return;
    setState(() => _copied = true);
  }

  void _apply() {
    final parsed = SentenceQuestion.parse(_controller.text);
    if (parsed == null) {
      setState(() {
        _parseError = 'This query cannot be turned back into a sentence question without losing parts of it.';
      });
      return;
    }
    Navigator.of(context).pop(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.large,
        ShiftSpacing.side,
        ShiftSpacing.large + bottomInset,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'This question as SRQL',
            key: const ValueKey<String>('srql_escape_title'),
            style: ShiftTypography.narrow.sheetTitle.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          Text(
            'Copy or edit directly. Unknown clauses stay preserved as extra conditions.',
            style: ShiftTypography.detail.toTextStyle(
              color: palette.colors.muted,
              platform: palette.platform,
            ),
          ),
          const SizedBox(height: ShiftSpacing.medium),
          TextField(
            key: const ValueKey<String>('srql_escape_field'),
            controller: _controller,
            minLines: 3,
            maxLines: 6,
            onChanged: (_) {
              if (_parseError != null || _copied) {
                setState(() {
                  _parseError = null;
                  _copied = false;
                });
              }
            },
            style: ShiftTypography.detail
                .toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(fontFamily: 'monospace'),
            decoration: InputDecoration(
              filled: true,
              fillColor: palette.colors.canvas,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ShiftRadii.control),
                borderSide: BorderSide(color: palette.colors.line),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ShiftRadii.control),
                borderSide: BorderSide(color: palette.colors.line),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(ShiftRadii.control),
                borderSide: BorderSide(color: palette.colors.brand, width: 1.5),
              ),
            ),
          ),
          if (_parseError != null) ...<Widget>[
            const SizedBox(height: ShiftSpacing.small),
            Text(
              _parseError!,
              key: const ValueKey<String>('srql_escape_error'),
              style: ShiftTypography.caption.toTextStyle(
                color: palette.status.critical.foreground,
                platform: palette.platform,
              ),
            ),
          ],
          const SizedBox(height: ShiftSpacing.medium),
          Row(
            children: <Widget>[
              OutlinedButton.icon(
                key: const ValueKey<String>('srql_copy_button'),
                onPressed: _copy,
                icon: Icon(
                  _copied ? Icons.check_rounded : Icons.copy_rounded,
                  size: 18,
                ),
                label: Text(_copied ? 'Copied' : 'Copy'),
              ),
              const Spacer(),
              FilledButton(
                key: const ValueKey<String>('srql_apply_button'),
                onPressed: _apply,
                child: const Text('Apply'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
