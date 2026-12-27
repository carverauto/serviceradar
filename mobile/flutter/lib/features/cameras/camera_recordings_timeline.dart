import 'dart:typed_data';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_states.dart';
import 'camera_detection_overlay.dart';
import 'camera_models.dart';
import 'camera_recordings_controller.dart';
import 'camera_snapshot_queue.dart';

/// Shared list of semantic video search subject filters used in per-camera and
/// fleet-wide search UIs.
const List<({String? wire, String label})> cameraSemanticSubjectOptions = [
  (wire: null, label: 'All'),
  (wire: 'person', label: 'Person'),
  (wire: 'vehicle', label: 'Vehicle'),
  (wire: 'bicycle', label: 'Bicycle'),
  (wire: 'animal', label: 'Animal'),
  (wire: 'package', label: 'Package'),
];

/// Returns a crisp Material icon representing [category].
IconData cameraDetectionIcon(CameraDetectionCategory category) {
  return switch (category) {
    CameraDetectionCategory.person => Icons.person_outline_rounded,
    CameraDetectionCategory.vehicle => Icons.directions_car_outlined,
    CameraDetectionCategory.animal => Icons.pets_outlined,
    CameraDetectionCategory.package => Icons.inventory_2_outlined,
    CameraDetectionCategory.customDetection => Icons.auto_awesome_outlined,
    CameraDetectionCategory.motion => Icons.directions_run_rounded,
    CameraDetectionCategory.cameraEvent => Icons.bolt_rounded,
    CameraDetectionCategory.recording => Icons.videocam_outlined,
    CameraDetectionCategory.all => Icons.grid_view_rounded,
  };
}

/// Returns a crisp Material icon representing a semantic search subject class.
IconData cameraSubjectIcon(String? objectClass) {
  return switch (objectClass?.trim().toLowerCase()) {
    'person' => Icons.person_outline_rounded,
    'vehicle' || 'car' || 'truck' || 'bus' => Icons.directions_car_outlined,
    'bicycle' || 'motorcycle' => Icons.pedal_bike_outlined,
    'animal' || 'pet' || 'dog' || 'cat' => Icons.pets_outlined,
    'package' || 'parcel' => Icons.inventory_2_outlined,
    _ => Icons.image_search_rounded,
  };
}

enum _CameraRecordingsViewTab { detections, timeline }

