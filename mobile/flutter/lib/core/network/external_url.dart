import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Privacy policy URL required by App Store / Play Store disclosures.
const String serviceRadarPrivacyPolicyUrl =
    'https://serviceradar.cloud/privacy';

/// Platform channel for OS-level link opening (`UIApplication.shared.open` on
/// iOS, `Intent.ACTION_VIEW` on Android).
const MethodChannel platformLinksChannel = MethodChannel(
  'com.serviceradar.mobile/platform',
);

/// Opens an HTTPS [url] in the system browser, returning `false` when the
/// platform channel is unavailable or refuses the request.
Future<bool> openExternalHttpsUrl(Uri url) async {
  if (!url.isScheme('https') || url.host.isEmpty) return false;
  try {
    return await platformLinksChannel.invokeMethod<bool>(
          'openExternalUrl',
          <String, Object?>{'url': url.toString()},
        ) ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}

/// Opens [serviceRadarPrivacyPolicyUrl] in the system browser, falling back to
/// a selectable URL dialog when no browser launcher is available.
Future<void> openServiceRadarPrivacyPolicy(BuildContext context) async {
  final launched = await openExternalHttpsUrl(
    Uri.parse(serviceRadarPrivacyPolicyUrl),
  );
  if (launched || !context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Privacy Policy'),
      content: const SelectableText(serviceRadarPrivacyPolicyUrl),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}
