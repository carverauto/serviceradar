import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/features/auth/app_lock_screen.dart';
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
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ref.read(appLockControllerProvider).beginHydration();
    unawaited(ref.read(appLockStateProvider.notifier).loadPersistedTimeout());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final notifier = ref.read(appLockStateProvider.notifier);
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        notifier.onBackground();
      case AppLifecycleState.resumed:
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
