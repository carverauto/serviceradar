import 'json_helpers.dart';

/// The highest mobile API level spoken by this client.
const int supportedMobileApiLevel = 1;

/// The RFC 8252 private-use redirect URI registered for this app.
const String mobileOAuthRedirectUri = 'com.serviceradar.mobile:/oauth/callback';

/// Failure classifications produced during server discovery or connection.
enum ConnectionProblem {
  offline('offline'),
  timeout('timeout'),
  untrustedCertificate('untrusted_certificate'),
  notServiceRadar('not_serviceradar'),
  appTooOld('app_too_old'),
  signInUnavailable('sign_in_unavailable'),
  invalidAddress('invalid_address'),
  serverError('server_error');

  const ConnectionProblem(this.wireName);
  final String wireName;
}

class OAuthEndpoints {
  const OAuthEndpoints({
    required this.authorizationPath,
    required this.tokenPath,
    required this.revocationPath,
    required this.clientId,
    required this.redirectUri,
    required this.scope,
  });

  final String authorizationPath;
  final String tokenPath;
  final String revocationPath;
  final String clientId;
  final String redirectUri;
  final String scope;

  static OAuthEndpoints? fromJson(Map<String, Object?>? json) {
    if (json == null) return null;
    final authPath = asString(json['authorization_path']);
    final tokenPath = asString(json['token_path']);
    final revocationPath = asString(json['revocation_path']);
    final clientId = asString(json['client_id']);
    final redirectUri = asString(json['redirect_uri']);
    final scope = asString(json['scope']);
    if (authPath == null ||
        tokenPath == null ||
        revocationPath == null ||
        clientId == null ||
        redirectUri == null ||
        scope == null) {
      return null;
    }
    if (!_isServerPath(authPath) ||
        !_isServerPath(tokenPath) ||
        !_isServerPath(revocationPath)) {
      return null;
    }
    if (redirectUri != mobileOAuthRedirectUri) return null;
    return OAuthEndpoints(
      authorizationPath: authPath,
      tokenPath: tokenPath,
      revocationPath: revocationPath,
      clientId: clientId,
      redirectUri: redirectUri,
      scope: scope,
    );
  }
}

bool _isServerPath(String path) {
  if (!path.startsWith('/') || path.startsWith('//')) return false;
  if (path.split('/').any((segment) => segment == '.' || segment == '..')) {
    return false;
  }
  final parsed = Uri.tryParse(path);
  return parsed != null &&
      !parsed.hasScheme &&
      !parsed.hasAuthority &&
      !parsed.hasQuery &&
      !parsed.hasFragment;
}

class SignInAvailability {
  const SignInAvailability({required this.available, this.reason});

  final bool available;
  final String? reason;

  factory SignInAvailability.fromJson(Map<String, Object?>? json) {
    if (json == null) return const SignInAvailability(available: false);
    return SignInAvailability(
      available: asBool(json['available']) ?? false,
      reason: asString(json['reason']),
    );
  }
}

class DiscoveryInfo {
  const DiscoveryInfo({
    required this.product,
    required this.apiLevel,
    required this.oauth,
    required this.signIn,
  });

  final String product;
  final int apiLevel;
  final OAuthEndpoints oauth;
  final SignInAvailability signIn;

  /// Parses a discovery response body.
  ///
  /// Checks `product == "serviceradar"` and `api_level <= supportedMobileApiLevel`
  /// before inspecting any other fields so a newer server version always yields
  /// [ConnectionProblem.appTooOld] cleanly.
  static DiscoveryParseResult parse(Object? decoded) {
    final json = asJsonMap(decoded);
    if (json == null) {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    final product = asString(json['product']);
    if (product != 'serviceradar') {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    final apiLevel = asInt(json['api_level']);
    if (apiLevel == null || apiLevel < 1) {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    if (apiLevel > supportedMobileApiLevel) {
      return const DiscoveryParseFailure(ConnectionProblem.appTooOld);
    }
    final oauth = OAuthEndpoints.fromJson(asJsonMap(json['oauth']));
    if (oauth == null) {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    final signIn = SignInAvailability.fromJson(asJsonMap(json['sign_in']));
    return DiscoveryParseSuccess(
      DiscoveryInfo(
        product: product!,
        apiLevel: apiLevel,
        oauth: oauth,
        signIn: signIn,
      ),
    );
  }
}

sealed class DiscoveryParseResult {
  const DiscoveryParseResult();
}

final class DiscoveryParseSuccess extends DiscoveryParseResult {
  const DiscoveryParseSuccess(this.info);
  final DiscoveryInfo info;
}

final class DiscoveryParseFailure extends DiscoveryParseResult {
  const DiscoveryParseFailure(this.problem);
  final ConnectionProblem problem;
}
