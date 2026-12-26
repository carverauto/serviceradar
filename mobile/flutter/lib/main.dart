import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/features/auth/app_lock_screen.dart';
import 'package:serviceradar_mobile/features/cameras/camera_pip_controller.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

void main() {
  runApp(const ServiceRadarApp());
}

/// Root widget for ServiceRadar Mobile wrapping [ProviderScope], Shift theming,
/// [GoRouter], and [AppLockGate].
class ServiceRadarApp extends StatelessWidget {
  const ServiceRadarApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const ProviderScope(child: ServiceRadarRouterView());
  }
}

/// Router-backed application shell designed to mount directly inside a
/// [ProviderScope] (so tests can inject overrides cleanly).
class ServiceRadarRouterView extends ConsumerStatefulWidget {
  const ServiceRadarRouterView({super.key});

  @override
  ConsumerState<ServiceRadarRouterView> createState() =>
      _ServiceRadarRouterViewState();
}

class _ServiceRadarRouterViewState extends ConsumerState<ServiceRadarRouterView>
    with WidgetsBindingObserver {
  CameraPipController? _pipController;
  bool _isInBackground = false;
  bool _restoringFromPip = false;
  bool _wasPipActiveOrEntering = false;
  AppLifecycleState? _lastLifecycleState;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ref.read(appLockControllerProvider).beginHydration();
    unawaited(ref.read(appLockStateProvider.notifier).loadPersistedTimeout());
    final pip = ref.read(cameraPipControllerProvider);
    _pipController = pip;
    _wasPipActiveOrEntering = pip.isPipActiveOrEntering;
    pip
      ..addListener(_onPipChanged)
      ..addEventListener(_onPipEvent);
  }

  @override
  void dispose() {
    _pipController
      ?..removeListener(_onPipChanged)
      ..removeEventListener(_onPipEvent);
    _pipController = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onPipChanged() {
    final pip = _pipController;
    if (!mounted || pip == null) return;
    final activeOrEntering = pip.isPipActiveOrEntering;
    if (activeOrEntering == _wasPipActiveOrEntering) return;
    final previousPhase = _wasPipActiveOrEntering;
    _wasPipActiveOrEntering = activeOrEntering;

    final notifier = ref.read(appLockStateProvider.notifier);
    if (activeOrEntering) {
      _restoringFromPip = false;
      notifier.setPipActive(true);
    } else if (previousPhase &&
        pip.lastEvent?.type != CameraPipEventType.restored) {
      notifier.setPipActive(false, isAppInBackground: _isInBackground);
    }
  }

  void _onPipEvent(CameraPipEvent event) {
    if (!mounted) return;
    final notifier = ref.read(appLockStateProvider.notifier);
    switch (event.type) {
      case CameraPipEventType.active:
        _wasPipActiveOrEntering = true;
        _restoringFromPip = false;
        notifier.setPipActive(true);
      case CameraPipEventType.restored:
        _wasPipActiveOrEntering = false;
        _isInBackground = false;
        _restoringFromPip =
            _lastLifecycleState != null &&
            _lastLifecycleState != AppLifecycleState.resumed;
        notifier.setPipActive(false, isAppInBackground: false);
      case CameraPipEventType.stopped:
        _wasPipActiveOrEntering = false;
        _restoringFromPip = false;
        notifier.setPipActive(false, isAppInBackground: _isInBackground);
      case CameraPipEventType.progress:
      case CameraPipEventType.ended:
      case CameraPipEventType.failed:
        break;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previousState = _lastLifecycleState;
    _lastLifecycleState = state;
    final notifier = ref.read(appLockStateProvider.notifier);
    final pipActive =
        _pipController?.isPipActiveOrEntering ??
        ref.read(cameraPipControllerProvider).isPipActiveOrEntering;
    switch (state) {
      case AppLifecycleState.paused:
        _isInBackground = true;
        _restoringFromPip = false;
        if (!pipActive) {
          _wasPipActiveOrEntering = false;
          if (ref.read(appLockControllerProvider).isPipActive) {
            notifier.setPipActive(false, isAppInBackground: true);
          }
          notifier.onBackground();
        }
      case AppLifecycleState.hidden:
        // `paused -> hidden` is part of returning to foreground; only
        // `inactive -> hidden` (or initial hidden) is backgrounding.
        final isResumingFromPaused = previousState == AppLifecycleState.paused;
        if (!isResumingFromPaused && !_restoringFromPip) {
          _isInBackground = true;
          if (!pipActive) {
            _wasPipActiveOrEntering = false;
            if (ref.read(appLockControllerProvider).isPipActive) {
              notifier.setPipActive(false, isAppInBackground: true);
            }
            notifier.onBackground();
          }
        }
      case AppLifecycleState.resumed:
        _isInBackground = false;
        _restoringFromPip = false;
        notifier.onForeground();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(appRouterProvider);
    final platform = Theme.of(context).platform;

    return MaterialApp.router(
      title: 'ServiceRadar',
      debugShowCheckedModeBanner: false,
      theme: buildShiftTheme(Brightness.light, platform),
      darkTheme: buildShiftTheme(Brightness.dark, platform),
      themeMode: ThemeMode.system,
      routerConfig: router,
      builder: (context, child) =>
          AppLockGate(child: child ?? const SizedBox.shrink()),
    );
  }
}
