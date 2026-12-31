import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/auth/connect_screen.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

class _RecordingClient implements MobileHttpClient {
  final requested = <Uri>[];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requested.add(request.uri);
    return MobileHttpResponse(
      statusCode: 200,
      headers: const {'content-type': 'application/json'},
      bodyBytes: utf8.encode('{}'),
    );
  }

  @override
  void close() {}
}

void main() {
  test(
    'only a single explicit HTTPS installation can fill Connect from QR',
    () {
      Uri? scan(String value) =>
          ServiceRadarApi.normalizeServerAddress(value, scanned: true);
      for (final (input, expected) in [
        ('HTTPS://Desk.Example.COM:443/', 'https://desk.example.com'),
        (
          'https://server:8443/north/rack_2/',
          'https://server:8443/north/rack_2',
        ),
        ('https://192.0.2.10:9443', 'https://192.0.2.10:9443'),
        ('https://[2001:db8::4]/ops', 'https://[2001:db8::4]/ops'),
      ]) {
        expect(scan(input).toString(), expected);
        expect(ServiceRadarApi.normalizeServerAddress(expected), scan(input));
      }
      expect(scan('desk.example.com'), isNull);
      expect(
        ServiceRadarApi.normalizeServerAddress('desk.example.com')?.host,
        'desk.example.com',
      );
      for (final (input, expected) in [
        (
          'https://desk.example.com:8443/ops+west/',
          'https://desk.example.com:8443/ops+west',
        ),
        ('desk.example.com/ops+west', 'https://desk.example.com/ops+west'),
        (
          'https://desk.example.com/ops%20west',
          'https://desk.example.com/ops%20west',
        ),
      ]) {
        expect(
          ServiceRadarApi.normalizeServerAddress(input).toString(),
          expected,
        );
        expect(scan(input), isNull, reason: input);
      }
      for (final invalidManual in [
        'http://desk.example.com/ops+west',
        'https://user@desk.example.com/ops+west',
        'https://desk.example.com/ops/../west',
        'https://desk.example.com/ops//west',
        'https://desk.example.com/ops%2Fwest',
        'https://desk.example.com/ops%5Cwest',
        'https://desk.example.com/%2e%2e/west',
        'https://desk.example.com/ops%+a',
        'https://desk.example.com/ops%00',
        'https://desk.example.com/ops+west?next=1',
        'https://desk.example.com/ops+west#top',
      ]) {
        expect(
          ServiceRadarApi.normalizeServerAddress(invalidManual),
          isNull,
          reason: invalidManual,
        );
      }
      const root = 'https://desk.example.com';
      for (final invalid in [
        'http://desk.example.com',
        'https://@desk.example.com',
        'https://a:b@desk.example.com',
        'https://one.example.com\\@other.example.com',
        'https://host..example.com',
        'https://-node',
        'https://1.2',
        'https://300.0.0.0',
        'https://0x7f000001',
        'https://[::1',
        '$root:0',
        '$root:65536',
        '$root:',
        ' $root',
        '$root ',
        '$root/ops?login_hint=x',
        '$root?',
        '$root#',
        '$root/../ops',
        '$root/./',
        '$root//two',
        '$root/%2Fops',
        '$root/%25',
        '$root/one%5Ctwo',
        '$root/%2e./one',
        '$root\n$root',
        '$root/white space',
        '$root\u0000',
        '$root\u202e',
        '$root\n',
        '$root/${'x' * 1024}',
      ]) {
        expect(scan(invalid), isNull, reason: invalid);
      }
    },
  );

  test('manual prefixes survive saving and reject incomplete UTF-8', () {
    Uri? parse(String input) => ServiceRadarApi.normalizeServerAddress(input);
    const host = 'desk.example.com/';
    for (final invalid in ['%FF', '%C3', '%E2%82', 'café%2fwest', '..%2F']) {
      expect(parse('$host$invalid'), isNull, reason: invalid);
    }
    for (final input in ['café', 'caf%C3%A9', 'café%20west', '東京']) {
      final address = parse('$host$input');
      expect(address, isNotNull, reason: input);
      expect(parse(address.toString()), address);
      expect(
        ServiceRadarApi.normalizeServerAddress(
          'https://$host$input',
          scanned: true,
        ),
        isNull,
      );
    }
    expect(parse('${host}café'), parse('${host}caf%C3%A9'));
    expect(parse('${host}café%20west')?.path, '/caf%C3%A9%20west');
  });

  test('the saved HTTPS address fits the limit after canonicalization', () {
    Uri? parse(String input) => ServiceRadarApi.normalizeServerAddress(input);
    const host = 'desk.example.com/';
    final max = 1024 - 'https://$host'.length;
    final input = '$host${'a' * max}';
    final saved = parse(input);
    expect(saved.toString(), 'https://$input');
    expect(parse(saved.toString()), saved);
    expect(parse('${input}x'), isNull);
    expect(parse('$host${'a' * (max - 5)}é'), isNull);
  });

  test('discovery rejects a different OAuth contract or ambiguous path', () {
    final valid = jsonDecode(
      File('../../contracts/mobile/discovery.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(DiscoveryInfo.parse(valid), isA<DiscoveryParseSuccess>());
    for (final change in [
      {'client_id': 'another-client'},
      {'scope': 'mobile admin'},
      {'redirect_uri': 'example:/callback'},
      {'authorization_path': '//elsewhere.example.com/authorize'},
      {'token_path': '/%2e%2e/login'},
      {'revocation_path': '/oauth\\revoke'},
    ]) {
      expect(
        DiscoveryInfo.parse({
          ...valid,
          'oauth': {...valid['oauth'] as Map, ...change},
        }),
        isA<DiscoveryParseFailure>(),
        reason: change.toString(),
      );
    }
  });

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

  test('saved addresses format and round-trip including bare IPv6 hosts', () {
    for (final (raw, expectedDisplay, expectedCanonical) in [
      ('https://[2001:db8::4]', '[2001:db8::4]', 'https://[2001:db8::4]'),
      ('https://[2001:db8::4]/', '[2001:db8::4]', 'https://[2001:db8::4]'),
      (
        'https://[2001:db8::4]:8443',
        'https://[2001:db8::4]:8443',
        'https://[2001:db8::4]:8443',
      ),
      (
        'https://[2001:db8::4]/ops',
        'https://[2001:db8::4]/ops',
        'https://[2001:db8::4]/ops',
      ),
      (
        'https://desk.example.com',
        'desk.example.com',
        'https://desk.example.com',
      ),
      ('https://192.0.2.10', '192.0.2.10', 'https://192.0.2.10'),
    ]) {
      final displayed = formatDisplayServerAddress(raw);
      expect(displayed, expectedDisplay, reason: raw);
      expect(
        ServiceRadarApi.normalizeServerAddress(displayed).toString(),
        expectedCanonical,
        reason: raw,
      );
    }
    expect(
      ServiceRadarApi.normalizeServerAddress(
        formatDisplayServerAddress('https://user@desk.example.com'),
      ),
      isNull,
    );
  });

  testWidgets('Connect submits a saved IPv6 installation', (tester) async {
    final store = InstallationStore(InMemoryKeyValueStore());
    await store.upsertInstallation(serverAddress: 'https://desk.example.com');
    final ipv6 = await store.upsertInstallation(
      serverAddress: 'https://[2001:db8::4]',
    );
    await store.recordLastUser(ipv6.id, email: 'operator@example.com');
    await store.setActiveInstallationId(ipv6.id);

    final client = _RecordingClient();
    final container = ProviderContainer(
      overrides: [
        installationStoreProvider.overrideWithValue(store),
        mobileHttpClientProvider.overrideWithValue(client),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
          home: const ConnectScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    TextField field() => tester.widget<TextField>(
      find.byKey(const ValueKey<String>('connect_server_field')),
    );
    expect(field().controller?.text, '[2001:db8::4]');
    expect(find.text('operator@example.com'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);

    await tester.ensureVisible(find.text('desk.example.com'));
    await tester.tap(find.text('desk.example.com'));
    await tester.pumpAndSettle();
    expect(field().controller?.text, 'desk.example.com');

    await tester.tap(find.widgetWithText(ChoiceChip, '[2001:db8::4]'));
    await tester.pumpAndSettle();
    expect(field().controller?.text, '[2001:db8::4]');
    expect(find.text('Sign in'), findsOneWidget);

    final submit = find.byKey(const ValueKey<String>('connect_submit_button'));
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();

    final expected = Uri.parse(
      'https://[2001:db8::4]/.well-known/serviceradar/mobile',
    );
    expect(client.requested, [expected]);
    expect(find.textContaining('Enter a valid server address'), findsNothing);
  });
}
