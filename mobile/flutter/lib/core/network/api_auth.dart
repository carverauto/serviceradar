/// Supplies a bearer token to each authenticated API call.
///
/// Implementations resolve the token per call and may retry once with a
/// refreshed token after an HTTP 401, so long-lived screens and data sources
/// never hold an access token that can expire under them.
abstract interface class ApiAuth {
  Future<T> run<T>(Future<T> Function(String accessToken) action);
}

/// [ApiAuth] that always hands out the same token, with no refresh.
class StaticApiAuth implements ApiAuth {
  const StaticApiAuth(this.accessToken);

  final String accessToken;

  @override
  Future<T> run<T>(Future<T> Function(String accessToken) action) =>
      action(accessToken);
}
