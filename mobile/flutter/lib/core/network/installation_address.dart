import 'dart:io';

/// Parse the original text before Uri can normalize away a dot segment,
/// backslash, empty userinfo or a query. A QR must contain its own scheme.
Uri? installationAddress(String input, {required bool scanned}) {
  final text = scanned ? input : input.trim();
  if (text.isEmpty || text.length > 1024) return null;
  final address = scanned || text.contains('://') ? text : 'https://$text';
  final parts = _address.firstMatch(address);
  if (parts == null) return null;
  final host = parts[1]!;
  final port = int.tryParse(parts[2] ?? '443');
  if (port == null || port < 1 || port > 65535) return null;
  final path = parts[3]!;
  if (path.split('/').any((p) => p == '.' || p == '..')) return null;
  if (host.startsWith('[')) {
    final ip = InternetAddress.tryParse(host.substring(1, host.length - 1));
    if (ip?.type != InternetAddressType.IPv6) return null;
  } else {
    if (host.length > 253 || !host.split('.').every(_label.hasMatch)) {
      return null;
    }
    // Browser URL parsers accept shorthand and octal IPv4. Only allow dotted decimal.
    if (_numericHost.hasMatch(host) &&
        InternetAddress.tryParse(host)?.address != host) {
      return null;
    }
  }
  return Uri.tryParse(
    address.endsWith('/') ? address.substring(0, address.length - 1) : address,
  );
}

final _address = RegExp(
  r'^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?((?:/[a-z0-9_.~-]+)*/?)$',
  caseSensitive: false,
);
final _label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
final _numericHost = RegExp(
  r'^(?:0[xX][a-fA-F0-9]+|\d+)(?:\.(?:0[xX][a-fA-F0-9]+|\d+))*$',
);