/// Recordings & detections panel supporting web-parity **Detections**-first
/// viewing and a raw vertical **Timeline** view.
///
/// Defaults to **Detections** whenever the server supports `/timeline/clips`
/// so Smart object detections (`Person`, `Vehicle`, `Animal`, `Package`,
/// `Custom`) are always shown first without raw recording block clutter.
/// Falls back cleanly to **Timeline** with a calm notice on older servers.
class CameraRecordingsTimeline extends StatefulWidget {
  const CameraRecordingsTimeline({
    super.key,
    required this.cameraId,
    required this.state,
    required this.snapshotQueue,
    required this.onSelectDay,
    required this.onSelectBlock,
    required this.onJumpToNextAfter,
    required this.onRetry,
    this.onSelectClip,
    this.onSelectMode,
    this.onSelectCategory,
    this.onChangeMinConfidence,
    this.onChangeClipsPage,
    this.onToggleMutedSource,
    this.onToggleMutedLabel,
    this.onChangeMinSeverity,
    this.onResetVisibilityFilters,
    this.onSemanticSearch,
    this.onClearSemanticSearch,
    this.onSelectSearchHit,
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
  final ValueChanged<CameraEventClip>? onSelectClip;
  final ValueChanged<CameraDetectionMode>? onSelectMode;
  final ValueChanged<CameraDetectionCategory>? onSelectCategory;
  final ValueChanged<int>? onChangeMinConfidence;
  final ValueChanged<int>? onChangeClipsPage;
  final ValueChanged<String>? onToggleMutedSource;
  final ValueChanged<String>? onToggleMutedLabel;
  final ValueChanged<int>? onChangeMinSeverity;
  final VoidCallback? onResetVisibilityFilters;
  final void Function(String query, String? objectClass)? onSemanticSearch;
  final VoidCallback? onClearSemanticSearch;
  final ValueChanged<CameraSemanticSearchHit>? onSelectSearchHit;
  final bool isLiveMode;
  final DateTime? now;

  @override
  State<CameraRecordingsTimeline> createState() =>
      _CameraRecordingsTimelineState();
}

class _CameraRecordingsTimelineState extends State<CameraRecordingsTimeline> {
  _CameraRecordingsViewTab _selectedTab = _CameraRecordingsViewTab.detections;
  bool _userSelectedTab = false;

  _CameraRecordingsViewTab get _effectiveTab {
    if (!widget.state.clipsSupported) return _CameraRecordingsViewTab.timeline;
    return _userSelectedTab
        ? _selectedTab
        : _CameraRecordingsViewTab.detections;
  }

  void _selectTab(_CameraRecordingsViewTab tab) {
    if (!widget.state.clipsSupported) return;
    setState(() {
      _selectedTab = tab;
      _userSelectedTab = true;
    });
  }

  DateTime get _todayLocal {
    final base = (widget.now ?? DateTime.now()).toLocal();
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
    final state = widget.state;
    final effectiveTab = _effectiveTab;
    final isDetectionsTab = effectiveTab == _CameraRecordingsViewTab.detections;

    return CustomScrollView(
      slivers: <Widget>[
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.side,
                  ShiftSpacing.xsmall,
                  ShiftSpacing.side,
                  4,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: state.clipsSupported
                              ? _ViewTabSwitcher(
                                  selectedTab: effectiveTab,
                                  onSelect: _selectTab,
                                )
                              : Semantics(
                                  header: true,
                                  child: Text(
                                    'Recordings',
                                    style: ShiftTypography.narrow.section
                                        .toTextStyle(
                                          color: palette.colors.ink,
                                          platform: palette.platform,
                                        ),
                                  ),
                                ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _DaySelectorButton(
                      label: _dayLabel(state.selectedDay),
                      days: _availableDays,
                      selectedDay: state.selectedDay,
                      labelFor: _dayLabel,
                      onSelected: widget.onSelectDay,
                    ),
                  ],
                ),
              ),
              if (!state.clipsSupported)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    0,
                    ShiftSpacing.side,
                    6,
                  ),
                  child: _CalmSearchNotice(
                    key: const ValueKey<String>(
                      'camera_clips_unsupported_banner',
                    ),
                    icon: Icons.info_outline_rounded,
                    text: 'Object detections & smart clips require the latest server update — showing raw recordings.',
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
                        : () => widget.onJumpToNextAfter(
                            state.nextRecordedAfterGap!,
                          ),
                  ),
                ),
              if (isDetectionsTab) ...<Widget>[
                if (widget.onSemanticSearch != null)
                  _CameraTimelineSearchSection(
                    state: state,
                    snapshotQueue: widget.snapshotQueue,
                    onSearch: widget.onSemanticSearch!,
                    onClear: widget.onClearSemanticSearch,
                    onSelectHit: widget.onSelectSearchHit,
                  ),
                _DetectionsAndClipsSection(
                  cameraId: widget.cameraId,
                  state: state,
                  snapshotQueue: widget.snapshotQueue,
                  activeColor: activeColor,
                  onSelectMode: widget.onSelectMode,
                  onSelectCategory: widget.onSelectCategory,
                  onChangeMinConfidence: widget.onChangeMinConfidence,
                  onChangePage: widget.onChangeClipsPage,
                  onToggleMutedSource: widget.onToggleMutedSource,
                  onToggleMutedLabel: widget.onToggleMutedLabel,
                  onChangeMinSeverity: widget.onChangeMinSeverity,
                  onResetVisibilityFilters: widget.onResetVisibilityFilters,
                  onSelectClip: widget.onSelectClip,
                ),
              ] else ...<Widget>[
                if (state.clipsSupported)
                  _SmartDetectionsQuickStrip(
                    cameraId: widget.cameraId,
                    state: state,
                    snapshotQueue: widget.snapshotQueue,
                    activeColor: activeColor,
                    onSelectClip: widget.onSelectClip,
                  ),
                if (!state.clipsSupported && widget.onSemanticSearch != null)
                  _CameraTimelineSearchSection(
                    state: state,
                    snapshotQueue: widget.snapshotQueue,
                    onSearch: widget.onSemanticSearch!,
                    onClear: widget.onClearSemanticSearch,
                    onSelectHit: widget.onSelectSearchHit,
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    0,
                    ShiftSpacing.side,
                    6,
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
                if (widget.isLiveMode)
                  Container(
                    height: 2.5,
                    margin: const EdgeInsets.only(left: 72),
                    color: activeColor,
                  ),
              ],
            ],
          ),
        ),
        if (isDetectionsTab)
          SliverToBoxAdapter(
            child: SizedBox(
              height:
                  (widget.isLiveMode ? 24 : 112) +
                  MediaQuery.paddingOf(context).bottom,
            ),
          )
        else
          ..._buildBodySlivers(context, recordedColor, activeColor),
      ],
    );
  }

  List<Widget> _buildBodySlivers(
    BuildContext context,
    Color recordedColor,
    Color activeColor,
  ) {
    final state = widget.state;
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
            onRetry: widget.onRetry,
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
        (!widget.isLiveMode &&
            state.currentBlockIndex != null &&
            state.currentBlockIndex! >= 0 &&
            state.currentBlockIndex! < playableBlocks.length)
        ? playableBlocks[state.currentBlockIndex!].id
        : null;

    final markers = state.clipsPage?.markers ?? const <CameraEventMarker>[];

    return <Widget>[
      SliverPadding(
        padding: EdgeInsets.only(
          top: ShiftSpacing.small,
          bottom:
              (widget.isLiveMode ? 24 : 112) +
              MediaQuery.paddingOf(context).bottom,
        ),
        sliver: SliverList.builder(
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            return switch (entry) {
              _BlockTimelineEntry(:final block) => _RecordedBlockRow(
                cameraId: widget.cameraId,
                block: block,
                snapshotQueue: widget.snapshotQueue,
                recordedColor: recordedColor,
                activeColor: activeColor,
                isActive: block.id == activeBlockId,
                markers: _markersForBlock(markers, block),
                onTap: block.playable
                    ? () => widget.onSelectBlock(block)
                    : null,
              ),
              _GapTimelineEntry(:final gap, :final hasNextRecorded) =>
                _GapTimelineRow(
                  gap: gap,
                  onJumpToNext: hasNextRecorded
                      ? () => widget.onJumpToNextAfter(gap.endAt)
                      : null,
                ),
            };
          },
        ),
      ),
    ];
  }

  List<CameraEventMarker> _markersForBlock(
    List<CameraEventMarker> markers,
    CameraTimelineBlock block,
  ) {
    if (markers.isEmpty) return const [];
    return [
      for (final marker in markers)
        if (marker.category != CameraDetectionCategory.recording &&
            marker.peakTsUs >= block.timelineStartUs &&
            marker.peakTsUs <= block.timelineEndUs)
          marker,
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

class _ViewTabSwitcher extends StatelessWidget {
  const _ViewTabSwitcher({required this.selectedTab, required this.onSelect});

  final _CameraRecordingsViewTab selectedTab;
  final ValueChanged<_CameraRecordingsViewTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _tabItem(
            palette: palette,
            key: const ValueKey<String>('camera_recordings_tab_detections'),
            label: 'Detections',
            selected: selectedTab == _CameraRecordingsViewTab.detections,
            onTap: () => onSelect(_CameraRecordingsViewTab.detections),
          ),
          _tabItem(
            palette: palette,
            key: const ValueKey<String>('camera_recordings_tab_timeline'),
            label: 'Timeline',
            selected: selectedTab == _CameraRecordingsViewTab.timeline,
            onTap: () => onSelect(_CameraRecordingsViewTab.timeline),
          ),
        ],
      ),
    );
  }

  Widget _tabItem({
    required ShiftPalette palette,
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected ? palette.colors.surface : Colors.transparent,
      shape: const StadiumBorder(),
      elevation: selected ? 0.5 : 0,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text(
            label,
            style: ShiftTypography.caption
                .toTextStyle(
                  color: selected ? palette.colors.ink : palette.colors.muted,
                  platform: palette.platform,
                )
                .copyWith(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
          ),
        ),
      ),
    );
  }
}

