import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Privacy policy URL required by App Store / Play Store disclosures.
const String serviceRadarPrivacyPolicyUrl =
    'https://serviceradar.cloud/privacy';

/// Platform channel for opening [serviceRadarPrivacyPolicyUrl] (`UIApplication.shared.open` on
/// iOS, `Intent.ACTION_VIEW` on Android).
const MethodChannel platformLinksChannel = MethodChannel(
  'com.serviceradar.mobile/platform',
);

/// Opens [serviceRadarPrivacyPolicyUrl] in the system browser, falling back to
/// a selectable URL dialog when no browser launcher is available.
Future<void> openServiceRadarPrivacyPolicy(BuildContext context) async {
  bool launched;
  try {
    launched =
        await platformLinksChannel.invokeMethod<bool>('openPrivacyPolicy') ??
        false;
  } on MissingPluginException {
    launched = false;
  } on PlatformException {
    launched = false;
  }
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
