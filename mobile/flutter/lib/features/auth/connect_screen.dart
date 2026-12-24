import 'package:flutter_riverpod/flutter_riverpod.dart';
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

/// Sign-in and server discovery screen:
/// server address -> discovery -> OAuth PKCE in system browser.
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
    _notice = widget.initialNotice;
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

    try {
      final result = await api.discover(baseUri);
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

          final installation = await ref
              .read(installationsProvider.notifier)
              .upsert(
                serverAddress: baseUri.toString(),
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
              ref.invalidate(bootstrapProvider);
              if (!mounted) return;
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

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(ShiftSpacing.large),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Icon(
                    Icons.radar_rounded,
                    size: 48,
                    color: palette.colors.brand,
                  ),
                  const SizedBox(height: ShiftSpacing.medium),
                  Text(
                    'Connect to ServiceRadar',
                    textAlign: TextAlign.center,
                    style: ShiftTypography.narrow.pageTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: ShiftSpacing.small),
                  Text(
                    'Enter your server address to sign in using your browser.',
                    textAlign: TextAlign.center,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: ShiftSpacing.large),
                  if (_notice != null) ...<Widget>[
                    Container(
                      padding: const EdgeInsets.all(ShiftSpacing.medium),
                      decoration: BoxDecoration(
                        color: palette.colors.subtle,
                        borderRadius: BorderRadius.circular(ShiftRadii.control),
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
                  TextField(
                    key: const ValueKey<String>('connect_server_field'),
                    controller: _addressController,
                    enabled: !_busy,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (_) => _connectAndSignIn(),
                    decoration: InputDecoration(
                      labelText: 'Server address',
                      hintText: 'radar.example',
                      filled: true,
                      fillColor: palette.colors.surface,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(ShiftRadii.control),
                        borderSide: BorderSide(color: palette.colors.line),
                      ),
                    ),
                  ),
                  if (_errorCode != null) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.small),
                    Container(
                      key: const ValueKey<String>('connect_error_banner'),
                      padding: const EdgeInsets.all(ShiftSpacing.medium),
                      decoration: BoxDecoration(
                        color: palette.redWash,
                        borderRadius: BorderRadius.circular(ShiftRadii.control),
                        border: Border.all(
                          color: palette.status.critical.fill.withValues(
                            alpha: 0.4,
                          ),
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
                  const SizedBox(height: ShiftSpacing.large),
                  FilledButton(
                    key: const ValueKey<String>('connect_submit_button'),
                    onPressed: _busy ? null : _connectAndSignIn,
                    child: _busy
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Continue'),
                  ),
                  if (savedCount > 0 &&
                      widget.onManageInstallations != null) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    TextButton(
                      onPressed: _busy ? null : widget.onManageInstallations,
                      child: Text('Saved servers ($savedCount)'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
