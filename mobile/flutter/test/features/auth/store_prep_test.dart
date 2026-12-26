import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/auth/connect_screen.dart';
import 'package:serviceradar_mobile/features/auth/settings_screen.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

class _NoopHttpClient implements MobileHttpClient {
  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async =>
      MobileHttpResponse(
        statusCode: 404,
        headers: const {},
        bodyBytes: Uint8List(0),
      );

  @override
  void close() {}
}

class _AllowDeviceAuth implements DeviceAuthProvider {
  const _AllowDeviceAuth();

  @override
  Future<bool> authenticate({required String reason}) async => true;
}

const String _requiredPrivacyUrl = 'https://serviceradar.cloud/privacy';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('openExternalHttpsUrl', () {
    test(
      'accepts HTTPS URLs with a host and invokes platform channel',
      () async {
        final calls = <MethodCall>[];
        var channelResult = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, (call) async {
              calls.add(call);
              return channelResult;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platformLinksChannel, null);
        });

        expect(
          await openExternalHttpsUrl(Uri.parse(serviceRadarPrivacyPolicyUrl)),
          isTrue,
        );
        expect(calls, hasLength(1));
        expect(calls.single.method, 'openExternalUrl');
        expect(
          (calls.single.arguments as Map)['url'],
          serviceRadarPrivacyPolicyUrl,
        );

        channelResult = false;
        expect(
          await openExternalHttpsUrl(Uri.parse(serviceRadarPrivacyPolicyUrl)),
          isFalse,
        );
      },
    );

    test(
      'rejects non-HTTPS or hostless URIs before touching platform channel',
      () async {
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, (call) async {
              calls.add(call);
              return true;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platformLinksChannel, null);
        });

        for (final rejected in <Uri>[
          Uri.parse('http://serviceradar.cloud/privacy'),
          Uri.parse('https://'),
          Uri.parse('javascript:alert(1)'),
          Uri.parse('file:///etc/passwd'),
        ]) {
          expect(await openExternalHttpsUrl(rejected), isFalse);
        }
        expect(calls, isEmpty);
      },
    );

    test(
      'returns false on MissingPluginException and PlatformException',
      () async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, null);
        expect(
          await openExternalHttpsUrl(Uri.parse(serviceRadarPrivacyPolicyUrl)),
          isFalse,
        );

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, (call) async {
              throw PlatformException(code: 'unavailable');
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platformLinksChannel, null);
        });
        expect(
          await openExternalHttpsUrl(Uri.parse(serviceRadarPrivacyPolicyUrl)),
          isFalse,
        );
      },
    );
  });

  group('Privacy policy & attributions UI', () {
    testWidgets(
      'SettingsScreen and ConnectScreen open https://serviceradar.cloud/privacy externally and fall back to dialog when unavailable',
      (tester) async {
        final openedUrls = <String>[];
        var allowExternalOpen = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, (call) async {
              if (call.method == 'openExternalUrl') {
                final args = call.arguments as Map<Object?, Object?>;
                openedUrls.add(args['url']! as String);
                return allowExternalOpen;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platformLinksChannel, null);
        });

        final kv = InMemoryKeyValueStore();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              secureKeyValueStoreProvider.overrideWithValue(kv),
              mobileHttpClientProvider.overrideWithValue(_NoopHttpClient()),
              deviceAuthProvider.overrideWithValue(const _AllowDeviceAuth()),
            ],
            child: MaterialApp(
              theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
              home: const SettingsScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final privacyRow = find.byKey(
          const ValueKey<String>('settings_privacy_row'),
        );
        await tester.ensureVisible(privacyRow);
        await tester.tap(privacyRow);
        await tester.pumpAndSettle();
        expect(openedUrls, [_requiredPrivacyUrl]);
        expect(find.text('Privacy Policy'), findsNothing);

        // When external browser launch fails, fallback dialog displays the URL.
        allowExternalOpen = false;
        await tester.tap(privacyRow);
        await tester.pumpAndSettle();
        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == _requiredPrivacyUrl,
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();

        // Licenses & attributions row lists bundled asset licenses.
        final licensesRow = find.byKey(
          const ValueKey<String>('settings_licenses_row'),
        );
        await tester.ensureVisible(licensesRow);
        await tester.tap(licensesRow);
        await tester.pumpAndSettle();
        expect(find.text('Licenses & Attributions'), findsOneWidget);
        expect(find.textContaining('Phosphor Icons'), findsOneWidget);
        expect(find.textContaining('Roboto Typography'), findsOneWidget);
        expect(
          find.text('• Natural Earth 1:110m map outlines — Public Domain'),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();

        // Pre-login ConnectScreen also provides a privacy policy link.
        allowExternalOpen = true;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              secureKeyValueStoreProvider.overrideWithValue(kv),
              mobileHttpClientProvider.overrideWithValue(_NoopHttpClient()),
              deviceAuthProvider.overrideWithValue(const _AllowDeviceAuth()),
            ],
            child: MaterialApp(
              theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
              home: const ConnectScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final connectPrivacy = find.byKey(
          const ValueKey<String>('connect_privacy_button'),
        );
        await tester.ensureVisible(connectPrivacy);
        await tester.tap(connectPrivacy);
        await tester.pumpAndSettle();
        expect(openedUrls, [
          _requiredPrivacyUrl,
          _requiredPrivacyUrl,
          _requiredPrivacyUrl,
        ]);
      },
    );
  });
}