class _SmartDetectionsQuickStrip extends StatelessWidget {
  const _SmartDetectionsQuickStrip({
    required this.cameraId,
    required this.state,
    required this.snapshotQueue,
    required this.activeColor,
    this.onSelectClip,
  });

  final String cameraId;
  final CameraRecordingsState state;
  final CameraSnapshotQueue snapshotQueue;
  final Color activeColor;
  final ValueChanged<CameraEventClip>? onSelectClip;

  List<CameraEventClip> _smartItems() {
    final page = state.clipsPage;
    if (page == null) return const [];
    final smartFromClips = page.clips.where((c) => c.category.isSmart).toList();
    if (smartFromClips.isNotEmpty) return smartFromClips;

    final synthesized = <CameraEventClip>[];
    for (final marker in page.markers) {
      if (marker.category == CameraDetectionCategory.recording ||
          !isSmartCameraMarker(marker)) {
        continue;
      }
      synthesized.add(
        CameraEventClip(
          id: marker.id,
          category: marker.category,
          smartType: marker.smartType,
          sourceKind: marker.sourceKind,
          label: marker.label,
          confidence: marker.confidence,
          startUs: marker.startUs,
          endUs: marker.endUs,
          peakTsUs: marker.peakTsUs,
          visualFrameId: marker.visualFrameId,
          bbox: marker.bbox,
          thumbnailUrl: marker.thumbnailUrl,
        ),
      );
    }
    return synthesized;
  }

