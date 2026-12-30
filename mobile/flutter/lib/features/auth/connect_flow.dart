part of 'connect_screen.dart';

abstract class _ConnectFlow extends ConsumerState<ConnectScreen> {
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

  Future<void> _scan() async {
    if (_busy || ref.read(appLockStateProvider).isLocked) return;
    FocusScope.of(context).unfocus();
    final result = await Navigator.of(context).push<ScanResult>(
      MaterialPageRoute(
        builder: (_) => const ScanCodeScreen(),
        fullscreenDialog: true,
      ),
    );
    if (!mounted || result == null || ref.read(appLockStateProvider).isLocked) {
      return;
    }
    setState(() {
      _errorCode = null;
      _notice = result.notice;
      if (result.address case final address?) {
        _addressController.text = address.toString();
        _addressController.selection = const TextSelection.collapsed(offset: 0);
        _userEditedAddress = true;
        _useDifferentAccount = false;
      }
    });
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
}
