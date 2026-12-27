import 'package:flutter/foundation.dart';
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

  group('Privacy policy & attributions UI', () {
    testWidgets(
      'SettingsScreen and ConnectScreen open https://serviceradar.cloud/privacy externally and fall back to dialog when unavailable',
      (tester) async {
        var privacyLaunches = 0;
        var allowExternalOpen = true;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(platformLinksChannel, (call) async {
              if (call.method == 'openPrivacyPolicy') {
                expect(call.arguments, isNull);
                privacyLaunches++;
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
        expect(privacyLaunches, 1);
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
        expect(privacyLaunches, 3);
      },
    );

    testWidgets(
      'Package licenses button opens the license inspection screen and back returns to Settings',
      (tester) async {
        const syntheticPackage = 'synthetic_example_pkg';
        const syntheticLicenseText =
            'Synthetic license text for example.com test fixture.';
        LicenseRegistry.addLicense(
          () => Stream<LicenseEntry>.value(
            const LicenseEntryWithLineBreaks(<String>[
              syntheticPackage,
            ], syntheticLicenseText),
          ),
        );
        addTearDown(LicenseRegistry.reset);

        await _pumpScreen(
          tester,
          const SettingsScreen(),
          platform: TargetPlatform.android,
        );

        final licensesRow = find.byKey(
          const ValueKey<String>('settings_licenses_row'),
        );
        await tester.ensureVisible(licensesRow);
        await tester.tap(licensesRow);
        await tester.pumpAndSettle();
        expect(find.text('Licenses & Attributions'), findsOneWidget);

        await tester.tap(find.text('Package licenses'));
        await tester.pumpAndSettle();

        expect(find.byType(LicensePage), findsOneWidget);
        // The attribution dialog is dismissed before navigating.
        expect(find.text('Licenses & Attributions'), findsNothing);
        expect(find.text('ServiceRadar'), findsWidgets);
        expect(find.text(syntheticPackage), findsOneWidget);

        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(find.byType(LicensePage), findsNothing);
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(licensesRow, findsOneWidget);
      },
    );

    for (final failure in <String, Object? Function()>{
      'returns false': () => false,
      'throws PlatformException': () =>
          throw PlatformException(code: 'no_browser'),
    }.entries) {
      testWidgets(
        'ConnectScreen privacy link shows the privacy URL dialog when the launcher ${failure.key}',
        (tester) async {
          var privacyLaunches = 0;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platformLinksChannel, (call) async {
                if (call.method == 'openPrivacyPolicy') {
                  privacyLaunches++;
                  return failure.value();
                }
                return null;
              });
          addTearDown(() {
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(platformLinksChannel, null);
          });

          await _pumpScreen(
            tester,
            const ConnectScreen(),
            platform: TargetPlatform.android,
          );

          final connectPrivacy = find.byKey(
            const ValueKey<String>('connect_privacy_button'),
          );
          await tester.ensureVisible(connectPrivacy);
          await tester.tap(connectPrivacy);
          await tester.pumpAndSettle();

          expect(privacyLaunches, 1);
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(find.text('Privacy Policy'), findsOneWidget);
          expect(
            find.byWidgetPredicate(
              (w) => w is SelectableText && w.data == _requiredPrivacyUrl,
            ),
            findsOneWidget,
          );

          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          expect(find.byType(ConnectScreen), findsOneWidget);
        },
      );
    }
  });
}

Future<void> _pumpScreen(
  WidgetTester tester,
  Widget home, {
  required TargetPlatform platform,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        secureKeyValueStoreProvider.overrideWithValue(InMemoryKeyValueStore()),
        mobileHttpClientProvider.overrideWithValue(_NoopHttpClient()),
        deviceAuthProvider.overrideWithValue(const _AllowDeviceAuth()),
      ],
      child: MaterialApp(
        theme: buildShiftTheme(Brightness.light, platform),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
}
