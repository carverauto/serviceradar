import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

/// Maps discovery and network failure codes to plain-language operator copy.
String plainLanguageConnectionError(String? code) {
  return switch (code) {
    'untrusted_certificate' => 'This server certificate is not trusted by your device. Check that the certificate is valid or ask your administrator.',
    'not_serviceradar' => 'That address did not respond like a ServiceRadar server. Check the host name and try again.',
    'app_too_old' => 'This version of the app is too old for that server. Update ServiceRadar Mobile to sign in.',
    'offline' => 'No connection. Check your network connection and try again.',
    'timeout' => 'The server took too long to respond. Try again in a moment.',
    'invalid_address' => 'Enter a valid server address, such as radar.example.',
    'sign_in_unavailable' => 'Mobile sign-in is turned off on this server. Ask an administrator to enable it.',
    _ => 'Could not connect to that server right now. Try again in a moment.',
  };
}

/// Formats a stored installation address cleanly for the connect input while
/// preserving any non-default scheme, port, or path.
String formatDisplayServerAddress(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return trimmed;
  final isStandardHttps =
      uri.scheme == 'https' &&
      !uri.hasPort &&
      (uri.path.isEmpty || uri.path == '/') &&
      !uri.hasQuery &&
      !uri.hasFragment;
  return isStandardHttps ? uri.host : trimmed;
}

/// Shift emerald-hero sign-in and server discovery screen:
/// full-bleed emerald brand hero extending behind the status bar, followed by
/// the installation address input and pill `Connect` / `Sign in` action.
class ConnectScreen extends ConsumerStatefulWidget {
  const ConnectScreen({
    super.key,
    this.initialAddress,
    this.initialNotice,
    this.isAddingServer = false,
    this.onSignedIn,
    this.onManageInstallations,
  });

  final String? initialAddress;
  final String? initialNotice;
  final bool isAddingServer;
  final VoidCallback? onSignedIn;
  final VoidCallback? onManageInstallations;

  @override
  ConsumerState<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends ConsumerState<ConnectScreen> {
  late final TextEditingController _addressController;
  bool _busy = false;
  bool _userEditedAddress = false;
  bool _useDifferentAccount = false;
  String? _errorCode;
  String? _notice;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialAddress?.trim();
    final initialText = (initial != null && initial.isNotEmpty)
        ? formatDisplayServerAddress(initial)
        : _rememberedAddressFromState(ref.read(installationsProvider).value);
    _addressController = TextEditingController(text: initialText);
    _notice = widget.initialNotice == 'session_ended' ? 'session_ended' : null;
  }

  String _rememberedAddressFromState(InstallationsState? state) {
    if (widget.isAddingServer || state == null) return '';
    final preferred =
        state.active ??
        (state.installations.isNotEmpty ? state.installations.first : null);
    if (preferred == null) return '';
    return formatDisplayServerAddress(preferred.serverAddress);
  }

  InstallationRecord? _matchingSavedInstallation(
    InstallationsState? state,
    String rawAddress,
  ) {
    if (state == null || state.installations.isEmpty) return null;
    final normalized = ServiceRadarApi.normalizeServerAddress(
      rawAddress.trim(),
    );
    if (normalized == null) return null;
    final target = normalized.toString();
    for (final rec in state.installations) {
      if (rec.serverAddress == target) return rec;
    }
    return null;
  }

  void _selectSavedInstallation(InstallationRecord record) {
    if (_busy) return;
    final formatted = formatDisplayServerAddress(record.serverAddress);
    setState(() {
      _addressController.text = formatted;
      _addressController.selection = TextSelection.collapsed(
        offset: formatted.length,
      );
      _userEditedAddress = true;
      _useDifferentAccount = false;
      _errorCode = null;
    });
  }

