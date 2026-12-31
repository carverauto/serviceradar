import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/auth/connect_screen.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'qr_fixtures.dart';

const _base = 'https://camera.example.com:9443/install';
const _other = 'https://other.example.com';
const _field = ValueKey('connect_server_field');

class _Camera extends CameraPlatform {
  late StreamController<CameraImageData> frames;
  late final errors = StreamController<CameraErrorEvent>.broadcast();
  String? failure;
  int opens = 0;
  int closes = 0;

  @override
  Future<List<CameraDescription>> availableCameras() async => [
    const CameraDescription(
      name: 'synthetic',
      lensDirection: CameraLensDirection.back,
      sensorOrientation: 0,
    ),
  ];

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings settings,
  ) async {
    opens++;
    if (failure case final code?) throw CameraException(code, null);
    expect(settings.enableAudio, false);
    return opens;
  }

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int id) => Stream.value(
    CameraInitializedEvent(
      id,
      480,
      640,
      ExposureMode.auto,
      false,
      FocusMode.auto,
      false,
    ),
  );

  @override
  Stream<CameraErrorEvent> onCameraError(int id) => errors.stream;
  @override
  Future<void> initializeCamera(
    int id, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    expect(imageFormatGroup, ImageFormatGroup.yuv420);
  }

  @override
  Widget buildPreview(int id) => const SizedBox.expand();

  @override
  bool supportsImageStreaming() => true;
  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int id, {
    CameraImageStreamOptions? options,
  }) {
    frames = StreamController<CameraImageData>(
      sync: true,
      onCancel: () async {},
    );
    return frames.stream;
  }

  @override
  Future<void> dispose(int id) async {
    closes++;
  }

  void show(String payload, {String? alongside}) {
    final codes = [
      for (final text in [payload, ?alongside]) qrFixtures[text]!,
    ];
    // Match the Settings canvas for one code. The two-code scene is synthetic.
    final modules = codes.first.length + 8;
    final side = alongside == null ? (320 ~/ modules) * modules : 260;
    final width = codes.length * side;
    final stride = width + 8;
    final bytes = Uint8List(stride * side)..fillRange(0, stride * side, 255);
    for (int index = 0; index < codes.length; index++) {
      final matrix = codes[index];
      final n = matrix.length;
      final scale = side ~/ (n + 8);
      final pad = (side - n * scale) ~/ 2;
      final left = index * side + pad;
      for (int my = 0; my < n; my++) {
        for (int mx = 0; mx < n; mx++) {
          if (matrix[my].codeUnitAt(mx) != 0x23) continue;
          for (int dy = 0; dy < scale; dy++) {
            final rowOffset =
                (pad + my * scale + dy) * stride + left + mx * scale;
            bytes.fillRange(rowOffset, rowOffset + scale, 0);
          }
        }
      }
    }
    frames.add(
      CameraImageData(
        format: const CameraImageFormat(ImageFormatGroup.yuv420, raw: 35),
        width: width,
        height: side,
        planes: [
          CameraImagePlane(bytes: bytes, bytesPerRow: stride, bytesPerPixel: 1),
        ],
      ),
    );
  }
}

class _Browser implements OAuthBrowserLauncher {
  final visits = <Uri>[];
  String outcome = 'approve';
  @override
  Future<BrowserAuthResult> authorize(Uri uri) async {
    visits.add(uri);
    return switch (outcome) {
      'cancel' => const BrowserAuthClosed(),
      'refuse' => const BrowserAuthRefused(),
      _ => BrowserAuthApproved(
        code: 'synthetic-code',
        state: outcome == 'mismatch'
            ? 'unrelated'
            : uri.queryParameters['state']!,
      ),
    };
  }
}

class _Network implements MobileHttpClient {
  final sent = <MobileHttpRequest>[];
  final discovery = File('../../contracts/mobile/discovery.json')
      .readAsBytesSync();
  bool failExchange = false;
  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    sent.add(request);
    if (request.uri.path.endsWith('/.well-known/serviceradar/mobile')) {
      return MobileHttpResponse(
        statusCode: 200,
        headers: const {},
        bodyBytes: discovery,
      );
    }
    if (request.uri.path.endsWith('/oauth/token')) {
      return MobileHttpResponse(
        statusCode: failExchange ? 401 : 200,
        headers: const {},
        bodyBytes: utf8.encode(
          '{"access_token":"synthetic-access","refresh_token":"synthetic-refresh","expires_in":3600}',
        ),
      );
    }
    return MobileHttpResponse(
      statusCode: 404,
      headers: const {},
      bodyBytes: Uint8List(0),
    );
  }

  @override
  void close() {}
}

