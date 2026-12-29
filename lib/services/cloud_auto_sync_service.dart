/// 云端「一主多从」自动同步调度器（单例）
/// - 主设备：数据变更防抖 10 秒 / 退后台时自动上传全量快照；拉取并 ack QQ 收件箱后触发上传
/// - 从设备：启动 / 切前台 / 下拉刷新时拉取云端最新快照覆盖本地，并叠加预览未 ack 的 QQ 收件箱
/// - 降级保护：主设备收到 409 PRIMARY_CHANGED 时静默转为只读并拉取最新快照覆盖
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../providers/onboarding_provider.dart';
import '../providers/plan_provider.dart';
import '../providers/preset_provider.dart';
import '../providers/record_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/usage_provider.dart';
import 'auto_backup_service.dart';
import 'backup_service.dart';
import 'sync_service.dart';

class CloudAutoSyncService with WidgetsBindingObserver {
  CloudAutoSyncService._();
  static final CloudAutoSyncService instance = CloudAutoSyncService._();

  static const Duration _uploadDebounce = Duration(seconds: 10);

  PlanProvider? _plan;
  RecordProvider? _record;
  SettingsProvider? _settings;
  OnboardingProvider? _onboarding;
  UsageProvider? _usage;
  PresetProvider? _preset;

  void Function(String msg)? onToast;

  Timer? _uploadTimer;
  bool _attached = false;
  bool _applyingRemote = false;
  Future<bool>? _activeUploadFuture;
  Future<void>? _activeSyncNow;
  String? _lastUploadedDataJson;

  bool get isAttached => _attached;

