import 'json_helpers.dart';

class FolderBreadcrumb {
  const FolderBreadcrumb({required this.id, required this.title});

  final String id;
  final String title;

  factory FolderBreadcrumb.fromJson(Map<String, Object?> json) {
    return FolderBreadcrumb(
      id: asStringOrEmpty(json['id']),
      title: asStringOrEmpty(json['title']),
    );
  }
}

class FolderRef {
  const FolderRef({required this.id, required this.title, required this.path});

  final String id;
  final String title;
  final List<FolderBreadcrumb> path;

  factory FolderRef.fromJson(Map<String, Object?> json) {
    return FolderRef(
      id: asStringOrEmpty(json['id']),
      title: asStringOrEmpty(json['title']),
      path: List.unmodifiable([
        for (final item in asJsonList(json['path']))
          if (asJsonMap(item) case final map?) FolderBreadcrumb.fromJson(map),
      ]),
    );
  }
}

class DashboardSummary {
  const DashboardSummary({
    required this.id,
    required this.type,
    required this.title,
    required this.favorite,
    required this.template,
    required this.native,
    required this.path,
    this.description,
    this.folderId,
    this.webPath,
  });

  final String id;
  final String type;
  final String title;
  final String? description;
  final bool favorite;
  final bool template;
  final bool native;
  final String? folderId;
  final List<FolderBreadcrumb> path;
  final String? webPath;

  factory DashboardSummary.fromJson(Map<String, Object?> json) {
    return DashboardSummary(
      id: asStringOrEmpty(json['id']),
      type: asString(json['type']) ?? 'authored',
      title: asStringOrEmpty(json['title']),
      description: asString(json['description']),
      favorite: asBool(json['favorite']) ?? false,
      template: asBool(json['template']) ?? false,
      native: asBool(json['native']) ?? false,
      folderId: asString(json['folder_id']),
      path: List.unmodifiable([
        for (final item in asJsonList(json['path']))
          if (asJsonMap(item) case final map?) FolderBreadcrumb.fromJson(map),
      ]),
      webPath: sanitizeWebPath(asString(json['web_path'])),
    );
  }
}

class DashboardPage {
  const DashboardPage({
    required this.breadcrumbs,
    required this.folders,
    required this.dashboards,
    required this.templates,
    required this.favorites,
    this.folder,
    this.nextPage,
  });

  final FolderRef? folder;
  final List<FolderBreadcrumb> breadcrumbs;
  final List<FolderRef> folders;
  final List<DashboardSummary> dashboards;
  final List<DashboardSummary> templates;
  final List<DashboardSummary> favorites;
  final int? nextPage;

  factory DashboardPage.fromJson(Map<String, Object?> json) {
    final folderJson = asJsonMap(json['folder']);
    return DashboardPage(
      folder: folderJson == null ? null : FolderRef.fromJson(folderJson),
      breadcrumbs: List.unmodifiable([
        for (final item in asJsonList(json['breadcrumbs']))
          if (asJsonMap(item) case final map?) FolderBreadcrumb.fromJson(map),
      ]),
      folders: List.unmodifiable([
        for (final item in asJsonList(json['folders']))
          if (asJsonMap(item) case final map?) FolderRef.fromJson(map),
      ]),
      dashboards: List.unmodifiable([
        for (final item in asJsonList(json['dashboards']))
          if (asJsonMap(item) case final map?) DashboardSummary.fromJson(map),
      ]),
      templates: List.unmodifiable([
        for (final item in asJsonList(json['templates']))
          if (asJsonMap(item) case final map?) DashboardSummary.fromJson(map),
      ]),
      favorites: List.unmodifiable([
        for (final item in asJsonList(json['favorites']))
          if (asJsonMap(item) case final map?) DashboardSummary.fromJson(map),
      ]),
      nextPage: asInt(json['next_page']),
    );
  }
}

class PanelLayout {
  const PanelLayout({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
  });

  final int x;
  final int y;
  final int w;
  final int h;

