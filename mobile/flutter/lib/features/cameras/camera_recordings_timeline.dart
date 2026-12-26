import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_states.dart';
import 'camera_models.dart';
import 'camera_recordings_controller.dart';
import 'camera_snapshot_queue.dart';

/// Vertical recordings timeline matching the approved Shift camera compositions.
///
/// Displays a local day selector, Recorded/Not recorded legend, blue recorded
/// track, diagonal-hatched gap segments with "Jump to next" actions, active
/// green indicator bar, and tappable block cards with authenticated thumbnails.
class CameraRecordingsTimeline extends StatelessWidget {
  const CameraRecordingsTimeline({
    super.key,
    required this.cameraId,
    required this.state,
    required this.snapshotQueue,
    required this.onSelectDay,
    required this.onSelectBlock,
    required this.onJumpToNextAfter,
    required this.onRetry,
    this.isLiveMode = true,
    this.now,
  });

  final String cameraId;
  final CameraRecordingsState state;
  final CameraSnapshotQueue snapshotQueue;
  final ValueChanged<DateTime> onSelectDay;
  final ValueChanged<CameraTimelineBlock> onSelectBlock;
  final ValueChanged<DateTime> onJumpToNextAfter;
  final VoidCallback onRetry;
  final bool isLiveMode;
  final DateTime? now;

  DateTime get _todayLocal {
    final base = (now ?? DateTime.now()).toLocal();
    return DateTime(base.year, base.month, base.day);
  }

  List<DateTime> get _availableDays => <DateTime>[
    for (var i = 0; i < 7; i++)
      DateTime(_todayLocal.year, _todayLocal.month, _todayLocal.day - i),
  ];

  String _dayLabel(DateTime day) {
    final today = _todayLocal;
    final local = DateTime(day.year, day.month, day.day);
    final diff = calendarDaysBetween(today, local);
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    return DateFormat('EEE, MMM d').format(local);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final recordedColor = palette.chart[0];
    final activeColor = palette.status.ok.fill;

    return CustomScrollView(
      slivers: <Widget>[
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.medium,
                  ShiftSpacing.side,
                  ShiftSpacing.xsmall,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: Text(
                          'Recordings',
                          style: ShiftTypography.narrow.section.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                    ),
                    _DaySelectorButton(
                      label: _dayLabel(state.selectedDay),
                      days: _availableDays,
                      selectedDay: state.selectedDay,
                      labelFor: _dayLabel,
                      onSelected: onSelectDay,
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  0,
                  ShiftSpacing.side,
                  ShiftSpacing.small,
                ),
                child: Wrap(
                  spacing: ShiftSpacing.medium,
                  runSpacing: ShiftSpacing.xsmall,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    _LegendSwatch(
                      label: 'Recorded',
                      swatch: Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          color: recordedColor,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                    _LegendSwatch(
                      label: 'Not recorded',
                      swatch: ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: CustomPaint(
                          size: const Size(12, 12),
                          painter: _DiagonalHatchPainter(
                            stripeColor: palette.colors.outline,
                            backgroundColor: palette.colors.subtle,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (state.gapNotice != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    0,
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                  ),
                  child: _GapNoticeBanner(
                    notice: state.gapNotice!,
                    onJumpToNext: state.nextRecordedAfterGap == null
                        ? null
                        : () => onJumpToNextAfter(state.nextRecordedAfterGap!),
                  ),
                ),
              if (isLiveMode)
                Container(
                  height: 2.5,
                  margin: const EdgeInsets.only(left: 72),
                  color: activeColor,
                ),
            ],
          ),
        ),
        ..._buildBodySlivers(context, recordedColor, activeColor),
      ],
    );
  }

  List<Widget> _buildBodySlivers(
    BuildContext context,
    Color recordedColor,
    Color activeColor,
  ) {
    if (state.isLoading && state.coverage == null) {
      return <Widget>[
        SliverPadding(
          padding: const EdgeInsets.all(ShiftSpacing.side),
          sliver: SliverList.list(
            children: <Widget>[
              for (var i = 0; i < 4; i++) ...<Widget>[
                ShiftSkeleton.block(height: 68, borderRadius: ShiftRadii.small),
                const SizedBox(height: ShiftSpacing.small),
              ],
            ],
          ),
        ),
      ];
    }

    if (state.error != null && state.coverage == null) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftErrorView(
            title: 'Could not load recordings',
            message: state.error!,
            onRetry: onRetry,
          ),
        ),
      ];
    }

    final entries = _buildEntries(state.coverage);
    if (entries.isEmpty) {
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: ShiftEmptyView(
            icon: Icons.history_toggle_off_rounded,
            title: 'No recordings for this day',
            message: 'Recorded clips will appear here when available.',
          ),
        ),
      ];
    }

    final playableBlocks =
        (state.coverage?.blocks ?? const <CameraTimelineBlock>[])
            .where((b) => b.playable)
            .toList()
          ..sort((a, b) => a.timelineStartUs.compareTo(b.timelineStartUs));
    final activeBlockId =
        (!isLiveMode &&
            state.currentBlockIndex != null &&
            state.currentBlockIndex! >= 0 &&
            state.currentBlockIndex! < playableBlocks.length)
        ? playableBlocks[state.currentBlockIndex!].id
        : null;

    return <Widget>[
      SliverPadding(
        padding: EdgeInsets.only(
          top: ShiftSpacing.small,
          bottom:
              (isLiveMode ? 24 : 112) + MediaQuery.paddingOf(context).bottom,
        ),
        sliver: SliverList.builder(
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            return switch (entry) {
              _BlockTimelineEntry(:final block) => _RecordedBlockRow(
                cameraId: cameraId,
                block: block,
                snapshotQueue: snapshotQueue,
                recordedColor: recordedColor,
                activeColor: activeColor,
                isActive: block.id == activeBlockId,
                onTap: block.playable ? () => onSelectBlock(block) : null,
              ),
              _GapTimelineEntry(:final gap, :final hasNextRecorded) =>
                _GapTimelineRow(
                  gap: gap,
                  onJumpToNext: hasNextRecorded
                      ? () => onJumpToNextAfter(gap.endAt)
                      : null,
                ),
            };
          },
        ),
      ),
    ];
  }

  List<_TimelineEntry> _buildEntries(CameraTimelineCoverage? coverage) {
    if (coverage == null) return const [];
    final items = <_TimelineEntry>[];
    final playableStarts = <int>[
      for (final b in coverage.blocks)
        if (b.playable) b.timelineStartUs,
    ]..sort();

    for (final block in coverage.blocks) {
      items.add(_BlockTimelineEntry(block));
    }
    for (final gap in coverage.gaps) {
      final hasNext = playableStarts.any((start) => start >= gap.endUs);
      items.add(_GapTimelineEntry(gap, hasNextRecorded: hasNext));
    }
    // Newest first, matching the approved vertical Shift timeline composition.
    items.sort((a, b) => b.sortStartUs.compareTo(a.sortStartUs));
    return items;
  }
}

