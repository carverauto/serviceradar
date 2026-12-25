part of 'app_session.dart';

extension AppSessionContent on AppSession {
  Future<void> openFolder(String folder) async {
    if (_appLock.isLocked) return;
    _currentFolder = folder;
    _nextPage = null;
    pages.clear();
    await _fetchFolderPage(folder: folder, page: 0);
  }

  Future<void> loadMore() async {
    if (_appLock.isLocked) return;
    final next = _nextPage;
    if (next == null) return;
    await _fetchFolderPage(folder: _currentFolder, page: next);
  }

  Future<void> _fetchFolderPage({String? folder, required int page}) async {
    final installation = _activeInstallation;
    final baseUri = _activeBaseUri;
    if (installation == null || baseUri == null) return;
    final tokens = await _store.loadTokens(installation.id);
    if (tokens == null) return;

    final result = await api.listDashboards(
      baseUri: baseUri,
      accessToken: tokens.accessToken,
      folder: folder,
      page: page,
    );
    pages.add([for (final d in result.dashboards) d.title]);
    _nextPage = result.nextPage;
  }

  Future<void> openDashboard({
    required String dashboardId,
    String? folder,
    String type = 'authored',
  }) async {
    if (_appLock.isLocked) return;
    final installation = _activeInstallation;
    final baseUri = _activeBaseUri;
    if (installation == null || baseUri == null) return;
    final tokens = await _store.loadTokens(installation.id);
    if (tokens == null) return;

    _openDashboardFolder = folder;
    _openDashboardType = type;
    final detail = type == 'package'
        ? await api.getPackageDashboard(
            baseUri: baseUri,
            accessToken: tokens.accessToken,
            slug: dashboardId,
            folder: folder,
          )
        : await api.getAuthoredDashboard(
            baseUri: baseUri,
            accessToken: tokens.accessToken,
            id: dashboardId,
            folder: folder,
          );
    openDashboardDetail = detail;
    variables = detail.defaultVariableValues();
    panels = {};
    await _reloadAllPanels();
  }

  Future<void> setVariable(String name, String value) async {
    if (_appLock.isLocked) return;
    variables = {...variables, name: value};
    await _reloadAllPanels();
  }

  Future<void> _reloadAllPanels() async {
    final detail = openDashboardDetail;
    final installation = _activeInstallation;
    final baseUri = _activeBaseUri;
    if (detail == null || installation == null || baseUri == null) return;
    final tokens = await _store.loadTokens(installation.id);
    if (tokens == null) return;

    final nextPanels = <String, PanelState>{};
    for (final panel in detail.panels) {
      if (_appLock.isLocked) return;
      final envelope = await api.getPanelData(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
        type: _openDashboardType,
        dashboardId: detail.id,
        panelId: panel.id,
        folder: _openDashboardFolder,
        variables: variables,
      );
      nextPanels[panel.id] = await _buildPanelState(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
        dashboardId: detail.id,
        panelId: panel.id,
        envelope: envelope,
      );
    }
    panels = Map.unmodifiable(nextPanels);
  }

  Future<PanelState> _buildPanelState({
    required Uri baseUri,
    required String accessToken,
    required String dashboardId,
    required String panelId,
    required PanelEnvelope envelope,
  }) async {
    final error = envelope.error;
    if (error != null) {
      return PanelState(
        error: error.code,
        message: error.message,
        envelope: envelope,
      );
    }
    final data = envelope.data;
    if (data is ValuePanelData) {
      return PanelState(text: data.text, envelope: envelope);
    }
    if (data is GaugePanelData) {
      return PanelState(text: data.text, envelope: envelope);
    }
    if (data is AvailabilityPanelData) {
      return PanelState(text: data.text, envelope: envelope);
    }
    if (data is MapPanelData) {
      final notes = <String>[];
      if (data.exceedsLayerLimit) {
        notes.add(
          'Not all layers are shown, because a map can have at most 6.',
        );
      }
      final requestedLayers = <String>[];
      var totalRows = 0;
      for (final layer in data.displayedLayers) {
        if (_appLock.isLocked) break;
        final layerResponse = await api.getLayerData(
          baseUri: baseUri,
          accessToken: accessToken,
          type: _openDashboardType,
          dashboardId: dashboardId,
          panelId: panelId,
          layerId: layer.id,
          folder: _openDashboardFolder,
          variables: variables,
        );
        requestedLayers.add(layer.id);
        final table = ArrowDecoder.decode(layerResponse.bytes);
        totalRows += table.numRows;
      }
      if (totalRows == 0) {
        notes.add('There is nothing to show on this map.');
      }
      return PanelState(
        layers: List.unmodifiable(requestedLayers),
        notes: List.unmodifiable(notes),
        envelope: envelope,
      );
    }
    return PanelState(envelope: envelope);
  }
}
