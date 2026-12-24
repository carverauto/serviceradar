import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

/// Biometric / device passcode unlock screen blocking all application UI.
///
/// Guarantees zero network activity while locked: it never watches network
/// providers, and all [ServiceRadarApi] requests wait in
/// [AppLockController.runWhenUnlocked].
class AppLockScreen extends ConsumerStatefulWidget {
  const AppLockScreen({super.key, this.onUnlocked});

  final VoidCallback? onUnlocked;

  @override
  ConsumerState<AppLockScreen> createState() => _AppLockScreenState();
}

class _AppLockScreenState extends ConsumerState<AppLockScreen> {
  bool _attempting = false;
  bool _failed = false;

  Future<void> _unlock() async {
    if (_attempting) return;
    setState(() {
      _attempting = true;
      _failed = false;
    });
    final ok = await ref.read(appLockStateProvider.notifier).unlock();
    if (!mounted) return;
    setState(() {
      _attempting = false;
      _failed = !ok;
    });
    if (ok) {
      widget.onUnlocked?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      key: const ValueKey<String>('app_lock_screen'),
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(ShiftSpacing.large),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: palette.colors.subtle,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.lock_outline_rounded,
                    size: 32,
                    color: palette.colors.ink,
                  ),
                ),
                const SizedBox(height: ShiftSpacing.large),
                Text(
                  'ServiceRadar is locked',
                  textAlign: TextAlign.center,
                  style: ShiftTypography.narrow.pageTitle.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
                const SizedBox(height: ShiftSpacing.small),
                Text(
                  'Unlock with Face ID, fingerprint, or your device passcode to continue.',
                  textAlign: TextAlign.center,
                  style: ShiftTypography.detail.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
                if (_failed) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.medium),
                  Text(
                    'Unlock was not completed. Try again.',
                    style: ShiftTypography.label.toTextStyle(
                      color: palette.status.critical.foreground,
                      platform: palette.platform,
                    ),
                  ),
                ],
                const SizedBox(height: ShiftSpacing.large),
                FilledButton.icon(
                  key: const ValueKey<String>('app_lock_unlock_button'),
                  onPressed: _attempting ? null : _unlock,
                  icon: const Icon(Icons.fingerprint_rounded),
                  label: Text(_attempting ? 'Unlocking…' : 'Unlock'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Replaces [child] completely with [AppLockScreen] while the app is locked so
/// no cached screens, alerts, or server names remain visible or interactive.
class AppLockGate extends ConsumerWidget {
  const AppLockGate({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lockState = ref.watch(appLockStateProvider);
    if (lockState.isLocked) {
      return const AppLockScreen();
    }
    return child;
  }
}
