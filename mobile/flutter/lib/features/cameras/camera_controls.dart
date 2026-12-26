import 'dart:async';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import 'camera_models.dart';
import 'camera_ptz_controller.dart';

/// Sleek pill trigger for choosing camera stream quality (`Auto`, `High`, `Medium`, `Low`).
class CameraQualityPill extends StatelessWidget {
  const CameraQualityPill({
    super.key,
    required this.label,
    required this.onPressed,
    this.onDarkOverlay = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool onDarkOverlay;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = onDarkOverlay
        ? Colors.black.withValues(alpha: 0.56)
        : palette.colors.subtle;
    final fg = onDarkOverlay ? Colors.white : palette.colors.ink;
    final border = onDarkOverlay
        ? Border.all(color: Colors.white24, width: 0.75)
        : Border.all(color: palette.colors.line, width: 0.75);

    return Tooltip(
      message: 'Stream quality',
      child: Semantics(
        button: true,
        label: 'Stream quality: $label',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onPressed,
            borderRadius: BorderRadius.circular(999),
            child: Ink(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(999),
                border: border,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    label,
                    style: ShiftTypography.caption
                        .toTextStyle(color: fg, platform: palette.platform)
                        .copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 2),
                  Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: fg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens a Shift modal bottom sheet for choosing `Auto` or a specific [CameraStreamProfile].
Future<void> showCameraQualitySheet(
  BuildContext context, {
  required List<CameraStreamProfile> profiles,
  required String? selectedProfileId,
  required ValueChanged<String?> onSelect,
}) {
  final palette = ShiftPalette.of(context);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: palette.colors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetContext) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.small,
            ShiftSpacing.side,
            ShiftSpacing.medium,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: ShiftSpacing.small),
                  decoration: BoxDecoration(
                    color: palette.colors.line,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: ShiftSpacing.xsmall),
                child: Text(
                  'Stream quality',
                  style: ShiftTypography.title.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
              ),
              _QualityOptionTile(
                key: const ValueKey<String>('camera_quality_option_auto'),
                title: 'Auto (recommended)',
                subtitle: 'Server picks the best profile for your screen',
                selected: selectedProfileId == null,
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  onSelect(null);
                },
              ),
              for (final profile in profiles)
                _QualityOptionTile(
                  key: ValueKey<String>('camera_quality_option_${profile.id}'),
                  title: profile.displayLabel,
                  subtitle: _profileSubtitle(profile),
                  selected: selectedProfileId == profile.id,
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    onSelect(profile.id);
                  },
                ),
            ],
          ),
        ),
      );
    },
  );
}

String? _profileSubtitle(CameraStreamProfile profile) {
  final parts = <String>[
    if (profile.codecHint?.trim().isNotEmpty == true)
      profile.codecHint!.trim().toUpperCase(),
    if (profile.containerHint?.trim().isNotEmpty == true)
      profile.containerHint!.trim().toUpperCase(),
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

class _QualityOptionTile extends StatelessWidget {
  const _QualityOptionTile({
    super.key,
    required this.title,
    this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(ShiftRadii.small),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: palette.minTapTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty)
                      Text(
                        subtitle!,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                  ],
                ),
              ),
              if (selected)
                Icon(Icons.check_rounded, size: 20, color: palette.colors.ink),
            ],
          ),
        ),
      ),
    );
  }
}

/// Portrait PTZ control panel shown below the live status row.
class CameraPtzPanel extends StatelessWidget {
  const CameraPtzPanel({super.key, required this.controller});

