import 'dart:io';

/// Parse the original text before Uri can normalize away a dot segment,
/// backslash, empty userinfo or a query. A QR must contain its own scheme.
Uri? installationAddress(String input, {required bool scanned}) {
  final text = scanned ? input : input.trim();
  if (text.isEmpty || text.length > 1024) return null;
  final raw = scanned || text.contains('://') ? text : 'https://$text';
  // Decode percent escapes once, including paths with a mix of typed
  // Unicode and escaped octets. QR input stays on the narrower grammar.
  final address = scanned
      ? raw
      : raw.replaceAllMapped(_nonAscii, (m) => Uri.encodeComponent(m[0]!));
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
  final uri = Uri.tryParse(
    address.endsWith('/') ? address.substring(0, address.length - 1) : address,
  );
  return uri != null && uri.toString().length <= 1024 ? uri : null;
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
      } on FormatException {
        return false;
      } on ArgumentError {
        return false;
      }
      if (decoded == '.' || decoded == '..' || _unsafeText.hasMatch(decoded)) {
        return false;
      }
    }
  }
  return true;
}

final _scannedAddress = RegExp(
  r'^https://(\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::([0-9]{1,5}))?((?:/[a-z0-9_.~-]+)*/?)$',
  caseSensitive: false,
);
final _manualAddress = RegExp(
  r"^https://(\[[0-9a-f:.]+\]|[a-z0-9_.-]+)(?::([0-9]{1,5}))?((?:/[a-z0-9_.~!$&'()*+,;=:@%-]+)*/?)$",
  caseSensitive: false,
);
final _nonAscii = RegExp(r'[^\x00-\x7f]+');
final _unsafeText = RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true);
final _hexPair = RegExp(r'^[0-9a-fA-F]{2}$');
final _label = RegExp(r'^[a-zA-Z0-9_](?:[a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?$');
final _numericHost = RegExp(
  r'^(?:0[xX][a-fA-F0-9]+|\d+)(?:\.(?:0[xX][a-fA-F0-9]+|\d+))*$',
);
