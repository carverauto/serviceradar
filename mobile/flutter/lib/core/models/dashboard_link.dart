import '../network/installation_address.dart';

final _authoredPath = RegExp(
  r'^/dashboard/([a-z0-9]+(?:-[a-z0-9]+)*)(?:\?folder=([0-9a-f-]+))?$',
);
final _packagePath = RegExp(r'^/dashboards/([a-z0-9][a-z0-9-]{1,62})$');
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
  if (path == null || id.isEmpty || !installation.isScheme('https')) {
    return null;
  }
  final base = installationAddress(installation.toString(), scanned: false);
  if (base == null) return null;
  if (kind == 'package') {
    final parts = _packagePath.firstMatch(path);
    final ref = parts?[1];
    if (ref == null || ref != id) return null;
    return base.replace(path: '${base.path}/dashboards/$ref');
  }
  if (kind == 'authored') {
    final parts = _authoredPath.firstMatch(path);
    if (parts == null) return null;
    final ref = parts[1]!;
    final selected = parts[2];
    if (_folderId.hasMatch(ref) && ref != id) return null;
    if (selected != null &&
        (selected != folder || !_folderId.hasMatch(selected))) {
      return null;
    }
    return base.replace(
      path: '${base.path}/dashboard/$ref',
      queryParameters: selected == null ? null : {'folder': selected},
    );
  }
  return null;
}