  @override
  void didUpdateWidget(covariant ConnectScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isAddingServer != oldWidget.isAddingServer) {
      _userEditedAddress = false;
      _useDifferentAccount = false;
      _errorCode = null;
      final nextText = widget.isAddingServer
          ? ''
          : _rememberedAddressFromState(ref.read(installationsProvider).value);
      _addressController.text = nextText;
      _addressController.selection = TextSelection.collapsed(
        offset: nextText.length,
      );
    }
  }

  @override
  void dispose() {
    _addressController.dispose();
    super.dispose();
  }

  Future<void> _connectAndSignIn() async {
    if (_busy) return;
    if (ref.read(appLockStateProvider).isLocked) return;

    final raw = _addressController.text.trim();
    final baseUri = ServiceRadarApi.normalizeServerAddress(raw);
    if (baseUri == null) {
      setState(() => _errorCode = ConnectionProblem.invalidAddress.wireName);
      return;
    }

    setState(() {
      _busy = true;
      _errorCode = null;
      _notice = null;
    });

    final api = ref.read(serviceRadarApiProvider);
    final browser = ref.read(oauthBrowserLauncherProvider);
    final auth = ref.read(oauthSessionManagerProvider);
    final installations = ref.read(installationsProvider.notifier);
    final serverAddress = baseUri.toString();

    try {
      final result = await api.discover(baseUri);
      if (!mounted) return;
      switch (result) {
        case DiscoveryParseFailure(:final problem):
          if (!mounted) return;
          setState(() {
            _busy = false;
            _errorCode = problem.wireName;
          });
          return;
        case DiscoveryParseSuccess(:final info):
          if (!info.signIn.available) {
            if (!mounted) return;
            setState(() {
              _busy = false;
              _errorCode = ConnectionProblem.signInUnavailable.wireName;
            });
            return;
          }

          final saved = await ref
              .read(installationStoreProvider)
              .loadInstallations();
          if (!mounted) return;
          InstallationRecord? existing;
          for (final rec in saved) {
            if (rec.serverAddress == serverAddress) existing = rec;
          }
          final installation =
              existing ??
              InstallationRecord(
                id: generateUuidV4(),
                serverAddress: serverAddress,
                displayName: baseUri.host,
              );

          final pkce = PkceChallenge.generate();
          final stateToken = auth.generateState();
          final loginHint = _useDifferentAccount
              ? null
              : existing?.lastUserEmail;
          final authUri = auth.buildAuthorizationUri(
            baseUri: baseUri,
            endpoints: info.oauth,
            pkce: pkce,
            state: stateToken,
            installationId: installation.id,
            loginHint: loginHint,
          );

          final browserResult = await browser.authorize(authUri);
          switch (browserResult) {
            case BrowserAuthClosed():
            case BrowserAuthRefused():
              if (!mounted) return;
              setState(() {
                _busy = false;
                _notice = 'Sign-in was cancelled.';
              });
              return;
            case BrowserAuthApproved(:final code, :final state):
              if (state != stateToken) {
                if (!mounted) return;
                setState(() {
                  _busy = false;
                  _errorCode = 'server_error';
                });
                return;
              }
              await auth.completeSignIn(
                installation: installation,
                baseUri: baseUri,
                endpoints: info.oauth,
                code: code,
                pkce: pkce,
              );
              await installations.upsert(
                serverAddress: serverAddress,
                displayName: installation.displayName,
                id: installation.id,
              );
              if (!mounted) return;
              TextInput.finishAutofillContext();
              ref.invalidate(bootstrapProvider);
              setState(() => _busy = false);
              widget.onSignedIn?.call();
          }
      }
    } on MobileHttpException catch (err) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorCode = err.kind.wireName;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _errorCode = 'server_error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<InstallationsState>>(installationsProvider, (
      _,
      next,
    ) {
      if (_userEditedAddress || _addressController.text.trim().isNotEmpty) {
        return;
      }
      final remembered = _rememberedAddressFromState(next.value);
      if (remembered.isNotEmpty) {
        setState(() {
          _addressController.text = remembered;
          _addressController.selection = TextSelection.collapsed(
            offset: remembered.length,
          );
        });
      }
    });

    final palette = ShiftPalette.of(context);
    final installationsState = ref.watch(installationsProvider).value;
    final savedInstallations =
        installationsState?.installations ?? const <InstallationRecord>[];
    final savedCount = savedInstallations.length;
    final matchedInstallation = _matchingSavedInstallation(
      installationsState,
      _addressController.text,
    );
    final rememberedEmail =
        (!_useDifferentAccount &&
            matchedInstallation != null &&
            (matchedInstallation.lastUserEmail?.trim().isNotEmpty ?? false))
        ? matchedInstallation.lastUserEmail!.trim()
        : null;
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final screenHeight = MediaQuery.sizeOf(context).height;
    final heroHeight = (screenHeight * 0.44).clamp(260.0, 420.0);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: palette.colors.canvas,
        body: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            physics: const ClampingScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Container(
                    height: heroHeight + topPad * 0.3,
                    decoration: BoxDecoration(color: palette.field.calm),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        // Concentric radar wedge mark filling the hero cleanly above the title.
                        Positioned(
                          left: 0,
                          right: 0,
                          top: topPad - 12,
                          bottom: 108,
                          child: Center(
                            child: AspectRatio(
                              aspectRatio: 1,
                              child: ClipOval(
                                child: Transform.scale(
                                  scale: 1.22,
                                  child: SvgPicture.asset(
                                    palette.brightness == Brightness.dark
                                        ? 'assets/brand/choice-b-dark.svg'
                                        : 'assets/brand/choice-b-light.svg',
                                    fit: BoxFit.cover,
                                    excludeFromSemantics: true,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          left: ShiftSpacing.side,
                          right: ShiftSpacing.side,
                          bottom: ShiftSpacing.large,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                'ServiceRadar',
                                style: ShiftTypography.narrow.verdict
                                    .toTextStyle(
                                      color: palette.field.ink,
                                      platform: palette.platform,
                                    ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Know what broke, and what broke first.',
                                style: ShiftTypography.body.toTextStyle(
                                  color: palette.field.muted,
                                  platform: palette.platform,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          ShiftSpacing.side,
                          ShiftSpacing.large,
                          ShiftSpacing.side,
                          ShiftSpacing.large + bottomPad,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            if (_notice != null) ...<Widget>[
                              Container(
                                padding: const EdgeInsets.all(
                                  ShiftSpacing.medium,
                                ),
                                decoration: BoxDecoration(
                                  color: palette.colors.subtle,
                                  borderRadius: BorderRadius.circular(
                                    ShiftRadii.control,
                                  ),
                                ),
                                child: Text(
                                  _notice == 'session_ended'
                                      ? 'Your session ended. Sign in again to continue.'
                                      : _notice!,
                                  style: ShiftTypography.detail.toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  ),
                                ),
                              ),
                              const SizedBox(height: ShiftSpacing.medium),
                            ],
                            Text(
                              'Address of your installation',
                              style: ShiftTypography.label.toTextStyle(
                                color: palette.colors.ink,
                                platform: palette.platform,
                                weightOverride: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: ShiftSpacing.small),
                            AutofillGroup(
                              key: const ValueKey<String>(
                                'connect_autofill_group',
                              ),
                              onDisposeAction: AutofillContextAction.cancel,
                              child: TextField(
                                key: const ValueKey<String>(
                                  'connect_server_field',
                                ),
                                controller: _addressController,
                                enabled: !_busy,
                                keyboardType: TextInputType.url,
                                autocorrect: false,
                                autofillHints: const <String>[
                                  AutofillHints.url,
                                ],
                                textInputAction: TextInputAction.go,
                                onChanged: (_) => setState(() {
                                  _userEditedAddress = true;
                                  _useDifferentAccount = false;
                                }),
                                onSubmitted: (_) => _connectAndSignIn(),
                                style: ShiftTypography.body.toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                ),
                                decoration: InputDecoration(
                                  hintText: 'radar.example',
                                  hintStyle: ShiftTypography.body.toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  ),
                                  filled: true,
                                  fillColor: palette.colors.surface,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: ShiftSpacing.medium,
                                    vertical: 14,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                      ShiftRadii.control,
                                    ),
                                    borderSide: BorderSide(
                                      color: palette.colors.outline,
                                    ),
                                  ),
                                  enabledBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                      ShiftRadii.control,
                                    ),
                                    borderSide: BorderSide(
                                      color: palette.colors.outline,
                                    ),
                                  ),
                                  focusedBorder: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(
                                      ShiftRadii.control,
                                    ),
                                    borderSide: BorderSide(
                                      color: palette.colors.brand,
                                      width: 1.5,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (rememberedEmail != null) ...<Widget>[
                              const SizedBox(height: ShiftSpacing.small),
                              Container(
                                key: const ValueKey<String>(
                                  'connect_remembered_account',
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: ShiftSpacing.medium,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: palette.colors.subtle,
                                  borderRadius: BorderRadius.circular(
                                    ShiftRadii.control,
                                  ),
                                ),
                                child: Row(
                                  children: <Widget>[
                                    Icon(
                                      Icons.person_outline_rounded,
                                      size: 18,
                                      color: palette.colors.muted,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        rememberedEmail,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: ShiftTypography.detail
                                            .toTextStyle(
                                              color: palette.colors.ink,
                                              platform: palette.platform,
                                            ),
                                      ),
                                    ),
                                    TextButton(
                                      key: const ValueKey<String>(
                                        'connect_switch_account_button',
                                      ),
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                        ),
                                        minimumSize: const Size(0, 32),
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      onPressed: _busy
                                          ? null
                                          : () => setState(
                                              () => _useDifferentAccount = true,
                                            ),
                                      child: const Text('Switch account'),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (!widget.isAddingServer &&
                                savedInstallations.length > 1) ...<Widget>[
                              const SizedBox(height: ShiftSpacing.small),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: <Widget>[
                                  for (final rec in savedInstallations)
                                    ChoiceChip(
                                      label: Text(
                                        formatDisplayServerAddress(
                                          rec.serverAddress,
                                        ),
                                      ),
                                      selected:
                                          matchedInstallation?.id == rec.id,
                                      onSelected: _busy
                                          ? null
                                          : (_) =>
                                                _selectSavedInstallation(rec),
                                    ),
                                ],
                              ),
                            ],
                            if (_errorCode != null) ...<Widget>[
                              const SizedBox(height: ShiftSpacing.small),
                              Container(
                                key: const ValueKey<String>(
                                  'connect_error_banner',
                                ),
                                padding: const EdgeInsets.all(
                                  ShiftSpacing.medium,
                                ),
                                decoration: BoxDecoration(
                                  color: palette.redWash,
                                  borderRadius: BorderRadius.circular(
                                    ShiftRadii.control,
                                  ),
                                  border: Border.all(
                                    color: palette.status.critical.fill
                                        .withValues(alpha: 0.4),
                                  ),
                                ),
                                child: Text(
                                  plainLanguageConnectionError(_errorCode),
                                  style: ShiftTypography.detail.toTextStyle(
                                    color: palette.status.critical.foreground,
                                    platform: palette.platform,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: ShiftSpacing.medium),
                            SizedBox(
                              height: 50,
                              child: FilledButton(
                                key: const ValueKey<String>(
                                  'connect_submit_button',
                                ),
                                style: FilledButton.styleFrom(
                                  backgroundColor: palette.colors.brandFill,
                                  foregroundColor: palette.colors.onBrand,
                                  shape: const StadiumBorder(),
                                  elevation: 0,
                                ),
                                onPressed: _busy ? null : _connectAndSignIn,
                                child: _busy
                                    ? SizedBox(
                                        height: 20,
                                        width: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: palette.colors.onBrand,
                                        ),
                                      )
                                    : Text(
                                        matchedInstallation != null
                                            ? 'Sign in'
                                            : 'Connect',
                                      ),
                              ),
                            ),
                            if (savedCount > 0 &&
                                widget.onManageInstallations !=
                                    null) ...<Widget>[
                              const SizedBox(height: ShiftSpacing.small),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton(
                                  onPressed: _busy
                                      ? null
                                      : widget.onManageInstallations,
                                  child: Text(
                                    savedCount > 1
                                        ? 'Manage installations ($savedCount)'
                                        : 'Manage installations',
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: ShiftSpacing.small),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton(
                                key: const ValueKey<String>(
                                  'connect_privacy_button',
                                ),
                                onPressed: _busy
                                    ? null
                                    : () => unawaited(
                                        openServiceRadarPrivacyPolicy(context),
                                      ),
                                child: const Text('Privacy policy'),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
