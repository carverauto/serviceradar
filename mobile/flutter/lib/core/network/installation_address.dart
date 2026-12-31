import 'dart:io';

/// Parse the original text before Uri can normalize away a dot segment,
/// backslash, empty userinfo or a query. A QR must contain its own scheme.
Uri? installationAddress(String input, {required bool scanned}) {
  final text = scanned ? input : input.trim();
  if (text.isEmpty || text.length > 1024) return null;
  final address = scanned || text.contains('://') ? text : 'https://$text';
  final parts = (scanned ? _scannedAddress : _manualAddress).firstMatch(
    address,
  );
  if (parts == null) return null;
  final host = parts[1]!;
  final port = int.tryParse(parts[2] ?? '443');
  if (port == null || port < 1 || port > 65535) return null;
  final path = parts[3]!;
  if (!_validPath(path)) return null;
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

bool _validPath(String path) {
  for (final segment in path.split('/')) {
    if (segment.isEmpty) continue;
    if (segment == '.' || segment == '..') return false;
    if (segment.contains('%')) {
      for (var i = 0; i < segment.length; i++) {
        if (segment.codeUnitAt(i) != 0x25) continue;
        if (i + 2 >= segment.length) return false;
        final hex = segment.substring(i + 1, i + 3);
        if (!_hexPair.hasMatch(hex)) return false;
        final byte = int.parse(hex, radix: 16);
        if (byte < 0x20 || byte == 0x7f || byte == 0x2f || byte == 0x5c) {
          return false;
        }
        i += 2;
      }
      final String decoded;
      try {
        decoded = Uri.decodeComponent(segment);
      } on ArgumentError {
        return false;
      }
      if (decoded == '.' || decoded == '..') return false;
    }
  }
  return true;
}

final _scannedAddress = RegExp(
  r'^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?((?:/[a-z0-9_.~-]+)*/?)$',
  caseSensitive: false,
);
final _manualAddress = RegExp(
  r"^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?((?:/[a-z0-9_.~!$&'()*+,;=:@%-]+)*/?)$",
  caseSensitive: false,
);
final _hexPair = RegExp(r'^[0-9a-fA-F]{2}$');
final _label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
final _numericHost = RegExp(
  r'^(?:0[xX][a-fA-F0-9]+|\d+)(?:\.(?:0[xX][a-fA-F0-9]+|\d+))*$',
);