Future<void> _tap(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

String _address(WidgetTester tester) =>
    tester.widget<TextField>(find.byKey(_field)).controller!.text;

void main() {
  late _Camera camera;
  late _Browser browser;
  late _Network network;
  late InstallationStore store;
  late ProviderContainer container;
  var signedIn = false;

  setUp(() {
    signedIn = false;
    final previous = CameraPlatform.instance;
    camera = _Camera();
    CameraPlatform.instance = camera;
    browser = _Browser();
    network = _Network();
    store = InstallationStore(InMemoryKeyValueStore());
    container = ProviderContainer(
      overrides: [
        installationStoreProvider.overrideWithValue(store),
        mobileHttpClientProvider.overrideWithValue(network),
        oauthBrowserLauncherProvider.overrideWithValue(browser),
      ],
    );
    addTearDown(() {
      CameraPlatform.instance = previous;
      container.dispose();
    });
  });

  Future<void> open(WidgetTester tester, TargetPlatform platform) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildShiftTheme(Brightness.light, platform),
          home: ConnectScreen(
            isAddingServer: true,
            onSignedIn: () {
              signedIn = true;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(camera.opens, 0);
    await _tap(tester, 'Scan a code');
  }

  Future<void> scan(
    WidgetTester tester,
    String code, {
    String? alongside,
  }) async {
    expect(camera.frames.hasListener, isTrue);
    camera.show(code, alongside: alongside);
    for (var tries = 0; tries < 100 && camera.frames.hasListener; tries++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(camera.frames.hasListener, isFalse);
    expect(camera.closes, camera.opens);
    expect(network.sent, isEmpty);
    expect(browser.visits, isEmpty);
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      '$platform scans locally, waits for edits, then signs in to that prefix',
      (tester) async {
        await open(tester, platform);
        await scan(tester, _base);
        expect(_address(tester), _base);
        expect(await store.loadInstallations(), isEmpty);
        const edited = 'https://192.0.2.20:9443/ops';
        await tester.enterText(find.byKey(_field), edited);
        await _tap(tester, 'Connect');
        expect(signedIn, isTrue);
        expect(network.sent.map((req) => req.uri.toString()), [
          '$edited/.well-known/serviceradar/mobile',
          '$edited/oauth/token',
        ]);
        final auth = browser.visits.single;
        expect(
          auth.replace(query: '').toString().split('?').first,
          '$edited/oauth/authorize',
        );
        expect(
          auth.queryParameters,
          containsPair('code_challenge_method', 'S256'),
        );
        expect(
          auth.queryParameters,
          containsPair(
            'redirect_uri',
            'com.serviceradar.mobile:/oauth/callback',
          ),
        );
        expect(
          auth.queryParameters,
          containsPair('client_id', 'serviceradar-mobile'),
        );
        expect(auth.queryParameters, containsPair('scope', 'mobile'));
        final stored = (await store.loadInstallations()).single;
        expect(stored.serverAddress, edited);
        expect(auth.queryParameters['installation_id'], stored.id);
        expect(
          (await store.loadTokens(stored.id))?.accessToken,
          'synthetic-access',
        );
      },
    );

    for (final locale in const [Locale('es', 'ES'), Locale('fr')]) {
      final spanish = locale.languageCode == 'es';
      final ios = platform == TargetPlatform.iOS;
      final settings = switch ((spanish, ios)) {
        (true, true) => 'Ajustes > Apps > ServiceRadar > Cámara',
        (true, false) =>
          'Ajustes > Aplicaciones > ServiceRadar > Permisos > Cámara',
        (false, true) => 'Settings > Apps > ServiceRadar > Camera',
        (false, false) =>
          'Settings > Apps > ServiceRadar > Permissions > Camera',
      };
      for (final denied in [true, false]) {
        final failure = denied
            ? (ios ? 'CameraAccessDeniedWithoutPrompt' : 'CameraAccessDenied')
            : 'CameraUnavailable';
        testWidgets('$platform $locale $failure keeps manual entry available', (
          tester,
        ) async {
          final dispatcher = tester.binding.platformDispatcher;
          addTearDown(dispatcher.clearLocalesTestValue);
          dispatcher.localesTestValue = [locale];
          camera.failure = failure;
          await open(tester, platform);
          final status = switch ((spanish, denied)) {
            (true, true) => 'acceso a la cámara está desactivado',
            (true, false) => 'cámara no está disponible',
            (false, true) => 'Camera access is off',
            (false, false) => 'camera is unavailable',
          };
          expect(find.textContaining(status), findsOneWidget);
          expect(find.textContaining(settings), findsOneWidget);
          expect(
            find.textContaining(spanish ? 'manualmente' : 'manually'),
            findsOneWidget,
          );
          await tester.enterText(find.byKey(_field), _other);
          expect(_address(tester), _other);
          expect(await store.loadInstallations(), isEmpty);
          expect(network.sent, isEmpty);
          expect(browser.visits, isEmpty);
        });
      }
    }
  }

  testWidgets('iOS restrictions only offer manual entry', (tester) async {
    camera.failure = 'CameraAccessRestricted';
    await open(tester, TargetPlatform.iOS);
    expect(find.textContaining('Camera access is restricted'), findsOneWidget);
    expect(find.textContaining('Settings >'), findsNothing);
    await tester.enterText(find.byKey(_field), _other);
    expect(_address(tester), _other);
    expect(network.sent, isEmpty);
  });

  testWidgets(
    'rejects a QR containing account data without replacing typed input',
    (tester) async {
      await open(tester, TargetPlatform.iOS);
      await _tap(tester, 'Cancel');
      expect(camera.frames.hasListener, isFalse);
      expect(camera.closes, camera.opens);
      await tester.enterText(find.byKey(_field), _other);
      await _tap(tester, 'Scan a code');
      await scan(tester, '$_base?account=synthetic');
      expect(find.textContaining('Scan one HTTPS'), findsOneWidget);
      expect(_address(tester), _other);
    },
  );

  testWidgets(
    'two installation codes in one frame cannot choose a destination',
    (tester) async {
      await open(tester, TargetPlatform.android);
      await scan(tester, _base, alongside: _other);
      expect(find.textContaining('Scan one HTTPS'), findsOneWidget);
      expect(_address(tester), isEmpty);
      expect(await store.loadInstallations(), isEmpty);
    },
  );

  for (final event in ['lock', 'background']) {
    testWidgets('$event stops capture and discards any pending result', (
      tester,
    ) async {
      await open(tester, TargetPlatform.android);
      camera.show(_base);
      if (event == 'lock') {
        container.read(appLockStateProvider.notifier).lock();
      } else {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await tester.pumpAndSettle();
      expect(camera.frames.hasListener, isFalse);
      expect(camera.closes, camera.opens);
      expect(_address(tester), isEmpty);
      expect(network.sent, isEmpty);
      expect(await store.loadInstallations(), isEmpty);
    });
  }

  for (final alreadySaved in [false, true]) {
    testWidgets(
      'interrupted authorization leaves saved state untouched (known: $alreadySaved)',
      (tester) async {
        if (alreadySaved) {
          final existing = await store.upsertInstallation(serverAddress: _base);
          await store.recordLastUser(
            existing.id,
            email: 'operator@example.com',
          );
        }
        final other = await store.upsertInstallation(serverAddress: _other);
        final before = await store.loadInstallations();
        await open(tester, TargetPlatform.iOS);
        await scan(tester, _base);
        if (alreadySaved) {
          expect(find.textContaining('operator@example.com'), findsOneWidget);
          await _tap(tester, 'Switch account');
        }
        for (final result in ['cancel', 'refuse', 'mismatch', 'exchange']) {
          browser.outcome = result;
          network.failExchange = result == 'exchange';
          await _tap(tester, alreadySaved ? 'Sign in' : 'Connect');
          expect(
            browser.visits.last.queryParameters.containsKey('login_hint'),
            isFalse,
          );
          expect(signedIn, isFalse);
          expect(
            (await store.loadInstallations()).map((r) => r.id),
            before.map((r) => r.id),
          );
          expect(await store.loadActiveInstallationId(), other.id);
          expect(_address(tester), _base);
        }
        expect(network.sent.where((r) => r.method == 'POST'), hasLength(1));
        expect(
          browser.visits.map((u) => u.queryParameters['state']).toSet(),
          hasLength(4),
        );
        if (alreadySaved) {
          network.failExchange = false;
          await _tap(tester, 'Sign in');
          expect(
            (await store.loadInstallations()).map((r) => r.id),
            before.map((r) => r.id),
          );
          expect(await store.loadActiveInstallationId(), before.first.id);
        }
      },
    );
  }
}
