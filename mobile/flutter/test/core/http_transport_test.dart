import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:serviceradar_mobile/core/core.dart';

// Keep real loopback requests separate from testWidgets, whose binding
// replaces the HTTP client for the entire test file.
void main() {
  test(
    'API and discovery do not follow redirects from the confirmed installation',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final client = createPlatformHttpClient();
      addTearDown(client.close);
      final seen = <String>[];
      server.listen((request) async {
        seen.add(request.uri.path);
        if (request.uri.path == '/setup') {
          request.response.statusCode = HttpStatus.temporaryRedirect;
          request.response.headers.set(
            HttpHeaders.locationHeader,
            '/unexpected',
          );
        }
        await request.response.close();
      });
      final response = await client.send(
        MobileHttpRequest(
          method: 'GET',
          uri: Uri(
            scheme: 'http',
            host: server.address.address,
            port: server.port,
            path: '/setup',
          ),
        ),
      );
      expect(seen, ['/setup']);
      expect(response.statusCode, HttpStatus.temporaryRedirect);
    },
  );
}