sealed class _TimelineEntry {
  int get sortStartUs;
}

final class _BlockTimelineEntry extends _TimelineEntry {
  _BlockTimelineEntry(this.block);
  final CameraTimelineBlock block;

  @override
  int get sortStartUs => block.timelineStartUs;
}

final class _GapTimelineEntry extends _TimelineEntry {
  _GapTimelineEntry(this.gap, {required this.hasNextRecorded});
  final CameraTimelineGap gap;
  final bool hasNextRecorded;

  @override
  int get sortStartUs => gap.startUs;
}

class _DaySelectorButton extends StatelessWidget {
  const _DaySelectorButton({
    required this.label,
    required this.days,
    required this.selectedDay,
    required this.labelFor,
    required this.onSelected,
  });

  final String label;
  final List<DateTime> days;
  final DateTime selectedDay;
  final String Function(DateTime) labelFor;
  final ValueChanged<DateTime> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return PopupMenuButton<DateTime>(
      tooltip: 'Select recording day',
      onSelected: onSelected,
      itemBuilder: (context) => <PopupMenuEntry<DateTime>>[
        for (final day in days)
          PopupMenuItem<DateTime>(
            value: day,
            child: Row(
              children: <Widget>[
                Expanded(child: Text(labelFor(day))),
                if (day.year == selectedDay.year &&
                    day.month == selectedDay.month &&
                    day.day == selectedDay.day)
                  Icon(
                    Icons.check_rounded,
                    size: 18,
                    color: palette.colors.brand,
                  ),
              ],
            ),
          ),
      ],
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: palette.minTapTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: ShiftTypography.label
                    .toTextStyle(
                      color: palette.colors.brand,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 18,
                color: palette.colors.brand,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LegendSwatch extends StatelessWidget {
  const _LegendSwatch({required this.label, required this.swatch});

  final String label;
  final Widget swatch;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        swatch,
        const SizedBox(width: 6),
        Text(
          label,
          style: ShiftTypography.caption.toTextStyle(
            color: palette.colors.muted,
            platform: palette.platform,
          ),
        ),
      ],
    );
  }
}

