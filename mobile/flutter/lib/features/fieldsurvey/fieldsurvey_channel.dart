import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Platform capability state for FieldSurvey LiDAR room capture.
@immutable
class FieldSurveyCapability {
  const FieldSurveyCapability({
    required this.supported,
    required this.hasLidar,
    this.reason,
  });

  final bool supported;
  final bool hasLidar;
  final String? reason;

  static const String lidarRequiredMessage =
      'FieldSurvey requires an iPhone or iPad with LiDAR';

  factory FieldSurveyCapability.fromMap(Map<Object?, Object?> map) {
    final supported = map['supported'] == true;
    final hasLidar = map['hasLidar'] == true;
    final rawReason = map['reason'];
    return FieldSurveyCapability(
      supported: supported,
      hasLidar: hasLidar,
      reason: rawReason is String && rawReason.isNotEmpty ? rawReason : null,
    );
  }
}

/// Metadata for a locally recorded FieldSurvey bundle awaiting or finished upload.
@immutable
class LocalSurveySummary {
  const LocalSurveySummary({
    required this.id,
    required this.title,
    required this.sampleCount,
    required this.uploaded,
    this.createdAt,
  });

  final String id;
  final String title;
  final int sampleCount;
  final bool uploaded;
  final DateTime? createdAt;

  factory LocalSurveySummary.fromMap(Map<Object?, Object?> map) {
    final rawCreated = map['createdAt'];
    return LocalSurveySummary(
      id: map['id'] is String ? map['id']! as String : '',
      title: map['title'] is String ? map['title']! as String : 'Survey',
      sampleCount: map['sampleCount'] is num
          ? (map['sampleCount']! as num).toInt()
          : 0,
      uploaded: map['uploaded'] == true,
      createdAt: rawCreated is String ? DateTime.tryParse(rawCreated) : null,
    );
  }
}

/// Result returned when starting a capture or uploading a local survey.
@immutable
class FieldSurveyActionResult {
  const FieldSurveyActionResult({
    required this.ok,
    this.message,
    this.surveyId,
  });

  final bool ok;
  final String? message;
  final String? surveyId;

  factory FieldSurveyActionResult.fromMap(Map<Object?, Object?> map) {
    return FieldSurveyActionResult(
      ok: map['ok'] == true,
      message: map['message'] is String ? map['message']! as String : null,
      surveyId: map['surveyId'] is String ? map['surveyId']! as String : null,
    );
  }
}

/// Flutter bridge over `MethodChannel('com.serviceradar.mobile/fieldsurvey')`.
///
/// Always forwards the caller's active app bearer token directly to the
/// native bridge; never persists passwords or hardcoded network endpoints.
class FieldSurveyChannel {
  FieldSurveyChannel({MethodChannel? channel, this._platformOverride})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.serviceradar.mobile/fieldsurvey';

  final MethodChannel _channel;
  final TargetPlatform? _platformOverride;

  TargetPlatform get _platform => _platformOverride ?? defaultTargetPlatform;

  /// Checks whether this device supports LiDAR FieldSurvey capture.
  Future<FieldSurveyCapability> checkCapability() async {
    if (_platform != TargetPlatform.iOS) {
      return const FieldSurveyCapability(
        supported: false,
        hasLidar: false,
        reason: FieldSurveyCapability.lidarRequiredMessage,
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'checkCapability',
      );
      if (raw == null) {
        return const FieldSurveyCapability(
          supported: false,
          hasLidar: false,
          reason: FieldSurveyCapability.lidarRequiredMessage,
        );
      }
      return FieldSurveyCapability.fromMap(raw);
    } on MissingPluginException {
      return const FieldSurveyCapability(
        supported: false,
        hasLidar: false,
        reason: FieldSurveyCapability.lidarRequiredMessage,
      );
    } on PlatformException catch (e) {
      return FieldSurveyCapability(
        supported: false,
        hasLidar: false,
        reason: e.message ?? FieldSurveyCapability.lidarRequiredMessage,
      );
    }
  }

