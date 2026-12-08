import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:anyware/features/anilar/data/photo_library.dart';
import 'package:anyware/features/anilar/domain/anilar_models.dart';
import 'package:anyware/features/anilar/presentation/providers.dart';
import 'package:anyware/features/discovery/domain/device.dart';
import 'package:anyware/features/discovery/presentation/providers.dart';
import 'package:anyware/features/pairing/presentation/providers.dart';
import 'package:anyware/features/settings/presentation/providers.dart';
import 'package:anyware/i18n/app_localizations.dart';
import 'package:anyware/ui/ui_kit.dart';

/// Settings → Photo backup (Android and iOS): photos and videos go to one
/// paired LifeOS computer on this network, which files them in LifeOS
/// Anılar.
class AnilarScreen extends ConsumerWidget {
  const AnilarScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locale = ref.watch(settingsProvider).locale;
    final status = ref.watch(anilarControllerProvider);
    final controller = ref.read(anilarControllerProvider.notifier);
    final live = ref.watch(devicesProvider).valueOrNull ?? const <Device>[];
    final targets = anilarTargets(live, ref.watch(trustStoreProvider));
    final ui = Ui.of(context);
    final s = status.settings;
    String t(String key, [Map<String, String>? args]) => args == null
        ? AppLocalizations.get(key, locale)
        : AppLocalizations.format(key, locale, args);

    final targetHere = s.targetId != null && targets.any((d) => d.id == s.targetId);
    final targetName = s.targetId == null ? null : (s.targetName.isNotEmpty ? s.targetName : s.targetId!);

    Widget toggle({
      required IconData icon,
      required String title,
      String? subtitle,
      required bool value,
      required ValueChanged<bool>? onChanged,
    }) =>
        SwitchListTile(
          secondary: Icon(icon, color: ui.accentText),
          title: Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
          subtitle: subtitle == null ? null : Text(subtitle, style: TextStyle(fontSize: 12, color: ui.muted)),
          value: value,
          onChanged: onChanged,
        );

    Divider line() => Divider(height: 1, thickness: 1, color: ui.border);