  @override
  Widget build(BuildContext context) {
    final items = _smartItems();
    if (items.isEmpty) return const SizedBox.shrink();
    final palette = ShiftPalette.of(context);

    return Padding(
      key: const ValueKey<String>('camera_timeline_smart_strip'),
      padding: const EdgeInsets.only(bottom: ShiftSpacing.small),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              6,
            ),
            child: Row(
              children: <Widget>[
                Text(
                  'Smart Detections',
                  style: ShiftTypography.label
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 6),
                Text(
                  '${items.length}',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 112,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final clip = items[index];
                final accent = cameraDetectionColor(clip.category.wireName);
                final isSelected = clip.id == state.selectedClipId;
                final timeLabel = DateFormat('HH:mm')
                    .format(clip.startAt.toLocal());
                final confPct = clip.confidencePercent;

                return SizedBox(
                  width: 132,
                  child: Material(
                    color: palette.colors.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(ShiftRadii.small),
                      side: BorderSide(
                        color: isSelected ? activeColor : palette.colors.line,
                        width: isSelected ? 2 : 1,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: ValueKey<String>(
                        'camera_smart_strip_item_${clip.id}',
                      ),
                      onTap: onSelectClip == null
                          ? null
                          : () => onSelectClip!(clip),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          CameraBlockThumbnail(
                            cameraId: cameraId,
                            blockId: clip.catalogEntryId ?? '',
                            snapshotQueue: snapshotQueue,
                            width: 132,
                            height: 68,
                            fallbackIcon: cameraDetectionIcon(clip.category),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: accent.withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        clip.effectiveLabel,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: palette.colors.ink,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                    const Spacer(),
                                    if (confPct != null)
                                      Text(
                                        '$confPct%',
                                        style: TextStyle(
                                          color: palette.colors.muted,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  timeLabel,
                                  style: ShiftTypography.caption
                                      .toTextStyle(
                                        color: palette.colors.muted,
                                        platform: palette.platform,
                                      )
                                      .copyWith(fontSize: 10),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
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
    this.markers = const [],
  });

  final String cameraId;
  final CameraTimelineBlock block;
  final CameraSnapshotQueue snapshotQueue;
  final Color recordedColor;
  final Color activeColor;
  final bool isActive;
  final VoidCallback? onTap;
  final List<CameraEventMarker> markers;

  List<({CameraDetectionCategory category, int count})> _summarizeMarkers() {
    if (markers.isEmpty) return const [];
    final counts = <CameraDetectionCategory, int>{};
    for (final marker in markers) {
      counts[marker.category] = (counts[marker.category] ?? 0) + 1;
    }
    final summary =
        [
          for (final entry in counts.entries)
            (category: entry.key, count: entry.value),
        ]..sort((a, b) {
          final aSmart = a.category.isSmart ? 0 : 1;
          final bSmart = b.category.isSmart ? 0 : 1;
          if (aSmart != bSmart) return aSmart.compareTo(bSmart);
          return b.count.compareTo(a.count);
        });
    return summary.take(3).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final localTime = DateFormat('HH:mm').format(block.startAt.toLocal());
    final durationLabel = formatRecordingDuration(block.duration);
    final thumbId = (block.entryId?.trim().isNotEmpty == true)
        ? block.entryId!.trim()
        : block.id.trim();
    final markerSummary = _summarizeMarkers();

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
                          CameraBlockThumbnail(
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
                                if (markerSummary.isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 5),
                                  Wrap(
                                    spacing: 4,
                                    runSpacing: 4,
                                    children: <Widget>[
                                      for (final item in markerSummary)
                                        _MarkerBadge(
                                          category: item.category,
                                          count: item.count,
                                        ),
                                    ],
                                  ),
                                ],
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

/// Authenticated recording-block thumbnail loader shared by timeline rows,
/// event clip cards, and semantic search result cards.
class CameraBlockThumbnail extends StatefulWidget {
  const CameraBlockThumbnail({
    super.key,
    required this.cameraId,
    required this.blockId,
    required this.snapshotQueue,
    this.width = 108,
    this.height = 61,
    this.isActive = false,
    this.activeColor,
    this.fallbackIcon = Icons.videocam_outlined,
  });

  final String cameraId;
  final String blockId;
  final CameraSnapshotQueue snapshotQueue;
  final double width;
  final double height;
  final bool isActive;
  final Color? activeColor;
  final IconData fallbackIcon;

  @override
  State<CameraBlockThumbnail> createState() => _CameraBlockThumbnailState();
}

class _CameraBlockThumbnailState extends State<CameraBlockThumbnail> {
  Uint8List? _bytes;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant CameraBlockThumbnail oldWidget) {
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
        width: widget.width,
        height: widget.height,
        borderRadius: ShiftRadii.small,
      );
    } else {
      content = _placeholder(palette);
    }

    return Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        border: widget.isActive && widget.activeColor != null
            ? Border.all(color: widget.activeColor!, width: 2.5)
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
        child: Icon(widget.fallbackIcon, size: 20, color: palette.colors.muted),
      ),
    );
  }
}

class _MarkerBadge extends StatelessWidget {
  const _MarkerBadge({required this.category, required this.count});

  final CameraDetectionCategory category;
  final int count;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final accent = cameraDetectionColor(category.wireName);
    final text = count > 1 ? '${category.label} ×$count' : category.label;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent.withValues(alpha: 0.45), width: 0.75),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(
            text,
            style: ShiftTypography.caption
                .toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(fontSize: 10.5, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _CameraTimelineSearchSection extends StatefulWidget {
  const _CameraTimelineSearchSection({
    required this.state,
    required this.snapshotQueue,
    required this.onSearch,
    this.onClear,
    this.onSelectHit,
  });

  final CameraRecordingsState state;
  final CameraSnapshotQueue snapshotQueue;
  final void Function(String query, String? objectClass) onSearch;
  final VoidCallback? onClear;
  final ValueChanged<CameraSemanticSearchHit>? onSelectHit;

  @override
  State<_CameraTimelineSearchSection> createState() =>
      _CameraTimelineSearchSectionState();
}

class _CameraTimelineSearchSectionState
    extends State<_CameraTimelineSearchSection> {
  late final TextEditingController _controller;
  final FocusNode _focusNode = FocusNode();
  String? _objectClass;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.state.searchQuery);
    _objectClass = widget.state.searchObjectClass;
    _focusNode.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _CameraTimelineSearchSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.searchQuery != widget.state.searchQuery &&
        widget.state.searchQuery.isEmpty &&
        _controller.text.isNotEmpty) {
      _controller.clear();
    }
    if (oldWidget.state.searchObjectClass != widget.state.searchObjectClass) {
      _objectClass = widget.state.searchObjectClass;
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_onFocusChanged)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final query = _controller.text.trim();
    if (query.isEmpty) {
      _clear();
      return;
    }
    widget.onSearch(query, _objectClass);
  }

  void _clear() {
    _controller.clear();
    setState(() => _objectClass = null);
    widget.onClear?.call();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final showClear =
        widget.state.searchExecuted || _controller.text.trim().isNotEmpty;
    final showSubjectChips = _focusNode.hasFocus || showClear;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        0,
        ShiftSpacing.side,
        6,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    key: const ValueKey<String>('camera_timeline_search_input'),
                    controller: _controller,
                    focusNode: _focusNode,
                    textInputAction: TextInputAction.search,
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) => _submit(),
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Search clips (e.g. person in red jacket)',
                      hintStyle: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                      prefixIcon: Icon(
                        Icons.auto_awesome_rounded,
                        size: 16,
                        color: palette.colors.muted,
                      ),
                      suffixIcon: showClear
                          ? IconButton(
                              key: const ValueKey<String>(
                                'camera_timeline_search_clear',
                              ),
                              tooltip: 'Clear search',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 32,
                                minHeight: 32,
                              ),
                              icon: Icon(
                                Icons.close_rounded,
                                size: 16,
                                color: palette.colors.muted,
                              ),
                              onPressed: _clear,
                            )
                          : null,
                      filled: true,
                      fillColor: palette.colors.subtle,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                height: 36,
                child: FilledButton(
                  key: const ValueKey<String>('camera_timeline_search_submit'),
                  onPressed: widget.state.isSearching ? null : _submit,
                  style: FilledButton.styleFrom(
                    backgroundColor: palette.colors.ink,
                    foregroundColor: palette.colors.surface,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    minimumSize: const Size(0, 36),
                    shape: const StadiumBorder(),
                  ),
                  child: const Text('Search'),
                ),
              ),
            ],
          ),
          if (showSubjectChips) ...<Widget>[
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  for (final option
                      in cameraSemanticSubjectOptions) ...<Widget>[
                    _CompactFilterChip(
                      label: option.label,
                      selected: _objectClass == option.wire,
                      onTap: () {
                        setState(() => _objectClass = option.wire);
                        if (_controller.text.trim().isNotEmpty &&
                            widget.state.searchExecuted) {
                          widget.onSearch(_controller.text.trim(), option.wire);
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
          ],
          if (widget.state.isSearching)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (!widget.state.isSearching && widget.state.searchUnavailable)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _CalmSearchNotice(
                icon: Icons.cloud_off_outlined,
                text: 'Visual search workers unavailable',
              ),
            )
          else if (!widget.state.isSearching &&
              widget.state.searchError != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _CalmSearchNotice(
                icon: Icons.error_outline_rounded,
                text: widget.state.searchError!,
              ),
            )
          else if (!widget.state.isSearching &&
              widget.state.searchExecuted &&
              widget.state.searchResults.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'No matching clips found for this day',
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            )
          else if (widget.state.searchResults.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            for (
              var i = 0;
              i < widget.state.searchResults.length;
              i++
            ) ...<Widget>[
              _TimelineSearchHitCard(
                key: ValueKey<String>('camera_timeline_search_hit_$i'),
                hit: widget.state.searchResults[i],
                snapshotQueue: widget.snapshotQueue,
                onTap: () =>
                    widget.onSelectHit?.call(widget.state.searchResults[i]),
              ),
              if (i < widget.state.searchResults.length - 1)
                const SizedBox(height: 6),
            ],
          ],
        ],
      ),
    );
  }
}

