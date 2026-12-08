import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:anyware/core/constants.dart';
import 'package:anyware/core/tls/tls_identity.dart';
import 'package:anyware/core/tv_detector.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/discovery/presentation/providers.dart';
import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/data/kanal_platform.dart';
import 'package:anyware/features/pairing/presentation/providers.dart';
import 'package:anyware/features/settings/data/settings_repository.dart';
import 'package:anyware/features/settings/presentation/providers.dart';
import 'package:anyware/i18n/app_localizations.dart';

/// The channel runs on phones: Android (not TV) and iOS.
bool get kanalSupported => (Platform.isAndroid && !TvDetector.isTVCached) || Platform.isIOS;

/// The channels to the paired LifeOS computers (lib/features/kanal).
final kanalHubProvider = ChangeNotifierProvider<KanalHub>((ref) {
  final hub = KanalHub(
    trust: ref.read(trustStoreProvider),
    platform: KanalPlatform.forHost(),
    clipboard: SystemKanalClipboard(),
    battery: PlusBatterySource(),
    store: KanalStore(ref.read(sharedPreferencesProvider)),
    text: (key) => AppLocalizations.get(key, ref.read(settingsProvider).locale),
    appVersion: AppConstants.appVersion,
    platformName: Platform.isIOS ? 'ios' : 'android',
  );
  if (kanalSupported) {
    unawaited(ref.read(localDeviceProvider.future).then((me) {
      // localDeviceProvider loads this phone's certificate first
      hub.begin(me.id, fingerprint: TlsIdentity.current?.fingerprint);
      ref.listen<AsyncValue<List<Device>>>(devicesProvider, (_, next) {
        hub.onDevices(next.valueOrNull ?? const []);
      }, fireImmediately: true);
    }).catchError((Object _) {}));
  }
  return hub;
});

/// The app came to the foreground (lib/app.dart).
void kanalResumed(WidgetRef ref) {
  if (!kanalSupported) return;
  ref.read(kanalHubProvider).resumed();
}
