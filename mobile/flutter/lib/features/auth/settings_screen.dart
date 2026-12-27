import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';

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

/// Settings screen matching the approved borderless Shift layout: account
/// header, installations, security & app lock, FieldSurvey (iOS only),
/// about & privacy, and a crimson Sign out row with zero card boxes.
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
      backgroundColor: palette.colors.canvas,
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
            for (var i = 0; i < lockTimeoutOptions.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(),
              ShiftRow(
                title: lockTimeoutOptions[i].label,
                leading: Icon(
                  currentSeconds == lockTimeoutOptions[i].seconds
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  color: currentSeconds == lockTimeoutOptions[i].seconds
                      ? palette.colors.brand
                      : palette.colors.muted,
                ),
                onTap: () async {
                  await ref
                      .read(appLockStateProvider.notifier)
                      .setTimeoutSeconds(lockTimeoutOptions[i].seconds);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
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
    await openServiceRadarPrivacyPolicy(context);
  }

  Future<void> _showAttributions(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Licenses & Attributions'),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('• Phosphor Icons — MIT License'),
              SizedBox(height: 6),
              Text('• Roboto Typography — SIL Open Font License 1.1'),
              SizedBox(height: 6),
              Text('• Natural Earth 1:110m map outlines — Public Domain'),
              SizedBox(height: 6),
              Text('• ServiceRadar device glyphs — Carver Automation'),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              showLicensePage(
                context: context,
                applicationName: 'ServiceRadar',
              );
            },
            child: const Text('Package licenses'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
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
    if (confirmed != true || !context.mounted) return;

    if (active != null) {
      await ref.read(authTokenResolverProvider).signOut(active);
    }
    if (!context.mounted) return;
    onSignedOut?.call();
  }

  String _accountTitle(MobileUser? user, InstallationRecord? active) {
    final email = user?.email.trim() ?? '';
    if (email.isNotEmpty) return email;
    final displayName = user?.displayName.trim() ?? '';
    if (displayName.isNotEmpty) return displayName;
    final lastUserEmail = active?.lastUserEmail?.trim() ?? '';
    if (lastUserEmail.isNotEmpty) return lastUserEmail;
    final lastUserId = active?.lastUserId?.trim() ?? '';
    if (lastUserId.isNotEmpty) return lastUserId;
    return active?.displayName ?? 'ServiceRadar account';
  }

  String? _accountSubtitle(MobileUser? user, InstallationRecord? active) {
    final name = user?.displayName.trim() ?? '';
    final email = user?.email.trim() ?? '';
    final role = user?.role.trim() ?? '';
    final host = active?.displayName.trim() ?? '';

    final parts = <String>[
      if (name.isNotEmpty && email.isNotEmpty && name != email) name,
      if (role.isNotEmpty && host.isNotEmpty)
        '${_titleCase(role)} at $host'
      else if (role.isNotEmpty)
        _titleCase(role)
      else if (host.isNotEmpty)
        host,
    ];
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  static String _titleCase(String value) {
    if (value.isEmpty) return value;
    final lower = value.toLowerCase();
    return '${lower[0].toUpperCase()}${lower.substring(1)}';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ShiftPalette.of(context);
    final lockState = ref.watch(appLockStateProvider);
    final installationsState = ref.watch(installationsProvider).value;
    final active = installationsState?.active;
    final installations = installationsState?.installations ?? const [];
    final user = ref.watch(bootstrapProvider).value?.user;
    final isIos = Theme.of(context).platform == TargetPlatform.iOS;

    final accountTitle = _accountTitle(user, active);
    final accountSubtitle = _accountSubtitle(user, active);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Text(
                      'Settings',
                      style: ShiftTypography.narrow.pageTitle.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.xlarge),
              children: <Widget>[
                ShiftRow(
                  key: const ValueKey<String>('settings_account_row'),
                  title: accountTitle,
                  subtitle: accountSubtitle,
                  leading: Icon(
                    Icons.account_circle_outlined,
                    size: 26,
                    color: palette.colors.ink,
                  ),
                  trailing: onOpenInstallations != null
                      ? ShiftTrailing.chevron
                      : ShiftTrailing.none,
                  onTap: onOpenInstallations,
                ),
                const ShiftHairlineDivider(),
                ShiftSectionHeader(
                  title: 'Installations',
                  trailing: onOpenInstallations != null
                      ? TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: palette.colors.brand,
                            padding: const EdgeInsets.symmetric(
                              horizontal: ShiftSpacing.small,
                            ),
                            minimumSize: Size(0, palette.minTapTarget),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: onOpenInstallations,
                          child: const Text(
                            'Manage',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                        )
                      : null,
                ),
                if (installations.isEmpty)
                  ShiftRow(
                    key: const ValueKey<String>('settings_installations_row'),
                    title: active?.displayName ?? 'No active server',
                    subtitle: active?.serverAddress,
                    leading: const _InstallationBadge(),
                    trailing: ShiftTrailing.chevron,
                    onTap: onOpenInstallations,
                  )
                else
                  for (var i = 0; i < installations.length; i++) ...<Widget>[
                    if (i > 0) const ShiftHairlineDivider(indent: 68),
                    _InstallationRow(
                      key: installations[i].id == active?.id
                          ? const ValueKey<String>('settings_installations_row')
                          : null,
                      record: installations[i],
                      isActive: installations[i].id == active?.id,
                      onTap: onOpenInstallations,
                    ),
                  ],
                const ShiftHairlineDivider(),
                const ShiftSectionHeader(title: 'Security & App Lock'),
                ShiftRow(
                  key: const ValueKey<String>('settings_lock_timeout_row'),
                  title: 'App lock',
                  subtitle: 'Require biometric or device passcode',
                  value: lockTimeoutLabel(lockState.timeoutSeconds),
                  leading: Icon(
                    Icons.fingerprint_rounded,
                    size: 24,
                    color: palette.colors.ink,
                  ),
                  trailing: ShiftTrailing.chevron,
                  onTap: () =>
                      _pickLockTimeout(context, ref, lockState.timeoutSeconds),
                ),
                if (isIos) ...<Widget>[
                  const ShiftHairlineDivider(),
                  const ShiftSectionHeader(title: 'Tools'),
                  ShiftRow(
                    key: const ValueKey<String>('settings_fieldsurvey_row'),
                    title: 'FieldSurvey',
                    subtitle: 'Survey local wireless coverage',
                    leading: Icon(
                      Icons.wifi_tethering_rounded,
                      size: 24,
                      color: palette.colors.ink,
                    ),
                    trailing: ShiftTrailing.chevron,
                    onTap: onOpenFieldSurvey,
                  ),
                ],
                const ShiftHairlineDivider(),
                const ShiftSectionHeader(title: 'About & Privacy'),
                ShiftRow(
                  key: const ValueKey<String>('settings_privacy_row'),
                  title: 'Privacy policy',
                  subtitle: serviceRadarPrivacyPolicyUrl,
                  leading: Icon(
                    Icons.info_outline_rounded,
                    size: 24,
                    color: palette.colors.ink,
                  ),
                  trailing: ShiftTrailing.chevron,
                  onTap: () => unawaited(_showPrivacySheet(context)),
                ),
                const ShiftHairlineDivider(indent: 56),
                ShiftRow(
                  key: const ValueKey<String>('settings_licenses_row'),
                  title: 'Licenses & attributions',
                  subtitle: 'Phosphor, Roboto, Natural Earth, and packages',
                  leading: Icon(
                    Icons.description_outlined,
                    size: 24,
                    color: palette.colors.ink,
                  ),
                  trailing: ShiftTrailing.chevron,
                  onTap: () => unawaited(_showAttributions(context)),
                ),
                const ShiftHairlineDivider(),
                const SizedBox(height: ShiftSpacing.small),
                Semantics(
                  button: true,
                  label: 'Sign out',
                  child: InkWell(
                    key: const ValueKey<String>('settings_sign_out_button'),
                    onTap: () => _confirmSignOut(context, ref),
                    splashColor: palette.status.critical.background,
                    highlightColor: palette.status.critical.background,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight: math.max(56.0, palette.minTapTarget),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: ShiftSpacing.side,
                          vertical: 14,
                        ),
                        child: Row(
                          children: <Widget>[
                            Icon(
                              Icons.logout_rounded,
                              size: 22,
                              color: palette.status.critical.foreground,
                            ),
                            const SizedBox(width: ShiftSpacing.medium),
                            Text(
                              'Sign out',
                              style: ShiftTypography.body
                                  .toTextStyle(
                                    color: palette.status.critical.foreground,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _InstallationRow extends StatelessWidget {
  const _InstallationRow({
    super.key,
    required this.record,
    required this.isActive,
    this.onTap,
  });

  final InstallationRecord record;
  final bool isActive;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final hostSubtitle =
        record.serverAddress.trim().isNotEmpty &&
            record.serverAddress.trim() != record.displayName.trim()
        ? record.serverAddress.trim()
        : (isActive ? 'Connected server' : 'Saved server');

    return InkWell(
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 68),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.side,
            vertical: 12,
          ),
          child: Row(
            children: <Widget>[
              const _InstallationBadge(),
              const SizedBox(width: ShiftSpacing.medium),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      record.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.body
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      hostSubtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
              if (isActive) ...<Widget>[
                const SizedBox(width: ShiftSpacing.small),
                Icon(
                  Icons.check_rounded,
                  size: 18,
                  color: palette.colors.brand,
                ),
                const SizedBox(width: 4),
                Text(
                  'Open now',
                  style: ShiftTypography.detail
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w500),
                ),
              ] else ...<Widget>[
                const SizedBox(width: ShiftSpacing.xsmall),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: palette.colors.muted,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _InstallationBadge extends StatelessWidget {
  const _InstallationBadge();

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: palette.colors.brandFill,
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(painter: _RadarBadgePainter()),
    );
  }
}

class _RadarBadgePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width * 0.42;

    final ringPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.24)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    canvas.drawCircle(center, radius * 0.92, ringPaint);
    canvas.drawCircle(center, radius * 0.56, ringPaint);

    final sweepPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius * 0.95),
      -math.pi * 0.42,
      math.pi * 0.34,
      true,
      sweepPaint,
    );

    canvas.drawCircle(center, radius * 0.16, sweepPaint);
  }

  @override
  bool shouldRepaint(covariant _RadarBadgePainter oldDelegate) => false;
}
