import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';

/// Privacy policy URL required by App Store / Play Store disclosures.
const String serviceRadarPrivacyPolicyUrl =
    'https://serviceradar.cloud/privacy';

/// Supported app-lock timeout options.
class LockTimeoutOption {
  const LockTimeoutOption({required this.label, required this.seconds});

  final String label;
  final int? seconds;
}

const List<LockTimeoutOption> lockTimeoutOptions = <LockTimeoutOption>[
  LockTimeoutOption(label: 'Off', seconds: null),
  LockTimeoutOption(label: 'Immediately', seconds: 0),
  LockTimeoutOption(label: '1 min', seconds: 60),
  LockTimeoutOption(label: '5 min', seconds: 300),
  LockTimeoutOption(label: '15 min', seconds: 900),
];

String lockTimeoutLabel(int? seconds) {
  for (final option in lockTimeoutOptions) {
    if (option.seconds == seconds) return option.label;
  }
  return 'Off';
}

/// Settings screen: app lock timeout picker, installations manager, privacy
/// policy link, FieldSurvey entry (iOS only), and Sign Out.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({
    super.key,
    this.onOpenInstallations,
    this.onOpenFieldSurvey,
    this.onOpenPrivacyPolicy,
    this.onSignedOut,
  });

  final VoidCallback? onOpenInstallations;
  final VoidCallback? onOpenFieldSurvey;
  final VoidCallback? onOpenPrivacyPolicy;
  final VoidCallback? onSignedOut;

  Future<void> _pickLockTimeout(
    BuildContext context,
    WidgetRef ref,
    int? currentSeconds,
  ) async {
    final palette = ShiftPalette.of(context);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.medium,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'Lock app',
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            for (final option in lockTimeoutOptions) ...<Widget>[
              ShiftRow(
                title: option.label,
                leading: Icon(
                  currentSeconds == option.seconds
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: currentSeconds == option.seconds
                      ? palette.colors.brand
                      : palette.colors.muted,
                ),
                onTap: () async {
                  await ref
                      .read(appLockStateProvider.notifier)
                      .setTimeoutSeconds(option.seconds);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
              const ShiftHairlineDivider(),
            ],
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
  }

  Future<void> _showPrivacySheet(BuildContext context) async {
    if (onOpenPrivacyPolicy != null) {
      onOpenPrivacyPolicy!();
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Privacy Policy'),
        content: const SelectableText(serviceRadarPrivacyPolicyUrl),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmSignOut(BuildContext context, WidgetRef ref) async {
    final active = ref.read(activeInstallationProvider);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Sign out?'),
        content: const Text(
          'Your saved tokens, cached data, and saved queries for this server will be removed from this device.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    if (active != null) {
      final baseUri = ServiceRadarApi.normalizeServerAddress(
        active.serverAddress,
      );
      await ref
          .read(oauthSessionManagerProvider)
          .signOut(installation: active, baseUri: baseUri);
    }
    ref.invalidate(bootstrapProvider);
    onSignedOut?.call();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ShiftPalette.of(context);
    final lockState = ref.watch(appLockStateProvider);
    final active = ref.watch(activeInstallationProvider);
    final isIos = Theme.of(context).platform == TargetPlatform.iOS;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: <Widget>[
          const ShiftSectionHeader(title: 'Security'),
          ShiftRow(
            key: const ValueKey<String>('settings_lock_timeout_row'),
            title: 'App lock',
            subtitle: 'Require biometric or device passcode',
            value: lockTimeoutLabel(lockState.timeoutSeconds),
            leading: const Icon(Icons.lock_outline_rounded),
            trailing: ShiftTrailing.chevron,
            onTap: () =>
                _pickLockTimeout(context, ref, lockState.timeoutSeconds),
          ),
          const ShiftHairlineDivider(),
          const ShiftSectionHeader(title: 'Servers'),
          ShiftRow(
            key: const ValueKey<String>('settings_installations_row'),
            title: 'Installations',
            subtitle: active?.displayName ?? 'No active server',
            leading: const Icon(Icons.dns_outlined),
            trailing: ShiftTrailing.chevron,
            onTap: onOpenInstallations,
          ),
          const ShiftHairlineDivider(),
          if (isIos) ...<Widget>[
            const ShiftSectionHeader(title: 'Tools'),
            ShiftRow(
              key: const ValueKey<String>('settings_fieldsurvey_row'),
              title: 'FieldSurvey',
              subtitle: 'Survey local wireless coverage',
              leading: const Icon(Icons.wifi_tethering_rounded),
              trailing: ShiftTrailing.chevron,
              onTap: onOpenFieldSurvey,
            ),
            const ShiftHairlineDivider(),
          ],
          const ShiftSectionHeader(title: 'Legal'),
          ShiftRow(
            key: const ValueKey<String>('settings_privacy_row'),
            title: 'Privacy policy',
            subtitle: serviceRadarPrivacyPolicyUrl,
            leading: const Icon(Icons.privacy_tip_outlined),
            trailing: ShiftTrailing.chevron,
            onTap: () => _showPrivacySheet(context),
          ),
          const ShiftHairlineDivider(),
          Padding(
            padding: const EdgeInsets.all(ShiftSpacing.side),
            child: OutlinedButton(
              key: const ValueKey<String>('settings_sign_out_button'),
              onPressed: () => _confirmSignOut(context, ref),
              child: const Text('Sign out'),
            ),
          ),
        ],
      ),
    );
  }
}
