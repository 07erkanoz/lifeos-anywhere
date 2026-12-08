import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/kanal/presentation/providers.dart';
import 'package:anyware/features/kanal/presentation/remote_screen.dart';
import 'package:anyware/features/settings/presentation/providers.dart';
import 'package:anyware/i18n/app_localizations.dart';
import 'package:anyware/ui/ui_kit.dart';

/// Settings → LifeOS bağlantısı (Android and iOS): the channel to each paired
/// LifeOS computer, what goes over it, and "Bilgisayarı kullan".
class KanalScreen extends ConsumerStatefulWidget {
  const KanalScreen({super.key});

  @override
  ConsumerState<KanalScreen> createState() => _KanalScreenState();
}

class _KanalScreenState extends ConsumerState<KanalScreen> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final hub = ref.read(kanalHubProvider);
    hub.refreshAccess();
    if (hub.platform.telephonyFeatures.isNotEmpty) hub.refreshTelephony();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // back from the system's notification access (or app) settings
    if (state == AppLifecycleState.resumed) {
      final hub = ref.read(kanalHubProvider);
      hub.refreshAccess();
      if (hub.platform.telephonyFeatures.isNotEmpty) hub.refreshTelephony();
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = ref.watch(settingsProvider).locale;
    final hub = ref.watch(kanalHubProvider);
    final ui = Ui.of(context);
    final s = hub.settings;
    final computers = hub.computers;
    String t(String key, [Map<String, String>? args]) =>
        args == null ? AppLocalizations.get(key, locale) : AppLocalizations.format(key, locale, args);
    Divider line() => Divider(height: 1, thickness: 1, color: ui.border);
    const titleStyle = TextStyle(fontSize: 14, fontWeight: FontWeight.w500);
    final subStyle = TextStyle(fontSize: 12, color: ui.muted);

    Widget toggle({
      required IconData icon,
      required String title,
      String? subtitle,
      required bool value,
      required ValueChanged<bool>? onChanged,
    }) =>
        SwitchListTile(
          secondary: Icon(icon, color: ui.accentText),
          title: Text(title, style: titleStyle),
          subtitle: subtitle == null ? null : Text(subtitle, style: subStyle),
          value: value,
          onChanged: onChanged,
        );

    String stateText(KanalComputer c) => switch (c.state) {
          KanalState.bagli when c.remote => t('kanalStateRemote'),
          KanalState.bagli => t('kanalStateConnected'),
          KanalState.baglaniyor => t('kanalStateConnecting'),
          KanalState.kapali => t('kanalStateClosed'),
        };
    Color stateColor(KanalState state) => switch (state) {
          KanalState.bagli => const Color(0xFF16A34A),
          KanalState.baglaniyor => ui.warning,
          KanalState.kapali => ui.muted,
        };

    final computerRows = <Widget>[];
    for (final c in computers) {
      if (computerRows.isNotEmpty) computerRows.add(line());
      computerRows.add(ListTile(
        leading: const DeviceAvatar(platform: 'linux', size: 36),
        title: Text(c.name, style: titleStyle),
        subtitle: Row(children: [
          Icon(Icons.circle, size: 9, color: stateColor(c.state)),
          const SizedBox(width: 6),
          if (c.connected && c.remote) ...[
            Icon(Icons.public_rounded, size: 13, color: ui.muted),
            const SizedBox(width: 4),
          ],
          Flexible(child: Text(stateText(c), style: subStyle, overflow: TextOverflow.ellipsis)),
        ]),
        trailing: c.canUse ? Icon(Icons.chevron_right_rounded, color: ui.muted) : null,
        onTap: c.canUse ? () => _openRemote(context, c.id) : null,
      ));
      // the clipboard goes to every computer; the rest only to the ones chosen here
      computerRows.add(SwitchListTile(
        key: ValueKey('kanal-esitle-${c.id}'),
        contentPadding: const EdgeInsetsDirectional.only(start: 68, end: 16),
        title: Text(t('kanalSync'), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
        subtitle: Text(t('kanalSyncDesc'), style: subStyle),
        value: c.synced,
        onChanged: (on) => hub.setSynced(c.id, on),
      ));
      if (Platform.isAndroid && c.synced && c.connected && c.bluetoothBonded == false) {
        computerRows.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.bluetooth_rounded),
              label: Text(t('kanalBluetoothPair')),
              onPressed: () => _pairBluetooth(context, hub, c, t),
            ),
          ),
        ));
      }
    }
    if (computers.isEmpty) {
      computerRows.add(Padding(
        padding: const EdgeInsets.all(16),
        child: Text(t('kanalNoComputers'), style: TextStyle(fontSize: 13, color: ui.muted)),
      ));
    }

    final connected = computers.where((c) => c.connected && c.synced).toList();
    final usable = connected.where((c) => c.canUse).toList();
    final apps = s.knownApps.entries.toList()
      ..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));

    final body = ListView(
      padding: const EdgeInsets.only(bottom: 32),
      children: [
        PageHeader(
          title: t('kanalTitle'),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ),
        SectionHeader(t('kanalComputers')),
        Panel(children: computerRows),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: Text(t('kanalSyncNote'), style: subStyle),
        ),

        if (connected.isNotEmpty) ...[
          const SizedBox(height: 12),
          Panel(children: [
            if (usable.isEmpty)
              // over the internet only where the computer allows it
              ListTile(
                enabled: false,
                leading: Icon(Icons.touch_app_outlined, color: ui.muted),
                title: Text(t('kanalUseComputer'), style: titleStyle),
                subtitle: Text(t('kanalRemoteNoControl'), style: subStyle),
              )
            else
              ListTile(
                leading: Icon(Icons.touch_app_outlined, color: ui.accentText),
                title: Text(t('kanalUseComputer'), style: titleStyle),
                subtitle: Text(t('kanalUseComputerDesc'), style: subStyle),
                trailing: Icon(Icons.chevron_right_rounded, color: ui.muted),
                onTap: () => usable.length == 1
                    ? _openRemote(context, usable.first.id)
                    : _pickComputer(context, usable, t),
              ),
          ]),
        ],

        SectionHeader(t('kanalShared')),
        Panel(children: [
          toggle(
            icon: Icons.battery_std_rounded,
            title: t('kanalShareBattery'),
            subtitle: t('kanalShareBatteryDesc'),
            value: s.shareBattery,
            onChanged: hub.setShareBattery,
          ),
          if (hub.platform.hasNotifications) ...[
            line(),
            toggle(
              icon: Icons.notifications_outlined,
              title: t('kanalSendNotifications'),
              subtitle: t('kanalSendNotificationsDesc'),
              value: s.sendNotifications,
              onChanged: hub.setSendNotifications,
            ),
            line(),
            ListTile(
              leading: Icon(
                hub.notificationAccess ? Icons.verified_user_outlined : Icons.notifications_off_outlined,
                color: hub.notificationAccess ? ui.accentText : ui.warning,
              ),
              title: Text(t('kanalNotifAccess'), style: titleStyle),
              subtitle: Text(
                hub.notificationAccess ? t('kanalNotifAccessOn') : t('kanalNotifAccessOff'),
                style: subStyle,
              ),
            ),
            if (!hub.notificationAccess)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(56, 0, 16, 12),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FilledButton.tonal(
                    onPressed: hub.openNotificationAccess,
                    child: Text(t('kanalNotifAccessOpen')),
                  ),
                ),
              ),
          ],
        ]),

        if (hub.platform.telephonyFeatures.isNotEmpty) ...[
          SectionHeader(t('kanalPhoneSection')),
          Panel(children: [
            for (final (i, (feature, icon, title, desc)) in [
              (TelFeature.sms, Icons.sms_outlined, 'kanalSms', 'kanalSmsDesc'),
              (TelFeature.arama, Icons.call_outlined, 'kanalCalls', 'kanalCallsDesc'),
              (TelFeature.rehber, Icons.contacts_outlined, 'kanalContacts', 'kanalContactsDesc'),
            ].indexed)
              if (hub.platform.telephonyFeatures.contains(feature)) ...[
                if (i > 0) line(),
                toggle(
                  icon: icon,
                  title: t(title),
                  subtitle: t(desc),
                  value: hub.telephonyActive(feature),
                  onChanged: (on) => _setTelephony(context, hub, feature, on, t),
                ),
              ],
          ]),
        ],

        if (hub.platform.hasNotifications && s.sendNotifications) ...[
          SectionHeader(t('kanalApps')),
          Panel(children: [
            if (apps.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(t('kanalAppsEmpty'), style: TextStyle(fontSize: 13, color: ui.muted)),
              ),
            for (var i = 0; i < apps.length; i++) ...[
              if (i > 0) line(),
              SwitchListTile(
                title: Text(apps[i].value, style: titleStyle),
                subtitle: Text(apps[i].key, style: subStyle),
                value: !s.mutedApps.contains(apps[i].key),
                onChanged: (on) => hub.setAppMuted(apps[i].key, !on),
              ),
            ],
          ]),
        ],

        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.lock_outline_rounded, size: 16, color: ui.muted),
              const SizedBox(width: 8),
              Expanded(child: Text(t('kanalPrivacy'), style: TextStyle(fontSize: 12, color: ui.muted))),
            ],
          ),
        ),
      ],
    );

    return Scaffold(
      backgroundColor: ui.bg,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: body),
        ),
      ),
    );
  }

  Future<void> _setTelephony(
    BuildContext context,
    KanalHub hub,
    String feature,
    bool on,
    String Function(String key, [Map<String, String>? args]) t,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await hub.setTelephony(feature, on);
    if (ok || !on) return;
    messenger.showSnackBar(SnackBar(
      content: Text(t('kanalPermissionDenied')),
      action: SnackBarAction(label: t('kanalOpenSettings'), onPressed: hub.openAppSettings),
    ));
  }

  void _openRemote(BuildContext context, String id) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RemoteScreen(computerId: id)));
  }

  Future<void> _pickComputer(
    BuildContext context,
    List<KanalComputer> computers,
    String Function(String key, [Map<String, String>? args]) t,
  ) async {
    final chosen = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(t('kanalUseComputer')),
        children: [
          for (final c in computers)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(c.id),
              child: Row(children: [
                const DeviceAvatar(platform: 'linux', size: 32),
                const SizedBox(width: 12),
                Expanded(child: Text(c.name)),
              ]),
            ),
        ],
      ),
    );
    if (chosen != null && context.mounted) _openRemote(context, chosen);
  }

  Future<void> _pairBluetooth(
    BuildContext context,
    KanalHub hub,
    KanalComputer c,
    String Function(String key, [Map<String, String>? args]) t,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await hub.pairBluetooth(c.id);
    messenger.showSnackBar(SnackBar(
      content: Text(ok ? t('kanalBluetoothStarted') : t('kanalBluetoothFailed')),
    ));
    // the bond completes once both sides confirm
    Future<void>.delayed(const Duration(seconds: 30), () => hub.recheckBond(c.id));
  }
}
