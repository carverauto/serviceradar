import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../core/models/dashboard_link.dart';
import '../../core/network/api_auth.dart';
import '../../core/network/serviceradar_api.dart';

/// Keep browser actions independent from native panel loading and the token
/// used for the API. A session change can precede a dashboard route rebuild.
class DashboardWebActions extends StatelessWidget {
  const DashboardWebActions({
    super.key,
    required this.baseUri,
    required this.auth,
    required this.kind,
    required this.id,
    required this.path,
    this.folder,
  });

  final Uri baseUri;
  final ApiAuth auth;
  final String kind;
  final String id;
  final String? path;
  final String? folder;

  @override
  Widget build(BuildContext context) {
    final link = dashboardLink(
      installation: baseUri,
      kind: kind,
      id: id,
      path: path,
      folder: folder,
    );
    if (link == null) return const SizedBox.shrink();
    if (auth case final InstallationApiAuth session) {
      return Consumer(
        builder: (context, ref, _) {
          final active = ref.watch(activeInstallationProvider);
          if (ref.watch(appLockStateProvider).isLocked ||
              active == null ||
              active.id != session.installation.id ||
              session.baseUri != baseUri ||
              ServiceRadarApi.normalizeServerAddress(active.serverAddress) !=
                  baseUri) {
            return const SizedBox.shrink();
          }
          return _buttons(context, link);
        },
      );
    }
    return _buttons(context, link);
  }

  Widget _buttons(BuildContext context, Uri link) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          children: [
            TextButton.icon(
              icon: const Icon(Icons.open_in_new),
              label: const Text('Open in browser'),
              onPressed: () => _open(context, link),
            ),
            TextButton.icon(
              icon: const Icon(Icons.link),
              label: const Text('Copy link'),
              onPressed: () => _copy(context, link),
            ),
          ],
        ),
        Text(
          'The browser may ask you to sign in.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  Future<void> _open(BuildContext context, Uri link) async {
    try {
      if (await launchUrl(link, mode: LaunchMode.externalApplication)) return;
    } on PlatformException {
      // A platform without a browser can still copy the address.
    }
    if (context.mounted) {
      _notice(context, 'Could not open a browser. Try Copy link.');
    }
  }

  Future<void> _copy(BuildContext context, Uri link) async {
    try {
      await Clipboard.setData(ClipboardData(text: link.toString()));
      if (context.mounted) _notice(context, 'Dashboard link copied.');
    } on PlatformException {
      if (context.mounted) {
        _notice(context, 'Could not copy the dashboard link.');
      }
    }
  }

  void _notice(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