  final CameraPtzController controller;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.xsmall,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: palette.colors.surface,
          borderRadius: BorderRadius.circular(ShiftRadii.surface),
          border: Border.all(color: palette.colors.line, width: 0.75),
        ),
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            if (controller.routeMissing) {
              return Row(
                children: <Widget>[
                  Icon(
                    Icons.info_outline_rounded,
                    size: 18,
                    color: palette.colors.muted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'PTZ control from the phone needs a ServiceRadar server update.',
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              );
            }

            final showPanTilt =
                controller.capabilities.panTilt ||
                !controller.capabilities.isSupported;
            final showZoom =
                controller.capabilities.zoom ||
                !controller.capabilities.isSupported;
            final presets = controller.presets;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text(
                      'PTZ control',
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w700),
                    ),
                    if (controller.controllerName != null &&
                        controller.controllerName!.isNotEmpty) ...<Widget>[
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Active: ${controller.controllerName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                    ] else
                      const Spacer(),
                    if (controller.isControlledByMe)
                      TextButton(
                        key: const ValueKey<String>('camera_ptz_release'),
                        onPressed: () => unawaited(controller.release()),
                        style: TextButton.styleFrom(
                          foregroundColor: palette.colors.ink,
                          backgroundColor: palette.colors.subtle,
                          minimumSize: const Size(0, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          shape: const StadiumBorder(),
                        ),
                        child: const Text('Release'),
                      ),
                  ],
                ),
                if (controller.isLoading && !controller.prepared)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else ...<Widget>[
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      if (showPanTilt)
                        _PtzDPad(controller: controller, compact: false),
                      if (showZoom) ...<Widget>[
                        if (showPanTilt) const SizedBox(width: 24),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            _PtzHoldButton(
                              key: const ValueKey<String>('camera_ptz_zoom_in'),
                              icon: Icons.add_rounded,
                              label: 'Zoom in',
                              active: controller.activeDirection == 'zoom_in',
                              compact: false,
                              onStart: () =>
                                  unawaited(controller.startMove(zoom: 1)),
                              onStop: () => unawaited(controller.stopMove()),
                            ),
                            const SizedBox(height: 12),
                            _PtzHoldButton(
                              key: const ValueKey<String>(
                                'camera_ptz_zoom_out',
                              ),
                              icon: Icons.remove_rounded,
                              label: 'Zoom out',
                              active: controller.activeDirection == 'zoom_out',
                              compact: false,
                              onStart: () =>
                                  unawaited(controller.startMove(zoom: -1)),
                              onStop: () => unawaited(controller.stopMove()),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                  if (presets.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 12),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: <Widget>[
                          for (final preset in presets) ...<Widget>[
                            ActionChip(
                              key: ValueKey<String>(
                                'camera_ptz_preset_${preset.id}',
                              ),
                              label: Text(preset.name),
                              backgroundColor: palette.colors.subtle,
                              side: BorderSide.none,
                              shape: const StadiumBorder(),
                              onPressed: () =>
                                  unawaited(controller.goToPreset(preset.id)),
                            ),
                            const SizedBox(width: 8),
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (controller.notice != null &&
                      controller.notice!.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      controller.notice!,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Compact translucent floating PTZ pad for fullscreen mode.
class CameraPtzOverlayPad extends StatelessWidget {
  const CameraPtzOverlayPad({super.key, required this.controller});

  final CameraPtzController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        if (controller.routeMissing) {
          return Container(
            constraints: const BoxConstraints(maxWidth: 230),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(ShiftRadii.surface),
              border: Border.all(color: Colors.white24, width: 0.75),
            ),
            child: const Text(
              'PTZ control from the phone needs a ServiceRadar server update.',
              style: TextStyle(color: Colors.white, fontSize: 12),
            ),
          );
        }

        final showPanTilt =
            controller.capabilities.panTilt ||
            !controller.capabilities.isSupported;
        final showZoom =
            controller.capabilities.zoom ||
            !controller.capabilities.isSupported;
        if (!showPanTilt && !showZoom) return const SizedBox.shrink();

        return ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: Colors.white24, width: 0.75),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (showPanTilt)
                    _PtzDPad(
                      controller: controller,
                      compact: true,
                      onDarkOverlay: true,
                    ),
                  if (showZoom) ...<Widget>[
                    if (showPanTilt) const SizedBox(width: 8),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _PtzHoldButton(
                          icon: Icons.add_rounded,
                          label: 'Zoom in',
                          active: controller.activeDirection == 'zoom_in',
                          compact: true,
                          onDarkOverlay: true,
                          onStart: () =>
                              unawaited(controller.startMove(zoom: 1)),
                          onStop: () => unawaited(controller.stopMove()),
                        ),
                        const SizedBox(height: 6),
                        _PtzHoldButton(
                          icon: Icons.remove_rounded,
                          label: 'Zoom out',
                          active: controller.activeDirection == 'zoom_out',
                          compact: true,
                          onDarkOverlay: true,
                          onStart: () =>
                              unawaited(controller.startMove(zoom: -1)),
                          onStop: () => unawaited(controller.stopMove()),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PtzDPad extends StatelessWidget {
  const _PtzDPad({
    required this.controller,
    required this.compact,
    this.onDarkOverlay = false,
  });

  final CameraPtzController controller;
  final bool compact;
  final bool onDarkOverlay;

  @override
  Widget build(BuildContext context) {
    final gap = compact ? 4.0 : 6.0;
    final btnSize = compact ? 36.0 : 44.0;
    final bg = onDarkOverlay ? Colors.white24 : null;
    final fg = onDarkOverlay ? Colors.white : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _PtzHoldButton(
          key: compact ? null : const ValueKey<String>('camera_ptz_up'),
          icon: Icons.keyboard_arrow_up_rounded,
          label: 'Pan up',
          active: controller.activeDirection == 'up',
          compact: compact,
          onDarkOverlay: onDarkOverlay,
          onStart: () => unawaited(controller.startMove(tilt: 1)),
          onStop: () => unawaited(controller.stopMove()),
        ),
        SizedBox(height: gap),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _PtzHoldButton(
              key: compact ? null : const ValueKey<String>('camera_ptz_left'),
              icon: Icons.keyboard_arrow_left_rounded,
              label: 'Pan left',
              active: controller.activeDirection == 'left',
              compact: compact,
              onDarkOverlay: onDarkOverlay,
              onStart: () => unawaited(controller.startMove(pan: -1)),
              onStop: () => unawaited(controller.stopMove()),
            ),
            SizedBox(width: gap),
            Semantics(
              button: true,
              label: 'Stop PTZ',
              child: Material(
                color: bg ?? ShiftPalette.of(context).colors.subtle,
                shape: const CircleBorder(),
                child: InkWell(
                  key: compact
                      ? null
                      : const ValueKey<String>('camera_ptz_stop'),
                  customBorder: const CircleBorder(),
                  onTap: () => unawaited(controller.stopMove()),
                  child: SizedBox(
                    width: btnSize,
                    height: btnSize,
                    child: Icon(
                      Icons.stop_rounded,
                      size: compact ? 18 : 20,
                      color: fg ?? ShiftPalette.of(context).colors.ink,
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: gap),
            _PtzHoldButton(
              key: compact ? null : const ValueKey<String>('camera_ptz_right'),
              icon: Icons.keyboard_arrow_right_rounded,
              label: 'Pan right',
              active: controller.activeDirection == 'right',
              compact: compact,
              onDarkOverlay: onDarkOverlay,
              onStart: () => unawaited(controller.startMove(pan: 1)),
              onStop: () => unawaited(controller.stopMove()),
            ),
          ],
        ),
        SizedBox(height: gap),
        _PtzHoldButton(
          key: compact ? null : const ValueKey<String>('camera_ptz_down'),
          icon: Icons.keyboard_arrow_down_rounded,
          label: 'Pan down',
          active: controller.activeDirection == 'down',
          compact: compact,
          onDarkOverlay: onDarkOverlay,
          onStart: () => unawaited(controller.startMove(tilt: -1)),
          onStop: () => unawaited(controller.stopMove()),
        ),
      ],
    );
  }
}

class _PtzHoldButton extends StatelessWidget {
  const _PtzHoldButton({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.compact,
    required this.onStart,
    required this.onStop,
    this.onDarkOverlay = false,
  });

  final IconData icon;
  final String label;
  final bool active;
  final bool compact;
  final bool onDarkOverlay;
  final VoidCallback onStart;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final size = compact ? 36.0 : 44.0;
    final bg = onDarkOverlay
        ? (active ? Colors.white : Colors.white.withValues(alpha: 0.2))
        : (active ? palette.colors.ink : palette.colors.subtle);
    final fg = onDarkOverlay
        ? (active ? Colors.black : Colors.white)
        : (active ? palette.colors.surface : palette.colors.ink);

    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => onStart(),
        onTapUp: (_) => onStop(),
        onTapCancel: onStop,
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
          child: Icon(icon, size: compact ? 20 : 22, color: fg),
        ),
      ),
    );
  }
}

/// Floating glass transport bar for recorded HLS playback (shared by portrait
/// detail and immersive fullscreen).
class CameraRecordedTransportBar extends StatelessWidget {
  const CameraRecordedTransportBar({
    super.key,
    required this.isPlaying,
    required this.onPrevious,
    required this.onBack10,
    required this.onTogglePlay,
    required this.onForward10,
    required this.onNext,
    this.onDarkOverlay = false,
  });

  final bool isPlaying;
  final VoidCallback onPrevious;
  final VoidCallback onBack10;
  final VoidCallback onTogglePlay;
  final VoidCallback onForward10;
  final VoidCallback onNext;
  final bool onDarkOverlay;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isLight = palette.brightness == Brightness.light;
    final bg = onDarkOverlay
        ? Colors.black.withValues(alpha: 0.68)
        : (isLight
              ? palette.colors.surface.withValues(alpha: 0.94)
              : palette.colors.raised.withValues(alpha: 0.94));
    final borderColor = onDarkOverlay ? Colors.white24 : palette.colors.line;
    final primaryBg = onDarkOverlay ? Colors.white : palette.colors.ink;
    final primaryFg = onDarkOverlay ? Colors.black : palette.colors.surface;

    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: borderColor, width: 0.75),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: <Widget>[
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_prev_block_button'),
                  icon: Icons.skip_previous_rounded,
                  tooltip: 'Previous recording',
                  onPressed: onPrevious,
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_back_10_button'),
                  icon: Icons.replay_10_rounded,
                  tooltip: 'Back 10 seconds',
                  onPressed: onBack10,
                ),
                Semantics(
                  button: true,
                  label: isPlaying ? 'Pause' : 'Play',
                  child: Material(
                    color: primaryBg,
                    shape: const StadiumBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>('camera_play_pause_button'),
                      onTap: onTogglePlay,
                      child: SizedBox(
                        width: 78,
                        height: 50,
                        child: Icon(
                          isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: primaryFg,
                          size: 28,
                        ),
                      ),
                    ),
                  ),
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_forward_10_button'),
                  icon: Icons.forward_10_rounded,
                  tooltip: 'Forward 10 seconds',
                  onPressed: onForward10,
                ),
                ShiftCircleButton(
                  key: const ValueKey<String>('camera_next_block_button'),
                  icon: Icons.skip_next_rounded,
                  tooltip: 'Next recording',
                  onPressed: onNext,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
