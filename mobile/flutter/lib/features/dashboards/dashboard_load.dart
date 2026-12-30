part of 'dashboard_detail_screen.dart';

/// Supported dashboard time range selector values.
enum DashboardTimeRange {
  last1h('last_1h', '1h'),
  last6h('last_6h', '6h'),
  last24h('last_24h', '24h'),
  last7d('last_7d', '7d'),
  last30d('last_30d', '30d');

  const DashboardTimeRange(this.wireValue, this.label);
  final String wireValue;
  final String label;
}

class _PanelLoadState {
  const _PanelLoadState({
    this.loading = false,
    this.envelope,
    this.mapPayloads = const {},
    this.errorMessage,
  });

  final bool loading;
  final PanelEnvelope? envelope;
  final Map<String, RawMapLayerPayload> mapPayloads;
  final String? errorMessage;
}

Future<DashboardDetail> _fetchDashboardDetail({
  required ServiceRadarApi api,
  required Uri baseUri,
  required ApiAuth auth,
  required String type,
  required String id,
  String? folder,
}) => type == 'package'
    ? auth.run(
        (token) => api.getPackageDashboard(
          baseUri: baseUri,
          accessToken: token,
          slug: id,
          folder: folder,
        ),
      )
    : auth.run(
        (token) => api.getAuthoredDashboard(
          baseUri: baseUri,
          accessToken: token,
          id: id,
          folder: folder,
        ),
      );

String _detailErrorMessage(Object error) =>
    error is MobileHttpException && error.statusCode == 403
    ? 'You do not have permission to view this dashboard.'
    : 'Could not load this dashboard right now.';

Future<_PanelLoadState> _fetchPanelState({
  required ServiceRadarApi api,
  required Uri baseUri,
  required ApiAuth auth,
  required String type,
  required DashboardDetail detail,
  required DashboardPanelDef panel,
  required Map<String, String> variables,
  required DashboardTimeRange timeRange,
  String? folder,
}) async {
  try {
    final envelope = await auth.run(
      (token) => api.getPanelData(
        baseUri: baseUri,
        accessToken: token,
        type: type,
        dashboardId: detail.id,
        panelId: panel.id,
        folder: folder,
        variables: variables,
        time: timeRange.wireValue,
      ),
    );

    final data = envelope.data;
    if (data is! MapPanelData || envelope.error != null) {
      return _PanelLoadState(envelope: envelope);
    }
    Future<RawMapLayerPayload?> fetchLayer(String layerId) async {
      try {
        final layerRes = await auth.run(
          (token) => api.getLayerData(
            baseUri: baseUri,
            accessToken: token,
            type: type,
            dashboardId: detail.id,
            panelId: panel.id,
            layerId: layerId,
            folder: folder,
            variables: variables,
            time: timeRange.wireValue,
          ),
        );
        return RawMapLayerPayload(
          layerId: layerId,
          bytes: layerRes.bytes,
          truncated: layerRes.truncated,
          unplacedHeader: layerRes.unplaced,
        );
      } catch (_) {
        return null;
      }
    }

    final payloads = await Future.wait(<Future<RawMapLayerPayload?>>[
      for (final layer in data.displayedLayers) fetchLayer(layer.id),
    ]);
    if (payloads.isNotEmpty && payloads.every((p) => p == null)) {
      return const _PanelLoadState(
        errorMessage: 'Could not load this map right now.',
      );
    }
    return _PanelLoadState(
      envelope: envelope,
      mapPayloads: <String, RawMapLayerPayload>{
        for (final payload in payloads.nonNulls) payload.layerId: payload,
      },
    );
  } on MobileHttpException catch (error) {
    return _PanelLoadState(
      errorMessage: error.statusCode == 403
          ? 'You do not have permission to view this panel.'
          : 'Could not load this panel right now.',
    );
  } catch (_) {
    return const _PanelLoadState(
      errorMessage: 'Could not load this panel right now.',
    );
  }
}

const String _defaultUntaggedSection = 'General';

List<String> _extractDashboardSections(List<DashboardPanelDef> panels) {
  final nonNullDistinct = <String>{};
  for (final panel in panels) {
    final section = panel.section;
    if (section != null && section.isNotEmpty) {
      nonNullDistinct.add(section);
    }
  }
  if (nonNullDistinct.length < 2) return const [];
  final ordered = <String>[];
  final seen = <String>{};
  for (final panel in panels) {
    final label = (panel.section != null && panel.section!.isNotEmpty)
        ? panel.section!
        : _defaultUntaggedSection;
    if (seen.add(label)) ordered.add(label);
  }
  return List.unmodifiable(ordered);
}

List<DashboardPanelDef> _panelsForSection(
  List<DashboardPanelDef> panels,
  List<String> sections,
  String? selectedSection,
) {
  if (sections.length < 2) return panels;
  final active = (selectedSection != null && sections.contains(selectedSection))
      ? selectedSection
      : sections.first;
  return [
    for (final panel in panels)
      if (((panel.section != null && panel.section!.isNotEmpty)
              ? panel.section!
              : _defaultUntaggedSection) ==
          active)
        panel,
  ];
}
