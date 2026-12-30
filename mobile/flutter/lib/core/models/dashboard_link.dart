import '../network/installation_address.dart';

final _dashboardPath = RegExp(
  r'^/(dashboard|dashboards)/([a-z0-9]+(?:-[a-z0-9]+)*)(?:\?folder=([0-9a-f-]+))?$',
);
final _folderId = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// The API returns an authored slug, numeric reference or UUID, and a
/// package's exact route slug. Rebuild only those routes on the installation
/// that returned them. Folder context only applies to authored templates.
Uri? dashboardLink({
  required Uri installation,
  required String kind,
  required String id,
  required String? path,
  String? folder,
}) {
  if (path == null || id.isEmpty) return null;
  final base = installationAddress(installation.toString(), scanned: true);
  final parts = _dashboardPath.firstMatch(path);
  if (base == null || parts == null) return null;
  final route = parts[1]!;
  final ref = parts[2]!;
  final selected = parts[3];
  if (kind == 'package') {
    if (route != 'dashboards' || ref != id || selected != null) return null;
  } else if (kind == 'authored') {
    if (route != 'dashboard' || (_folderId.hasMatch(ref) && ref != id)) {
      return null;
    }
    if (selected != null &&
        (selected != folder || !_folderId.hasMatch(selected))) {
      return null;
    }
  } else {
    return null;
  }
  return base.replace(
    path: '${base.path}/$route/$ref',
    queryParameters: selected == null ? null : {'folder': selected},
  );
}
