part of 'serviceradar_api.dart';

extension ServiceRadarDashboardApi on ServiceRadarApi {
  /// `GET /api/mobile/v1/dashboards`.
  Future<DashboardPage> listDashboards({
    required Uri baseUri,
    required String accessToken,
    String? folder,
    int page = 0,
  }) async {
    final query = <String, String>{
      if (folder != null && folder.isNotEmpty) 'folder': folder,
      'page': '$page',
    };
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, '/api/mobile/v1/dashboards', query),
        headers: _authHeaders(accessToken),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    if (map == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return DashboardPage.fromJson(map);
  }

  /// `GET /api/mobile/v1/dashboards/search`.
  Future<DashboardPage> searchDashboards({
    required Uri baseUri,
    required String accessToken,
    required String query,
    int page = 0,
  }) async {
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, '/api/mobile/v1/dashboards/search', {
          'q': query,
          'page': '$page',
        }),
        headers: _authHeaders(accessToken),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    if (map == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return DashboardPage.fromJson(map);
  }

  /// `POST /api/mobile/v1/dashboards/favorite`.
  Future<void> setDashboardFavorite({
    required Uri baseUri,
    required String accessToken,
    required String type,
    required String id,
    required bool favorite,
  }) async {
    final payload = jsonEncode({'type': type, 'id': id, 'favorite': favorite});
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(baseUri, '/api/mobile/v1/dashboards/favorite'),
        headers: _authHeaders(accessToken, contentType: 'application/json'),
        body: Uint8List.fromList(utf8.encode(payload)),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
  }

  /// `GET /api/mobile/v1/dashboards/authored/:id`.
  Future<DashboardDetail> getAuthoredDashboard({
    required Uri baseUri,
    required String accessToken,
    required String id,
    String? folder,
  }) => _getDashboardDetail(
    baseUri: baseUri,
    accessToken: accessToken,
    path: '/api/mobile/v1/dashboards/authored/${Uri.encodeComponent(id)}',
    folder: folder,
  );

  /// `GET /api/mobile/v1/dashboards/package/:slug`.
  Future<DashboardDetail> getPackageDashboard({
    required Uri baseUri,
    required String accessToken,
    required String slug,
    String? folder,
  }) => _getDashboardDetail(
    baseUri: baseUri,
    accessToken: accessToken,
    path: '/api/mobile/v1/dashboards/package/${Uri.encodeComponent(slug)}',
    folder: folder,
  );

  Future<DashboardDetail> _getDashboardDetail({
    required Uri baseUri,
    required String accessToken,
    required String path,
    String? folder,
  }) async {
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, path, {
          if (folder != null && folder.isNotEmpty) 'folder': folder,
        }),
        headers: _authHeaders(accessToken),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    if (map == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return DashboardDetail.fromJson(map);
  }

  /// `POST /api/mobile/v1/dashboards/:type/:id/panels/:panelId/data`.
  Future<PanelEnvelope> getPanelData({
    required Uri baseUri,
    required String accessToken,
    required String type,
    required String dashboardId,
    required String panelId,
    String? folder,
    Map<String, String> variables = const {},
    Object? time,
  }) async {
    final payload = jsonEncode({
      'folder': folder,
      'variables': variables,
      'time': time,
    });
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(
          baseUri,
          '/api/mobile/v1/dashboards/${Uri.encodeComponent(type)}/${Uri.encodeComponent(dashboardId)}/panels/${Uri.encodeComponent(panelId)}/data',
        ),
        headers: _authHeaders(accessToken, contentType: 'application/json'),
        body: Uint8List.fromList(utf8.encode(payload)),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    if (map == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return PanelEnvelope.fromJson(map);
  }

  /// `POST /api/mobile/v1/dashboards/:type/:id/panels/:panelId/layers/:layerId/data`.
  Future<LayerDataResponse> getLayerData({
    required Uri baseUri,
    required String accessToken,
    required String type,
    required String dashboardId,
    required String panelId,
    required String layerId,
    String? folder,
    Map<String, String> variables = const {},
    Object? time,
  }) async {
    final payload = jsonEncode({
      'folder': folder,
      'variables': variables,
      'time': time,
    });
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(
          baseUri,
          '/api/mobile/v1/dashboards/${Uri.encodeComponent(type)}/${Uri.encodeComponent(dashboardId)}/panels/${Uri.encodeComponent(panelId)}/layers/${Uri.encodeComponent(layerId)}/data',
        ),
        headers: _authHeaders(
          accessToken,
          contentType: 'application/json',
          accept: 'application/vnd.apache.arrow.file',
        ),
        body: Uint8List.fromList(utf8.encode(payload)),
        maxResponseBytes: arrowMaxResponseBytes,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final truncatedHeader = response.header('x-serviceradar-truncated');
    final unplacedHeader = response.header('x-serviceradar-unplaced');
    return LayerDataResponse(
      bytes: response.bodyBytes,
      truncated: truncatedHeader == 'true' || truncatedHeader == '1',
      unplaced: int.tryParse(unplacedHeader ?? '') ?? 0,
    );
  }
}