  void attach({
    required PlanProvider plan,
    required RecordProvider record,
    required SettingsProvider settings,
    required OnboardingProvider onboarding,
    required UsageProvider usage,
    PresetProvider? preset,
    void Function(String msg)? onToast,
  }) {
    _plan = plan;
    _record = record;
    _settings = settings;
    _onboarding = onboarding;
    _usage = usage;
    _preset = preset;
    if (onToast != null) this.onToast = onToast;

    if (_attached) return;
    _attached = true;
    plan.addListener(_onLocalChanged);
    record.addListener(_onLocalChanged);
    settings.addListener(_onLocalChanged);
    onboarding.addListener(_onLocalChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  void detach() {
    if (!_attached) return;
    _attached = false;
    _uploadTimer?.cancel();
    _plan?.removeListener(_onLocalChanged);
    _record?.removeListener(_onLocalChanged);
    _settings?.removeListener(_onLocalChanged);
    _onboarding?.removeListener(_onLocalChanged);
    WidgetsBinding.instance.removeObserver(this);
  }

  void _onLocalChanged() {
    if (_applyingRemote) return;
    final sync = SyncService();
    if (!sync.isLoggedIn || !sync.isPrimary || !sync.initialAligned) return;
    if (_plan == null || _record == null || _settings == null || _onboarding == null || _usage == null) {
      return;
    }
    final data = captureBackupData(
      plan: _plan!,
      record: _record!,
      settings: _settings!,
      onboarding: _onboarding!,
      usage: _usage!,
    );
    if (!hasBackupContent(data)) return;

    unawaited(sync.updateRoleState(dirty: true));
    _uploadTimer?.cancel();
    _uploadTimer = Timer(_uploadDebounce, () {
      unawaited(uploadNow(isAutoSync: true));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      final sync = SyncService();
      if (sync.isLoggedIn && sync.isPrimary && sync.initialAligned && sync.hasDirtyChanges) {
        _uploadTimer?.cancel();
        unawaited(uploadNow(isAutoSync: true));
      }
    } else if (state == AppLifecycleState.resumed) {
      unawaited(syncNow());
    }
  }

  /// 主设备立即上传当前全量快照（供防抖、退后台、收件箱 ack 前、退出登录前调用）
  /// [ensureLatest]：若已有上传任务在飞，等待其完成后如本地仍有未上传变更，再补传一次最新快照
  Future<bool> uploadNow({bool isAutoSync = true, bool ensureLatest = false}) async {
    if (_activeUploadFuture != null) {
      final firstOk = await _activeUploadFuture!;
      if (!ensureLatest) return firstOk;
      final sync = SyncService();
      if (!sync.isLoggedIn || !sync.isPrimary || !sync.initialAligned) return false;
      if (_plan == null || _record == null || _settings == null || _onboarding == null || _usage == null) {
        return false;
      }
      final currentData = captureBackupData(
        plan: _plan!,
        record: _record!,
        settings: _settings!,
        onboarding: _onboarding!,
        usage: _usage!,
      );
      if (!hasBackupContent(currentData)) return false;
      final currentJson = jsonEncode(currentData.toJson());
      if (firstOk && !sync.hasDirtyChanges && currentJson == _lastUploadedDataJson) {
        return true;
      }
    }

    final future = _doUploadNow(isAutoSync: isAutoSync);
    _activeUploadFuture = future;
    try {
      return await future;
    } finally {
      _activeUploadFuture = null;
    }
  }

  Future<bool> _doUploadNow({bool isAutoSync = true}) async {
    final sync = SyncService();
    if (!sync.isLoggedIn || !sync.isPrimary || !sync.initialAligned) return false;
    if (_plan == null || _record == null || _settings == null || _onboarding == null || _usage == null) {
      return false;
    }

    final data = captureBackupData(
      plan: _plan!,
      record: _record!,
      settings: _settings!,
      onboarding: _onboarding!,
      usage: _usage!,
    );
    if (!hasBackupContent(data)) return false;

    final dataJson = jsonEncode(data.toJson());
    if (isAutoSync && dataJson == _lastUploadedDataJson) {
      await sync.updateRoleState(dirty: false);
      return true;
    }

    final fullStr = encodeBackup(data);
    final payload = jsonDecode(fullStr) as Map<String, dynamic>;
    final res = await sync.uploadSnapshot(
      payload: payload,
      baseVersion: sync.localVersion > 0 ? sync.localVersion : null,
      isAutoSync: isAutoSync,
    );

    if (res['success'] == true) {
      _lastUploadedDataJson = dataJson;
      return true;
    }

    if (res['code'] == 'PRIMARY_CHANGED') {
      await _handleDemotedToReplica(res['primaryDeviceName'] as String?);
      return false;
    }

    if (res['code'] == 'VERSION_CONFLICT') {
      // 极端情况下云端版本领先，先拉取同步再由用户或下一次改动触发
      await _pullAndApplySnapshot();
    }
    return false;
  }

  /// 统一同步入口：启动 / 切前台 / 下拉刷新调用
  Future<void> syncNow({bool showFeedback = false}) {
    if (_activeSyncNow != null) return _activeSyncNow!;
    final f = _doSyncNow(showFeedback: showFeedback);
    _activeSyncNow = f;
    return f.whenComplete(() => _activeSyncNow = null);
  }

  Future<void> _doSyncNow({bool showFeedback = false}) async {
    final sync = SyncService();
    if (!sync.isLoggedIn) return;
    if (_plan == null || _record == null || _settings == null || _onboarding == null || _usage == null) {
      return;
    }

    final status = await sync.fetchSyncStatus();
    if (status['success'] != true) {
      if (showFeedback && status['message'] != null) {
        onToast?.call(status['message'].toString());
      }
      return;
    }

    final serverPrimaryId = status['primaryDeviceId'] as String?;
    final serverPrimaryName = status['primaryDeviceName'] as String?;
    final serverVer = (status['snapshotVersion'] as num?)?.toInt() ?? 0;

    // 1. 若云端已有主设备且不是本机，确保进入只读从设备模式并静默对齐
    if (serverPrimaryId != null && serverPrimaryId != sync.deviceId) {
      final wasPrimary = sync.isPrimary;
      await sync.updateRoleState(
        isPrimary: false,
        primaryDeviceId: serverPrimaryId,
        primaryDeviceName: serverPrimaryName,
        primaryEpoch: (status['primaryEpoch'] as num?)?.toInt(),
      );

      bool snapshotUpdated = false;
      if (serverVer > sync.localVersion || !sync.initialAligned) {
        snapshotUpdated = await _pullAndApplySnapshot();
      }

      // 从设备仅拉取未 ack 的 QQ 收件箱做本地临时预览（绝不调用 ack）
      final previewCount = await sync.syncInboxToLocal(
        _record!,
        aiConfig: _settings!.settings.ai,
        userProfile: _onboarding?.state.profile,
        onUsage: _usage!.addUsage,
        ackOnServer: false,
      );

      if (wasPrimary) {
        onToast?.call('主设备已切换为【${serverPrimaryName ?? '其他设备'}】，本机已转为只读并同步最新数据');
      } else if (showFeedback) {
        if (previewCount > 0) {
          onToast?.call('已刷新：同步云端最新数据 + $previewCount 条 QQ 新记录');
        } else if (snapshotUpdated) {
          onToast?.call('已同步主设备最新数据 (v$serverVer)');
        } else {
          onToast?.call('当前已是最新云端数据');
        }
      }
      return;
    }

    // 2. 本机为主设备（或云端尚未指定主设备）
    if (serverPrimaryId == sync.deviceId) {
      if (!sync.isPrimary) {
        await sync.updateRoleState(isPrimary: true);
      }
    }

    final ackIds = <String>[];
    final inboxCount = await sync.syncInboxToLocal(
      _record!,
      aiConfig: _settings!.settings.ai,
      userProfile: _onboarding?.state.profile,
      onUsage: _usage!.addUsage,
      ackOnServer: true,
      deferAck: true,
      collectedAckIds: ackIds,
    );

    if (inboxCount > 0) {
      await sync.updateRoleState(dirty: true);
    }

    // 核心一致性保障：先确保包含新记录的最新快照已成功上传至云端，再向服务端确认消费 (ack)
    // 彻底杜绝“收件箱已标记 is_consumed=1 但快照尚未更新”导致的丢记录问题
    if (ackIds.isNotEmpty) {
      _uploadTimer?.cancel();
      final uploaded = await uploadNow(isAutoSync: true, ensureLatest: true);
      if (uploaded) {
        final acked = await sync.ackInboxEntries(ackIds);
        if (showFeedback) {
          if (acked && inboxCount > 0) {
            onToast?.call('已同步 $inboxCount 条来自 QQ 机器人的打卡记录！');
          } else if (acked) {
            onToast?.call('当前已是最新云端数据');
          } else {
            onToast?.call('记录已备份至云端，收件箱状态将在下次同步时确认');
          }
        }
      } else if (showFeedback) {
        onToast?.call(
          inboxCount > 0
              ? '已拉取 $inboxCount 条记录到本地，但云端快照备份失败，暂未标记已消费（下次同步重试）'
              : '本地已有记录，但云端快照备份失败，暂未标记已消费',
        );
      }
    } else if (sync.hasDirtyChanges && sync.initialAligned) {
      unawaited(uploadNow(isAutoSync: true));
      if (showFeedback) {
        onToast?.call('正在上传本地最新数据至云端');
      }
    } else if (showFeedback) {
      onToast?.call('当前已是最新云端数据');
    }
  }

  Future<void> _handleDemotedToReplica(String? newPrimaryName) async {
    _uploadTimer?.cancel();
    await _pullAndApplySnapshot();
    await SyncService().syncInboxToLocal(
      _record!,
      aiConfig: _settings!.settings.ai,
      userProfile: _onboarding?.state.profile,
      onUsage: _usage!.addUsage,
      ackOnServer: false,
    );
    onToast?.call('主设备已切换为【${newPrimaryName ?? '其他设备'}】，本机已转为只读并同步最新数据');
  }

  Future<bool> _pullAndApplySnapshot() async {
    if (_plan == null || _record == null || _settings == null || _onboarding == null || _usage == null) {
      return false;
    }
    final sync = SyncService();
    final res = await sync.fetchSnapshot();
    if (res['success'] != true || res['payload'] == null) {
      return false;
    }
    _applyingRemote = true;
    try {
      final applied = await sync.applySnapshotPayloadToProviders(
        payload: res['payload'],
        plan: _plan!,
        record: _record!,
        settings: _settings!,
        onboarding: _onboarding!,
        usage: _usage!,
        preset: _preset,
      );
      if (applied.ok) {
        final data = captureBackupData(
          plan: _plan!,
          record: _record!,
          settings: _settings!,
          onboarding: _onboarding!,
          usage: _usage!,
        );
        _lastUploadedDataJson = jsonEncode(data.toJson());
        return true;
      }
      return false;
    } finally {
      _applyingRemote = false;
    }
  }
}