    final progress = status.progress;
    final lines = <Widget>[];
    void note(String text, {Color? color, IconData? icon}) => lines.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: color ?? ui.muted),
                const SizedBox(width: 8),
              ],
              Expanded(child: Text(text, style: TextStyle(fontSize: 13, color: color ?? ui.text))),
            ],
          ),
        ));

    if (status.running && progress != null) {
      if (progress.checking && progress.current == null) {
        note(t('anilarChecking'), icon: Icons.sync_rounded);
      }
      if (progress.total > 0) {
        note(t('anilarProgress', {'done': '${progress.done}', 'total': '${progress.total}'}),
            icon: Icons.cloud_upload_outlined);
      }
      if (progress.current != null) {
        note(t('anilarCurrent', {'name': progress.current!}), color: ui.muted);
      }
    } else {
      if (s.targetId != null && !targetHere) {
        note(t('anilarTargetAway', {'name': targetName ?? ''}), icon: Icons.wifi_off_rounded, color: ui.muted);
      }
      if (status.waitingForCharge) {
        note(t('anilarWaitingCharge'), icon: Icons.battery_charging_full_rounded, color: ui.muted);
      }
      switch (status.lastStop) {
        case BackupStop.notPaired:
          note(t('anilarErrorNotPaired', {'name': targetName ?? ''}),
              icon: Icons.link_off_rounded, color: Theme.of(context).colorScheme.error);
        case BackupStop.refused:
          note(t('anilarErrorRefused', {'name': targetName ?? ''}),
              icon: Icons.block_rounded, color: Theme.of(context).colorScheme.error);
        case BackupStop.error:
          note(t('anilarError', {'error': status.lastError}),
              icon: Icons.error_outline_rounded, color: Theme.of(context).colorScheme.error);
        case BackupStop.cancelled:
        case null:
          break;
      }
      if (s.targetId != null) {
        note(
          status.backedUp > 0
              ? t('anilarBackedUpCount', {'count': '${status.backedUp}'})
              : t('anilarNothingYet'),
          icon: Icons.check_circle_outline_rounded,
          color: ui.muted,
        );
        final last = status.lastRun;
        note(
          last == null ? t('anilarNever') : t('anilarLastBackup', {'when': _when(last, locale)}),
          icon: Icons.schedule_rounded,
          color: ui.muted,
        );
        if (status.lastFailed > 0) {
          note(t('anilarFailedCount', {'count': '${status.lastFailed}'}), color: ui.muted);
        }
      }
    }

    final access = status.access;
    final body = ListView(
      padding: const EdgeInsets.only(bottom: 32),
      children: [
        PageHeader(
          title: t('anilarTitle'),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ),
        Panel(children: [
          toggle(
            icon: Icons.photo_library_outlined,
            title: t('anilarEnable'),
            subtitle: t('anilarEnableDesc'),
            value: s.enabled,
            onChanged: status.loaded ? (on) => controller.setEnabled(on) : null,
          ),
          line(),
          ListTile(
            leading: Icon(Icons.computer_rounded, color: ui.accentText),
            title: Text(t('anilarTarget'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
            subtitle: Text(targetName ?? t('anilarTargetNone'), style: TextStyle(fontSize: 12, color: ui.muted)),
            trailing: Icon(Icons.chevron_right_rounded, color: ui.muted),
            onTap: status.loaded ? () => _pickTarget(context, ref, targets, locale) : null,
          ),
          line(),
          toggle(
            icon: Icons.videocam_outlined,
            title: t('anilarIncludeVideos'),
            value: s.includeVideos,
            onChanged: status.loaded ? (on) => controller.setIncludeVideos(on) : null,
          ),
          line(),
          toggle(
            icon: Icons.battery_charging_full_rounded,
            title: t('anilarOnlyCharging'),
            subtitle: t('anilarOnlyChargingDesc'),
            value: s.onlyWhileCharging,
            onChanged: status.loaded ? (on) => controller.setOnlyWhileCharging(on) : null,
          ),
        ]),

        if (access == LibraryAccess.denied || access == LibraryAccess.limited) ...[
          const SizedBox(height: 12),
          Panel(children: [
            ListTile(
              leading: Icon(
                access == LibraryAccess.denied ? Icons.no_photography_outlined : Icons.photo_outlined,
                color: ui.accentText,
              ),
              title: Text(
                t(access == LibraryAccess.denied ? 'anilarPermissionDenied' : 'anilarLimited'),
                style: const TextStyle(fontSize: 13),
              ),
              trailing: TextButton(
                onPressed: () async {
                  if (access == LibraryAccess.limited && Platform.isIOS) {
                    await PhotoLibrary.changeLimitedSelection();
                  } else {
                    await PhotoLibrary.openSettings();
                  }
                  await controller.refreshAccess();
                },
                child: Text(t(access == LibraryAccess.limited && Platform.isIOS
                    ? 'anilarChangeSelection'
                    : 'anilarOpenSettings')),
              ),
            ),
          ]),
        ],

        SectionHeader(t('anilarStatus')),
        Panel(
          padding: const EdgeInsets.only(bottom: 14),
          children: [
            if (status.running && progress != null && progress.total > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
                child: LinearProgressIndicator(
                  value: progress.total == 0 ? null : progress.done / progress.total,
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ...lines,
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: status.running
                    ? OutlinedButton.icon(
                        icon: const Icon(Icons.stop_rounded),
                        label: Text(t('anilarStop')),
                        onPressed: controller.stop,
                      )
                    : FilledButton.icon(
                        icon: const Icon(Icons.backup_outlined),
                        label: Text(t('anilarBackupNow')),
                        onPressed: status.loaded && targetHere ? controller.backupNow : null,
                      ),
              ),
            ),
          ],
        ),

        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.lock_outline_rounded, size: 16, color: ui.muted),
              const SizedBox(width: 8),
              Expanded(
                child: Text(t('anilarPrivacy'), style: TextStyle(fontSize: 12, color: ui.muted)),
              ),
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

  static String _when(DateTime when, String locale) {
    String two(int v) => v.toString().padLeft(2, '0');
    final now = DateTime.now();
    final time = '${two(when.hour)}:${two(when.minute)}';
    if (when.year == now.year && when.month == now.month && when.day == now.day) {
      return time;
    }
    return '${two(when.day)}.${two(when.month)}.${when.year} $time';
  }

  Future<void> _pickTarget(
    BuildContext context,
    WidgetRef ref,
    List<Device> targets,
    String locale,
  ) async {
    final chosen = await showDialog<Device>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(AppLocalizations.get('anilarTargetPick', locale)),
        children: [
          if (targets.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Text(AppLocalizations.get('anilarNoTargets', locale)),
            ),
          for (final d in targets)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(d),
              child: Row(children: [
                DeviceAvatar(platform: d.platform, size: 32),
                const SizedBox(width: 12),
                Expanded(child: Text(d.name)),
              ]),
            ),
        ],
      ),
    );
    if (chosen != null) {
      await ref.read(anilarControllerProvider.notifier).setTarget(chosen);
    }
  }
}
