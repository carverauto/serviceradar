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

/// Shift emerald-hero sign-in and server discovery screen:
/// full-bleed emerald brand hero extending behind the status bar, followed by
/// the installation address input and pill `Connect` action.
class ConnectScreen extends ConsumerStatefulWidget {
  const ConnectScreen({
    super.key,
    this.initialAddress,
    this.initialNotice,
    this.onSignedIn,
    this.onManageInstallations,
  });

  final String? initialAddress;
  final String? initialNotice;
  final VoidCallback? onSignedIn;
  final VoidCallback? onManageInstallations;

  @override
  ConsumerState<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends ConsumerState<ConnectScreen> {
  late final TextEditingController _addressController;
  bool _busy = false;
  String? _errorCode;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _addressController = TextEditingController(
      text: widget.initialAddress ?? '',
    );
    _notice = widget.initialNotice == 'session_ended' ? 'session_ended' : null;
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
          final authUri = auth.buildAuthorizationUri(
            baseUri: baseUri,
            endpoints: info.oauth,
            pkce: pkce,
            state: stateToken,
            installationId: installation.id,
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
    final palette = ShiftPalette.of(context);
    final savedCount =
        ref.watch(installationsProvider).value?.installations.length ?? 0;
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
                            TextField(
                              key: const ValueKey<String>(
                                'connect_server_field',
                              ),
                              controller: _addressController,
                              enabled: !_busy,
                              keyboardType: TextInputType.url,
                              autocorrect: false,
                              textInputAction: TextInputAction.go,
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
                                    : const Text('Connect'),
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