  static const insecureServerMessage =
      'Field surveys require an HTTPS server connection.';

  /// Whether [serverUrl] may receive a bearer token from native capture code.
  static bool isSecureServerUrl(Uri serverUrl) =>
      serverUrl.isScheme('https') && serverUrl.host.isNotEmpty;

  /// Launches a native capture session using the active [serverUrl] and
  /// [bearerToken].
  Future<FieldSurveyActionResult> startSurvey({
    required Uri serverUrl,
    required String bearerToken,
  }) async {
    if (_platform != TargetPlatform.iOS) {
      return const FieldSurveyActionResult(
        ok: false,
        message: FieldSurveyCapability.lidarRequiredMessage,
      );
    }
    if (bearerToken.trim().isEmpty) {
      return const FieldSurveyActionResult(
        ok: false,
        message: 'Sign in first to start a field survey.',
      );
    }
    if (!isSecureServerUrl(serverUrl)) {
      return const FieldSurveyActionResult(
        ok: false,
        message: insecureServerMessage,
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'startSurvey',
        <String, Object?>{
          'serverUrl': serverUrl.toString(),
          'bearerToken': bearerToken,
        },
      );
      return raw == null
          ? const FieldSurveyActionResult(ok: false, message: 'No response')
          : FieldSurveyActionResult.fromMap(raw);
    } on MissingPluginException {
      return const FieldSurveyActionResult(
        ok: false,
        message: FieldSurveyCapability.lidarRequiredMessage,
      );
    } on PlatformException catch (e) {
      return FieldSurveyActionResult(
        ok: false,
        message: e.message ?? 'Could not start field survey.',
      );
    }
  }

  /// Lists locally stored surveys captured on this device.
  Future<List<LocalSurveySummary>> listLocalSurveys() async {
    if (_platform != TargetPlatform.iOS) {
      return const <LocalSurveySummary>[];
    }
    try {
      final rawList = await _channel.invokeListMethod<Object?>(
        'listLocalSurveys',
      );
      if (rawList == null) return const <LocalSurveySummary>[];
      return List<LocalSurveySummary>.unmodifiable([
        for (final entry in rawList)
          if (entry is Map<Object?, Object?>) LocalSurveySummary.fromMap(entry),
      ]);
    } on MissingPluginException {
      return const <LocalSurveySummary>[];
    } on PlatformException {
      return const <LocalSurveySummary>[];
    }
  }

  /// Uploads a local survey bundle using the active [serverUrl] and
  /// [bearerToken].
  Future<FieldSurveyActionResult> uploadSurvey({
    required String surveyId,
    required Uri serverUrl,
    required String bearerToken,
  }) async {
    if (_platform != TargetPlatform.iOS) {
      return const FieldSurveyActionResult(
        ok: false,
        message: FieldSurveyCapability.lidarRequiredMessage,
      );
    }
    if (bearerToken.trim().isEmpty) {
      return const FieldSurveyActionResult(
        ok: false,
        message: 'Sign in first to upload a field survey.',
      );
    }
    if (!isSecureServerUrl(serverUrl)) {
      return const FieldSurveyActionResult(
        ok: false,
        message: insecureServerMessage,
      );
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'uploadSurvey',
        <String, Object?>{
          'surveyId': surveyId,
          'serverUrl': serverUrl.toString(),
          'bearerToken': bearerToken,
        },
      );
      return raw == null
          ? const FieldSurveyActionResult(ok: false, message: 'No response')
          : FieldSurveyActionResult.fromMap(raw);
    } on MissingPluginException {
      return const FieldSurveyActionResult(
        ok: false,
        message: FieldSurveyCapability.lidarRequiredMessage,
      );
    } on PlatformException catch (e) {
      return FieldSurveyActionResult(
        ok: false,
        message: e.message ?? 'Could not upload survey.',
      );
    }
  }
}