class _RecordedBlockRow extends StatelessWidget {
  const _RecordedBlockRow({
    required this.cameraId,
    required this.block,
    required this.snapshotQueue,
    required this.recordedColor,
    required this.activeColor,
    required this.isActive,
    required this.onTap,
  });

  final String cameraId;
  final CameraTimelineBlock block;
  final CameraSnapshotQueue snapshotQueue;
  final Color recordedColor;
  final Color activeColor;
  final bool isActive;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final localTime = DateFormat('HH:mm').format(block.startAt.toLocal());
    final durationLabel = formatRecordingDuration(block.duration);
    final thumbId = (block.entryId?.trim().isNotEmpty == true)
        ? block.entryId!.trim()
        : block.id.trim();

    return Semantics(
      button: onTap != null,
      selected: isActive,
      label:
          'Recording at $localTime, $durationLabel${isActive ? ', playing' : ''}',
      child: InkWell(
        onTap: onTap,
        child: Stack(
          alignment: Alignment.centerLeft,
          children: <Widget>[
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SizedBox(
                    width: 68,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 12),
                        child: Text(
                          localTime,
                          style: ShiftTypography.label
                              .toTextStyle(
                                color: isActive
                                    ? palette.colors.ink
                                    : palette.colors.muted,
                                platform: palette.platform,
                              )
                              .copyWith(
                                fontWeight: isActive
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 18,
                    child: Center(
                      child: Container(
                        width: 12,
                        color: block.playable
                            ? recordedColor
                            : palette.colors.outline,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        0,
                        6,
                        ShiftSpacing.side,
                        6,
                      ),
                      child: Row(
                        children: <Widget>[
                          _BlockThumbnail(
                            cameraId: cameraId,
                            blockId: thumbId,
                            snapshotQueue: snapshotQueue,
                            isActive: isActive,
                            activeColor: activeColor,
                          ),
                          const SizedBox(width: ShiftSpacing.medium),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                Text(
                                  localTime,
                                  style: ShiftTypography.heading.toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  block.playable
                                      ? 'Recorded, $durationLabel'
                                      : 'Unavailable, $durationLabel',
                                  style: ShiftTypography.detail.toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (isActive)
              Positioned(
                left: 64,
                width: 44,
                child: Container(height: 2.5, color: activeColor),
              ),
          ],
        ),
      ),
    );
  }
}

class _BlockThumbnail extends StatefulWidget {
  const _BlockThumbnail({
    required this.cameraId,
    required this.blockId,
    required this.snapshotQueue,
    required this.isActive,
    required this.activeColor,
  });

  final String cameraId;
  final String blockId;
  final CameraSnapshotQueue snapshotQueue;
  final bool isActive;
  final Color activeColor;

  @override
  State<_BlockThumbnail> createState() => _BlockThumbnailState();
}

class _BlockThumbnailState extends State<_BlockThumbnail> {
  Uint8List? _bytes;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant _BlockThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cameraId != widget.cameraId ||
        oldWidget.blockId != widget.blockId) {
      _load();
    }
  }

  void _load() {
    if (widget.blockId.isEmpty) {
      _bytes = null;
      _loaded = true;
      return;
    }
    final cached = widget.snapshotQueue.cachedBlockThumbnail(
      widget.cameraId,
      widget.blockId,
    );
    if (cached != null) {
      _bytes = cached;
      _loaded = true;
      return;
    }
    _bytes = null;
    _loaded = false;
    final camId = widget.cameraId;
    final blkId = widget.blockId;
    widget.snapshotQueue.requestBlockThumbnail(camId, blkId).then((bytes) {
      if (!mounted || widget.cameraId != camId || widget.blockId != blkId) {
        return;
      }
      setState(() {
        _bytes = bytes;
        _loaded = true;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final disableAnim = MediaQuery.disableAnimationsOf(context);

    Widget content;
    final bytes = _bytes;
    if (bytes != null && bytes.isNotEmpty) {
      content = AnimatedOpacity(
        opacity: 1,
        duration: disableAnim
            ? Duration.zero
            : const Duration(milliseconds: 180),
        child: Image.memory(
          bytes,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _placeholder(palette),
        ),
      );
    } else if (!_loaded) {
      content = ShiftSkeleton.block(
        width: 108,
        height: 61,
        borderRadius: ShiftRadii.small,
      );
    } else {
      content = _placeholder(palette);
    }

    return Container(
      width: 108,
      height: 61,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        border: widget.isActive
            ? Border.all(color: widget.activeColor, width: 2.5)
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }

  Widget _placeholder(ShiftPalette palette) {
    return ColoredBox(
      color: palette.colors.subtle,
      child: Center(
        child: Icon(
          Icons.videocam_outlined,
          size: 20,
          color: palette.colors.muted,
        ),
      ),
    );
  }
}

class _GapTimelineRow extends StatelessWidget {
  const _GapTimelineRow({required this.gap, required this.onJumpToNext});

  final CameraTimelineGap gap;
  final VoidCallback? onJumpToNext;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final localTime = DateFormat('HH:mm').format(gap.startAt.toLocal());
    final durationLabel = formatRecordingDuration(gap.duration);

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            width: 68,
            child: Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Text(
                  localTime,
                  style: ShiftTypography.label.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ),
            ),
          ),
          SizedBox(
            width: 18,
            child: Center(
              child: SizedBox(
                width: 12,
                child: CustomPaint(
                  painter: _DiagonalHatchPainter(
                    stripeColor: palette.colors.outline,
                    backgroundColor: palette.colors.subtle,
                  ),
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 12, ShiftSpacing.side, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Text(
                    'Not recorded for $durationLabel',
                    style: ShiftTypography.heading.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    gap.humanReason,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  if (onJumpToNext != null) ...<Widget>[
                    const SizedBox(height: 6),
                    TextButton(
                      onPressed: onJumpToNext,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        minimumSize: Size(0, palette.minTapTarget - 8),
                        backgroundColor: palette.colors.subtle,
                        foregroundColor: palette.colors.ink,
                        shape: const StadiumBorder(),
                      ),
                      child: const Text('Jump to next'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GapNoticeBanner extends StatelessWidget {
  const _GapNoticeBanner({required this.notice, this.onJumpToNext});

  final String notice;
  final VoidCallback? onJumpToNext;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.medium,
        vertical: ShiftSpacing.small,
      ),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(ShiftRadii.control),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.info_outline_rounded,
            size: 18,
            color: palette.colors.muted,
          ),
          const SizedBox(width: ShiftSpacing.small),
          Expanded(
            child: Text(
              notice,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          if (onJumpToNext != null)
            TextButton(
              onPressed: onJumpToNext,
              child: const Text('Jump to next'),
            ),
        ],
      ),
    );
  }
}

class _DiagonalHatchPainter extends CustomPainter {
  const _DiagonalHatchPainter({
    required this.stripeColor,
    required this.backgroundColor,
  });

  final Color stripeColor;
  final Color backgroundColor;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.save();
    canvas.clipRect(rect);
    canvas.drawRect(rect, Paint()..color = backgroundColor);
    final paint = Paint()
      ..color = stripeColor
      ..strokeWidth = 1.5;
    const step = 6.0;
    for (var x = -size.height; x < size.width + size.height; x += step) {
      canvas.drawLine(
        Offset(x, size.height),
        Offset(x + size.height, 0),
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _DiagonalHatchPainter oldDelegate) =>
      stripeColor != oldDelegate.stripeColor ||
      backgroundColor != oldDelegate.backgroundColor;
}

/// Formats a recording or gap duration into concise human text.
String formatRecordingDuration(Duration duration) {
  final totalSeconds = duration.inSeconds;
  if (totalSeconds < 60) {
    return totalSeconds <= 1 ? '<1 min' : '$totalSeconds sec';
  }
  final totalMinutes = duration.inMinutes;
  if (totalMinutes < 60) {
    return '$totalMinutes min';
  }
  final hours = duration.inHours;
  final minutes = totalMinutes % 60;
  return minutes == 0 ? '$hours h' : '$hours h $minutes min';
}

int calendarDaysBetween(DateTime later, DateTime earlier) {
  final a = DateTime.utc(later.year, later.month, later.day);
  final b = DateTime.utc(earlier.year, earlier.month, earlier.day);
  return a.difference(b).inDays;
}
