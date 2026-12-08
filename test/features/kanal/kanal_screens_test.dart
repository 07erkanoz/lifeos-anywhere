import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/theme.dart';
import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/presentation/kanal_screen.dart';
import 'package:anyware/features/kanal/presentation/providers.dart';
import 'package:anyware/features/kanal/presentation/remote_screen.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';
import 'package:anyware/features/settings/data/settings_repository.dart';
import 'package:anyware/features/settings/domain/settings.dart';

import 'fake_computer.dart';
import 'fakes.dart';

void main() {
  Future<KanalHub> pump(WidgetTester tester, Widget screen, {String? pin}) async {
    final settings = AppSettings.defaults().copyWith(locale: 'tr');
    SharedPreferences.setMockInitialValues({
      'app_settings': jsonEncode(settings.toJson()),
      'kanal_uygulamalar_v1': jsonEncode({'com.whatsapp': 'WhatsApp'}),
      'kanal_esitlenen_v1': ['pc'],
    });
    final prefs = await SharedPreferences.getInstance();
    final trust = TrustStore(prefs);
    if (pin != null) {
      await trust.trust(id: 'pc', name: 'Masaüstü', platform: 'linux', token: trust.newToken(), fingerprint: pin);
    }
    final hub = KanalHub(
      trust: trust,
      platform: FakePlatform()..access = false,
      clipboard: FakeClipboard(),
      battery: FakeBattery(),
      store: KanalStore(prefs),
      text: (k) => k,
      appVersion: '2.1.0',
      platformName: 'android',
    );
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        kanalHubProvider.overrideWith((ref) => hub),
      ],
      child: MaterialApp(theme: AppTheme.light, home: screen),
    ));
    await tester.pumpAndSettle();
    return hub;
  }

  testWidgets('LifeOS bağlantısı: settings, notification access, the per-app list', (tester) async {
    final hub = await pump(tester, const KanalScreen());
    expect(find.text('LifeOS bağlantısı'), findsOneWidget);
    expect(find.textContaining('eşli bir LifeOS bilgisayarı görünmüyor'), findsOneWidget);
    expect(find.text('Pil durumunu paylaş'), findsOneWidget);
    await tester.ensureVisible(find.text('Bildirim erişimini aç'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bildirim erişimini aç'));
    expect((hub.platform as FakePlatform).calls, contains('open'));
    await tester.scrollUntilVisible(find.text('WhatsApp'), 200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('WhatsApp'));
    await tester.pumpAndSettle();
    expect(hub.settings.mutedApps, {'com.whatsapp'});
    expect(tester.takeException(), isNull);
  });

  testWidgets('Bilgisayarı kullan fits a small phone and stays quiet when not connected', (tester) async {
    await pump(tester, const RemoteScreen(computerId: 'pc'));
    expect(find.byType(Touchpad), findsOneWidget);
    expect(find.text('Çalan bir şey yok'), findsOneWidget);
    await tester.tap(find.byType(Touchpad));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mesajlar ve aramalar: each asks for its permission; refused, a way to the settings', (tester) async {
    final hub = await pump(tester, const KanalScreen());
    final platform = hub.platform as FakePlatform..grants.add('sms');
    final list = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(find.text('Mesajlar (SMS)'), 200, scrollable: list);
    await tester.pumpAndSettle();
    expect(find.text('MESAJLAR VE ARAMALAR', skipOffstage: false), findsOneWidget);
    expect(find.text('Rehber'), findsOneWidget);
    await tester.tap(find.text('Mesajlar (SMS)'));
    await tester.pumpAndSettle();
    expect(platform.calls, contains('request sms'));
    expect(hub.telephonyActive('sms'), isTrue);

    await tester.tap(find.text('Aramalar'));
    await tester.pumpAndSettle();
    expect(hub.telephonyActive('arama'), isFalse);
    expect(find.text('İzin verilmedi.'), findsOneWidget);
    await tester.tap(find.text('Ayarlar'));
    await tester.pumpAndSettle();
    expect(platform.calls, contains('appSettings'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('over the internet: "İnternetten bağlı", and without uzakDenetim Bilgisayarı kullan says why', (tester) async {
    final identity = TlsIdentity.generate(commonName: 'lifeos-test');
    final computer = FakeComputer(identity)..helloExtra = {'uzak': true, 'uzakDenetim': false};
    await tester.runAsync(computer.start);
    final hub = await pump(tester, const KanalScreen(), pin: identity.fingerprint);
    // widget tests mock HttpClient; the channel needs a real one
    await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
      hub
        ..begin('telefon-1')
        ..onDevices([
          Device(
            id: 'pc',
            name: 'Masaüstü',
            ip: InternetAddress.loopbackIPv4.address,
            port: computer.port,
            platform: 'linux',
            version: '1.1',
            lastSeen: DateTime.now(),
            capabilities: const ['pairing-token', 'tls', 'kanal'],
          ),
        ]);
      await until(() => hub.computer('pc')?.hello != null);
    }, _RealHttp()));
    await tester.pumpAndSettle();
    expect(find.text('İnternetten bağlı'), findsOneWidget);
    expect(find.textContaining('İnternetten de kullanabilsin'), findsOneWidget);
    final tile = tester.widget<ListTile>(
      find.ancestor(of: find.text('Bilgisayarı kullan'), matching: find.byType(ListTile)),
    );
    expect(tile.enabled, isFalse);
    expect(tester.takeException(), isNull);

    // allowed on the computer: usable
    await tester.runAsync(() async {
      computer.helloExtra = {'uzak': true, 'uzakDenetim': true};
      await computer.socket?.close();
      hub.resumed();
      await until(() => hub.computer('pc')?.hello?.remoteControl ?? false);
    });
    await tester.pumpAndSettle();
    expect(find.text('Dokunmatik yüzey, klavye ve medya tuşları'), findsOneWidget);
    // the channel ends here, outside the test's fake clock
    await tester.runAsync(() async {
      await hub.trust.remove('pc');
      await computer.stop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
  });
}

/// Real HTTP (the binding's default mocks every request).
class _RealHttp extends HttpOverrides {}