  factory PanelLayout.fromJson(Map<String, Object?>? json) {
    if (json == null) return const PanelLayout(x: 0, y: 0, w: 12, h: 4);
    return PanelLayout(
      x: asInt(json['x']) ?? 0,
      y: asInt(json['y']) ?? 0,
      w: asInt(json['w']) ?? 12,
      h: asInt(json['h']) ?? 4,
    );
  }
}

class DashboardPanelDef {
  const DashboardPanelDef({
    required this.id,
    required this.title,
    required this.type,
    required this.layout,
    required this.refreshSeconds,
    this.section,
  });

  final String id;
  final String title;
  final String type;
  final PanelLayout layout;
  final int refreshSeconds;
  final String? section;

  factory DashboardPanelDef.fromJson(Map<String, Object?> json) {
    final rawSection = asString(json['section'])?.trim();
    return DashboardPanelDef(
      id: asStringOrEmpty(json['id']),
      title: asStringOrEmpty(json['title']),
      type: asStringOrEmpty(json['type']),
      layout: PanelLayout.fromJson(asJsonMap(json['layout'])),
      refreshSeconds: asInt(json['refresh_seconds']) ?? 0,
      section: (rawSection == null || rawSection.isEmpty) ? null : rawSection,
    );
  }
}

class DashboardVariable {
  const DashboardVariable({
    required this.name,
    required this.label,
    required this.type,
    required this.defaultValue,
    required this.options,
  });

  final String name;
  final String label;
  final String type;
  final String defaultValue;
  final List<String> options;

  factory DashboardVariable.fromJson(Map<String, Object?> json) {
    return DashboardVariable(
      name: asStringOrEmpty(json['name']),
      label: asString(json['label']) ?? asStringOrEmpty(json['name']),
      type: asString(json['type']) ?? 'string',
      defaultValue: asString(json['default']) ?? '',
      options: asStringList(json['options']),
    );
  }
}

class DashboardFolderInfo {
  const DashboardFolderInfo({required this.id, required this.path});

  final String id;
  final List<FolderBreadcrumb> path;

  factory DashboardFolderInfo.fromJson(Map<String, Object?> json) {
    return DashboardFolderInfo(
      id: asStringOrEmpty(json['id']),
      path: List.unmodifiable([
        for (final item in asJsonList(json['path']))
          if (asJsonMap(item) case final map?) FolderBreadcrumb.fromJson(map),
      ]),
    );
  }
}

class DashboardDetail {
  const DashboardDetail({
    required this.id,
    required this.title,
    required this.favorite,
    required this.template,
    required this.panels,
    required this.variables,
    this.description,
    this.folder,
    this.webPath,
    this.basemap,
  });

  final String id;
  final String title;
  final String? description;
  final bool favorite;
  final bool template;
  final DashboardFolderInfo? folder;
  final List<DashboardPanelDef> panels;

  /// Deduplicated by variable name, keeping the first occurrence.
  final List<DashboardVariable> variables;
  final String? webPath;
  final Map<String, Object?>? basemap;

  Map<String, String> defaultVariableValues() => {
    for (final variable in variables) variable.name: variable.defaultValue,
  };

  factory DashboardDetail.fromJson(Map<String, Object?> json) {
    final folderJson = asJsonMap(json['folder']);
    final seenNames = <String>{};
    final variables = <DashboardVariable>[];
    for (final raw in asJsonList(json['variables'])) {
      final map = asJsonMap(raw);
      if (map == null) continue;
      final variable = DashboardVariable.fromJson(map);
      if (variable.name.isEmpty || !seenNames.add(variable.name)) continue;
      variables.add(variable);
    }
    return DashboardDetail(
      id: asStringOrEmpty(json['id']),
      title: asStringOrEmpty(json['title']),
      description: asString(json['description']),
      favorite: asBool(json['favorite']) ?? false,
      template: asBool(json['template']) ?? false,
      folder: folderJson == null
          ? null
          : DashboardFolderInfo.fromJson(folderJson),
      panels: List.unmodifiable([
        for (final item in asJsonList(json['panels']))
          if (asJsonMap(item) case final map?) DashboardPanelDef.fromJson(map),
      ]),
      variables: List.unmodifiable(variables),
      webPath: sanitizeWebPath(asString(json['web_path'])),
      basemap: asJsonMap(json['basemap']),
    );
  }
}
