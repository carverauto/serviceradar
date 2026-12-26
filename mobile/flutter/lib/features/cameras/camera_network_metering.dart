import 'package:flutter/services.dart';

/// Platform channel reporting whether the active network is metered
/// (cellular, hotspot, or Low Data Mode).
const MethodChannel networkMeteringChannel = MethodChannel(
  'com.serviceradar.mobile/network',
);

/// Returns whether the active network is metered.
///
/// iOS answers from `NWPathMonitor` (`isExpensive || isConstrained`) and
/// Android from `ConnectivityManager.isActiveNetworkMetered`. Reports
/// unmetered when the platform does not implement the channel.
Future<bool> isActiveNetworkMetered() async {
  try {
    return await networkMeteringChannel.invokeMethod<bool>('isMetered') ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}