class _CalmSearchNotice extends StatelessWidget {
  const _CalmSearchNotice({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(ShiftRadii.small),
      ),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 16, color: palette.colors.muted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TimelineSearchHitCard extends StatelessWidget {
  const _TimelineSearchHitCard({
    super.key,
    required this.hit,
    required this.snapshotQueue,
    required this.onTap,
  });

  final CameraSemanticSearchHit hit;
  final CameraSnapshotQueue snapshotQueue;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final subjectRaw = hit.objectClass ?? hit.regionKind;
    final subjectLabel = subjectRaw.trim().isEmpty
        ? 'Scene'
        : '${subjectRaw.trim()[0].toUpperCase()}${subjectRaw.trim().substring(1).replaceAll('_', ' ')}';
    final accent = cameraDetectionColor(subjectRaw);
    final timeLabel = DateFormat('HH:mm:ss').format(hit.bestAt.toLocal());

    return Material(
      color: palette.colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        side: BorderSide(color: palette.colors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: <Widget>[
              CameraBlockThumbnail(
                cameraId: hit.cameraSourceId,
                blockId: hit.catalogEntryId ?? '',
                snapshotQueue: snapshotQueue,
                width: 84,
                height: 50,
                fallbackIcon: cameraSubjectIcon(hit.objectClass),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: palette.colors.ink,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            '${hit.scorePercent}%',
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: palette.colors.surface,
                                  platform: palette.platform,
                                )
                                .copyWith(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            subjectLabel,
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        Text(
                          timeLabel,
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ],
                    ),
                    if (hit.captionText != null) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        hit.captionText!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                    if (hit.dominantColors.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        hit.dominantColors.take(3).join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption
                            .toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            )
                            .copyWith(fontSize: 10.5),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DetectionsAndClipsSection extends StatelessWidget {
  const _DetectionsAndClipsSection({
    required this.cameraId,
    required this.state,
    required this.snapshotQueue,
    required this.activeColor,
    this.onSelectMode,
    this.onSelectCategory,
    this.onChangeMinConfidence,
    this.onChangePage,
    this.onToggleMutedSource,
    this.onToggleMutedLabel,
    this.onChangeMinSeverity,
    this.onResetVisibilityFilters,
    this.onSelectClip,
  });

  final String cameraId;
  final CameraRecordingsState state;
  final CameraSnapshotQueue snapshotQueue;
  final Color activeColor;
  final ValueChanged<CameraDetectionMode>? onSelectMode;
  final ValueChanged<CameraDetectionCategory>? onSelectCategory;
  final ValueChanged<int>? onChangeMinConfidence;
  final ValueChanged<int>? onChangePage;
  final ValueChanged<String>? onToggleMutedSource;
  final ValueChanged<String>? onToggleMutedLabel;
  final ValueChanged<int>? onChangeMinSeverity;
  final VoidCallback? onResetVisibilityFilters;
  final ValueChanged<CameraEventClip>? onSelectClip;

  static const List<CameraDetectionCategory> _smartCategories = [
    CameraDetectionCategory.all,
    CameraDetectionCategory.person,
    CameraDetectionCategory.vehicle,
    CameraDetectionCategory.animal,
    CameraDetectionCategory.package,
  ];

  static const List<CameraDetectionCategory> _basicCategories = [
    CameraDetectionCategory.motion,
    CameraDetectionCategory.cameraEvent,
  ];

  void _openConfidenceSheet(BuildContext context) {
    final onChange = onChangeMinConfidence;
    if (onChange == null) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: ShiftPalette.of(context).colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      builder: (_) => _MinConfidenceSheet(
        initialValue: state.minConfidence,
        onApply: onChange,
      ),
    );
  }

  void _openSourcesSheet(BuildContext context) {
    final page = state.clipsPage;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: ShiftPalette.of(context).colors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(ShiftRadii.sheet),
        ),
      ),
      builder: (_) => _SourcesAndNoiseSheet(
        initialMutedSources: state.mutedSources,
        initialMutedLabels: state.mutedLabels,
        initialMinSeverity: state.minSeverity,
        sourceCounts: page?.sourceCounts ?? const {},
        labelCounts: page?.labelCounts ?? const [],
        onToggleMutedSource: onToggleMutedSource,
        onToggleMutedLabel: onToggleMutedLabel,
        onChangeMinSeverity: onChangeMinSeverity,
        onReset: onResetVisibilityFilters,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final page = state.clipsPage;
    final counts = page?.counts ?? const <String, int>{};
    final customCount = counts['custom_detection'] ?? 0;
    final categories = <CameraDetectionCategory>[
      ..._smartCategories,
      if (customCount > 0) CameraDetectionCategory.customDetection,
      if (state.clipsMode != CameraDetectionMode.smart) ..._basicCategories,
    ];
    final clips = page?.clips ?? const <CameraEventClip>[];
    final filterCount = state.activeVisibilityFilterCount;
    final hasSourcesControl =
        onToggleMutedSource != null ||
        onToggleMutedLabel != null ||
        onChangeMinSeverity != null ||
        onResetVisibilityFilters != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        0,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (final mode in CameraDetectionMode.values) ...<Widget>[
                  _CompactFilterChip(
                    key: ValueKey<String>('camera_clips_mode_${mode.wireName}'),
                    label: counts[mode.wireName] != null
                        ? '${mode.label} ${counts[mode.wireName]}'
                        : mode.label,
                    selected: state.clipsMode == mode,
                    onTap: onSelectMode == null
                        ? null
                        : () => onSelectMode!(mode),
                  ),
                  const SizedBox(width: 6),
                ],
                _CompactFilterChip(
                  key: const ValueKey<String>('camera_clips_confidence_button'),
                  label: 'Min conf: ${state.minConfidence}%',
                  icon: Icons.tune_rounded,
                  selected: false,
                  onTap: onChangeMinConfidence == null
                      ? null
                      : () => _openConfidenceSheet(context),
                ),
                if (hasSourcesControl) ...<Widget>[
                  const SizedBox(width: 6),
                  _CompactFilterChip(
                    key: const ValueKey<String>('camera_clips_sources_button'),
                    label: filterCount > 0
                        ? 'Sources ($filterCount)'
                        : 'Sources',
                    icon: Icons.filter_list_rounded,
                    selected: filterCount > 0,
                    onTap: () => _openSourcesSheet(context),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: <Widget>[
                for (final cat in categories) ...<Widget>[
                  _CompactFilterChip(
                    key: ValueKey<String>(
                      'camera_clips_category_${cat.wireName}',
                    ),
                    icon: cat == CameraDetectionCategory.all
                        ? null
                        : cameraDetectionIcon(cat),
                    label:
                        (cat != CameraDetectionCategory.all &&
                            counts[cat.wireName] != null)
                        ? '${cat.label} ${counts[cat.wireName]}'
                        : cat.label,
                    selected: state.clipsCategory == cat,
                    accentColor: cat == CameraDetectionCategory.all
                        ? null
                        : cameraDetectionColor(cat.wireName),
                    onTap: onSelectCategory == null
                        ? null
                        : () => onSelectCategory!(cat),
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
          if (state.isLoadingClips)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          if (state.clipsError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _CalmSearchNotice(
                icon: Icons.info_outline_rounded,
                text: state.clipsError!,
              ),
            ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Detections & Clips',
                  style: ShiftTypography.label
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (page != null)
                Text(
                  '${page.totalCount}',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (clips.isEmpty && !state.isLoadingClips)
            if (state.clipsMode == CameraDetectionMode.smart)
              Container(
                key: const ValueKey<String>('camera_clips_smart_empty'),
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.medium,
                  vertical: ShiftSpacing.large,
                ),
                decoration: BoxDecoration(
                  color: palette.colors.subtle,
                  borderRadius: BorderRadius.circular(ShiftRadii.small),
                ),
                child: Column(
                  children: <Widget>[
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 28,
                      color: palette.colors.muted,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'No smart object detections for this day',
                      textAlign: TextAlign.center,
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (onSelectMode != null) ...<Widget>[
                      const SizedBox(height: 10),
                      OutlinedButton(
                        key: const ValueKey<String>(
                          'camera_clips_show_all_button',
                        ),
                        onPressed: () => onSelectMode!(CameraDetectionMode.all),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: palette.colors.ink,
                          side: BorderSide(color: palette.colors.outline),
                          shape: const StadiumBorder(),
                        ),
                        child: const Text('Show all events & recordings'),
                      ),
                    ],
                  ],
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(
                  children: <Widget>[
                    Text(
                      'No detections match the current filter.',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                    if (state.hasActiveVisibilityFilters &&
                        onResetVisibilityFilters != null) ...<Widget>[
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: onResetVisibilityFilters,
                        child: const Text('Reset filters'),
                      ),
                    ],
                  ],
                ),
              )
          else
            for (var i = 0; i < clips.length; i++) ...<Widget>[
              _EventClipCard(
                key: ValueKey<String>('camera_event_clip_${clips[i].id}'),
                cameraId: cameraId,
                clip: clips[i],
                snapshotQueue: snapshotQueue,
                isSelected: clips[i].id == state.selectedClipId,
                activeColor: activeColor,
                onTap: () => onSelectClip?.call(clips[i]),
              ),
              if (i < clips.length - 1) const SizedBox(height: 6),
            ],
          if (page != null && page.totalPages > 1) ...<Widget>[
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                TextButton(
                  key: const ValueKey<String>('camera_clips_prev_page'),
                  onPressed: (page.page > 1 && onChangePage != null)
                      ? () => onChangePage!(page.page - 1)
                      : null,
                  child: const Text('Prev'),
                ),
                Text(
                  'Page ${page.page} of ${page.totalPages}',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
                TextButton(
                  key: const ValueKey<String>('camera_clips_next_page'),
                  onPressed:
                      (page.page < page.totalPages && onChangePage != null)
                      ? () => onChangePage!(page.page + 1)
                      : null,
                  child: const Text('Next'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _EventClipCard extends StatelessWidget {
  const _EventClipCard({
    super.key,
    required this.cameraId,
    required this.clip,
    required this.snapshotQueue,
    required this.isSelected,
    required this.activeColor,
    required this.onTap,
  });

  final String cameraId;
  final CameraEventClip clip;
  final CameraSnapshotQueue snapshotQueue;
  final bool isSelected;
  final Color activeColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final accent = cameraDetectionColor(clip.category.wireName);
    final timeLabel = DateFormat('HH:mm:ss').format(clip.startAt.toLocal());
    final durationLabel = formatRecordingDuration(clip.duration);
    final confPct = clip.confidencePercent;

    return Material(
      color: palette.colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        side: BorderSide(
          color: isSelected ? activeColor : palette.colors.line,
          width: isSelected ? 2.0 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: <Widget>[
              CameraBlockThumbnail(
                cameraId: cameraId,
                blockId: clip.catalogEntryId ?? '',
                snapshotQueue: snapshotQueue,
                width: 84,
                height: 50,
                isActive: isSelected,
                activeColor: activeColor,
                fallbackIcon: cameraDetectionIcon(clip.category),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: accent,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 5),
                        Icon(
                          cameraDetectionIcon(clip.category),
                          size: 14,
                          color: palette.colors.ink,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            clip.effectiveLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.label
                                .toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                )
                                .copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (confPct != null) ...<Widget>[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '$confPct%',
                              style: ShiftTypography.caption
                                  .toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  )
                                  .copyWith(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$timeLabel · $durationLabel',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                    if (clip.captionText != null) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        clip.captionText!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ] else if (clip.dominantColors.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        clip.dominantColors.take(3).join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactFilterChip extends StatelessWidget {
  const _CompactFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.accentColor,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final IconData? icon;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = selected
        ? (accentColor ?? palette.colors.ink)
        : palette.colors.subtle;
    final fg = selected ? Colors.white : palette.colors.ink;
    return Material(
      color: bg,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                Icon(icon, size: 13, color: fg),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: ShiftTypography.caption
                    .toTextStyle(color: fg, platform: palette.platform)
                    .copyWith(fontSize: 11.5, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MinConfidenceSheet extends StatefulWidget {
  const _MinConfidenceSheet({
    required this.initialValue,
    required this.onApply,
  });

  final int initialValue;
  final ValueChanged<int> onApply;

  @override
  State<_MinConfidenceSheet> createState() => _MinConfidenceSheetState();
}

class _MinConfidenceSheetState extends State<_MinConfidenceSheet> {
  late int _value;

  @override
  void initState() {
    super.initState();
    _value = widget.initialValue.clamp(30, 95);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          0,
          ShiftSpacing.side,
          ShiftSpacing.large,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Minimum confidence: $_value%',
              style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Slider(
              value: _value.toDouble(),
              min: 30,
              max: 95,
              divisions: 13,
              label: '$_value%',
              onChanged: (next) => setState(() => _value = next.round()),
            ),
            const SizedBox(height: ShiftSpacing.small),
            FilledButton(
              onPressed: () {
                widget.onApply(_value);
                Navigator.of(context).pop();
              },
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourcesAndNoiseSheet extends StatefulWidget {
  const _SourcesAndNoiseSheet({
    required this.initialMutedSources,
    required this.initialMutedLabels,
    required this.initialMinSeverity,
    required this.sourceCounts,
    required this.labelCounts,
    this.onToggleMutedSource,
    this.onToggleMutedLabel,
    this.onChangeMinSeverity,
    this.onReset,
  });

  final Set<String> initialMutedSources;
  final Set<String> initialMutedLabels;
  final int initialMinSeverity;
  final Map<String, int> sourceCounts;
  final List<CameraLabelFacet> labelCounts;
  final ValueChanged<String>? onToggleMutedSource;
  final ValueChanged<String>? onToggleMutedLabel;
  final ValueChanged<int>? onChangeMinSeverity;
  final VoidCallback? onReset;

  @override
  State<_SourcesAndNoiseSheet> createState() => _SourcesAndNoiseSheetState();
}

class _SourcesAndNoiseSheetState extends State<_SourcesAndNoiseSheet> {
  static const List<({String key, String label})> _sourceSpecs = [
    (key: 'visual_ai', label: 'Visual AI'),
    (key: 'vantage_sdk', label: 'Vantage SDK'),
    (key: 'mqtt', label: 'MQTT'),
    (key: 'vapix', label: 'VAPIX'),
    (key: 'plugin', label: 'Plugin'),
  ];

  static const List<({int value, String label})> _severitySpecs = [
    (value: 0, label: 'All'),
    (value: 1, label: 'Info+'),
    (value: 2, label: 'Low+'),
    (value: 3, label: 'Medium+'),
    (value: 4, label: 'High+'),
  ];

  late Set<String> _mutedSources;
  late Set<String> _mutedLabels;
  late int _minSeverity;

  @override
  void initState() {
    super.initState();
    _mutedSources = Set<String>.of(widget.initialMutedSources);
    _mutedLabels = Set<String>.of(widget.initialMutedLabels);
    _minSeverity = widget.initialMinSeverity;
  }

  void _toggleSource(String key) {
    setState(() {
      if (!_mutedSources.remove(key)) {
        _mutedSources.add(key);
      }
    });
    widget.onToggleMutedSource?.call(key);
  }

  void _toggleLabel(String labelKey) {
    setState(() {
      if (!_mutedLabels.remove(labelKey)) {
        _mutedLabels.add(labelKey);
      }
    });
    widget.onToggleMutedLabel?.call(labelKey);
  }

  void _selectSeverity(int value) {
    setState(() => _minSeverity = value);
    widget.onChangeMinSeverity?.call(value);
  }

  void _reset() {
    setState(() {
      _mutedSources.clear();
      _mutedLabels.clear();
      _minSeverity = 0;
    });
    widget.onReset?.call();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final hasActive =
        _mutedSources.isNotEmpty || _mutedLabels.isNotEmpty || _minSeverity > 0;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          0,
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
                    'Sources & Noise Control',
                    style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey<String>('camera_sources_reset_button'),
                  onPressed: hasActive || widget.onReset != null
                      ? _reset
                      : null,
                  child: const Text('Reset filters'),
                ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.small),
            Text(
              'Event sources',
              style: ShiftTypography.label
                  .toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  )
                  .copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final spec in _sourceSpecs)
                  _ToggleMuteChip(
                    key: ValueKey<String>('camera_source_toggle_${spec.key}'),
                    label:
                        '${spec.label} ${widget.sourceCounts[spec.key] ?? 0}',
                    muted: _mutedSources.contains(spec.key),
                    onTap: widget.onToggleMutedSource == null
                        ? null
                        : () => _toggleSource(spec.key),
                  ),
              ],
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              'Minimum severity',
              style: ShiftTypography.label
                  .toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  )
                  .copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final sev in _severitySpecs)
                  _CompactFilterChip(
                    key: ValueKey<String>(
                      'camera_severity_option_${sev.value}',
                    ),
                    label: sev.label,
                    selected: _minSeverity == sev.value,
                    onTap: widget.onChangeMinSeverity == null
                        ? null
                        : () => _selectSeverity(sev.value),
                  ),
              ],
            ),
            if (widget.labelCounts.isNotEmpty) ...<Widget>[
              const SizedBox(height: ShiftSpacing.medium),
              Text(
                'Labels (tap to mute)',
                style: ShiftTypography.label
                    .toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final facet in widget.labelCounts)
                    _ToggleMuteChip(
                      key: ValueKey<String>(
                        'camera_label_toggle_${facet.labelKey}',
                      ),
                      label: '${facet.label} ${facet.count}',
                      muted: _mutedLabels.contains(facet.labelKey),
                      onTap: widget.onToggleMutedLabel == null
                          ? null
                          : () => _toggleLabel(facet.labelKey),
                    ),
                ],
              ),
            ],
            const SizedBox(height: ShiftSpacing.medium),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }
}

class _ToggleMuteChip extends StatelessWidget {
  const _ToggleMuteChip({
    super.key,
    required this.label,
    required this.muted,
    required this.onTap,
  });

  final String label;
  final bool muted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = muted
        ? palette.colors.subtle
        : palette.colors.brand.withValues(alpha: 0.14);
    final border = muted
        ? palette.colors.line
        : palette.colors.brand.withValues(alpha: 0.55);
    final fg = muted ? palette.colors.muted : palette.colors.ink;
    return Material(
      color: bg,
      shape: StadiumBorder(side: BorderSide(color: border, width: 0.9)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                muted ? Icons.visibility_off_outlined : Icons.check_rounded,
                size: 13,
                color: fg,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: ShiftTypography.caption
                    .toTextStyle(color: fg, platform: palette.platform)
                    .copyWith(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      decoration: muted ? TextDecoration.lineThrough : null,
                    ),
              ),
            ],
          ),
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
