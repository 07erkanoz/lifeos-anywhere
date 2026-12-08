import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:anyware/core/theme.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/presentation/kanal_screen.dart';
import 'package:anyware/features/kanal/presentation/providers.dart';
import 'package:anyware/features/kanal/presentation/remote_screen.dart';
import 'package:anyware/features/pairing/data/trust_store.dart';
import 'package:anyware/features/settings/data/settings_repository.dart';
import 'package:anyware/features/settings/domain/settings.dart';

import 'fakes.dart';

void main() {
  Future<KanalHub> pump(WidgetTester tester, Widget screen) async {
    final settings = AppSettings.defaults().copyWith(locale: 'tr');
    SharedPreferences.setMockInitialValues({
      'app_settings': jsonEncode(settings.toJson()),
      'kanal_uygulamalar_v1': jsonEncode({'com.whatsapp': 'WhatsApp'}),
    });
    final prefs = await SharedPreferences.getInstance();
    final hub = KanalHub(
      trust: TrustStore(prefs),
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
    await tester.ensureVisible(find.text('WhatsApp'));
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
}
