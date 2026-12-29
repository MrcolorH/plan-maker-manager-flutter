import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../models/onboarding.dart';
import '../../models/settings.dart';
import '../../providers/onboarding_provider.dart';
import '../../providers/plan_provider.dart';
import '../../providers/preset_provider.dart';
import '../../providers/record_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/usage_provider.dart';
import '../../services/auto_backup_service.dart';
import '../../services/backup_service.dart';
import '../../services/cloud_auto_sync_service.dart';
import '../../services/sync_service.dart';
import '../../theme/app_theme.dart';

class CloudSyncPage extends StatefulWidget {
  final bool fromOnboarding;
  const CloudSyncPage({super.key, this.fromOnboarding = false});

  @override
  State<CloudSyncPage> createState() => _CloudSyncPageState();
}

class _CloudSyncPageState extends State<CloudSyncPage> {
  final _syncService = SyncService();
  final _serverUrlController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _inviteCodeController = TextEditingController();

  bool _isRegisterMode = false;
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _serverUrlController.text = _syncService.serverUrl;
  }

  @override
  void dispose() {
    _serverUrlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _inviteCodeController.dispose();
    super.dispose();
  }

  Future<void> _handleAuth() async {
    final username = _usernameController.text.trim();
    final password = _passwordController.text.trim();
    final inviteCode = _inviteCodeController.text.trim();

    if (username.isEmpty || password.isEmpty) {
      _showToast('账号和密码不能为空');
      return;
    }

    if (_isRegisterMode && inviteCode.isEmpty) {
      _showToast('注册必须填写邀请码');
      return;
    }

    setState(() => _isLoading = true);

    final res = _isRegisterMode
        ? await _syncService.register(username: username, password: password, inviteCode: inviteCode)
        : await _syncService.login(username: username, password: password);

    if (res['success'] == true) {
      _usernameController.clear();
      _passwordController.clear();
      _inviteCodeController.clear();
      await _postLoginInitialize();
      if (mounted) setState(() => _isLoading = false);
      if (widget.fromOnboarding && mounted) {
        Navigator.of(context).pop(true);
      }
    } else {
      if (mounted) setState(() => _isLoading = false);
      _showToast(res['message']?.toString() ?? '操作失败');
    }
  }

  /// 登录后角色初始化与首次云端数据对齐
  Future<void> _postLoginInitialize() async {
    final status = await _syncService.fetchSyncStatus();
    if (status['success'] != true) {
      _showToast('登录成功，但获取云端状态失败，请稍后刷新');
      return;
    }

    final serverPrimaryId = status['primaryDeviceId'] as String?;
    final serverPrimaryName = status['primaryDeviceName'] as String?;
    final hasSnapshot = status['hasSnapshot'] == true;
    final serverVer = (status['snapshotVersion'] as num?)?.toInt() ?? 0;

    // 分支 B：账号已有其他主设备 -> 默认只读从设备 + 直接拉取云端快照覆盖本地
    if (serverPrimaryId != null && serverPrimaryId != _syncService.deviceId) {
      await _syncService.updateRoleState(
        isPrimary: false,
        primaryDeviceId: serverPrimaryId,
        primaryDeviceName: serverPrimaryName,
        primaryEpoch: (status['primaryEpoch'] as num?)?.toInt() ?? 0,
      );
      if (hasSnapshot) {
        await _pullAndApplyFromCloud();
      } else {
        await _syncService.updateRoleState(localVersion: serverVer, initialAligned: true, dirty: false);
      }
      if (!mounted) return;
      await _syncService.syncInboxToLocal(
        context.read<RecordProvider>(),
        aiConfig: context.read<SettingsProvider>().settings.ai,
        userProfile: context.read<OnboardingProvider>().state.profile,
        onUsage: context.read<UsageProvider>().addUsage,
        ackOnServer: false,
      );
      _showToast('已同步主设备【${serverPrimaryName ?? '主设备'}】的数据，当前为只读从设备');
      return;
    }

    // 分支 A：账号尚无主设备（或本机就是主设备）-> 自动登记为主设备
    await _syncService.claimPrimary(expectedVersion: hasSnapshot ? serverVer : null);

    if (!mounted) return;
    final localData = captureBackupData(
      plan: context.read<PlanProvider>(),
      record: context.read<RecordProvider>(),
      settings: context.read<SettingsProvider>(),
      onboarding: context.read<OnboardingProvider>(),
      usage: context.read<UsageProvider>(),
    );
    final hasLocal = hasBackupContent(localData);

    if (hasSnapshot) {
      if (hasLocal && mounted) {
        final useCloud = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('发现云端历史备份'),
            content: Text(
              '当前云端已存在快照（v$serverVer · ${status['snapshotDeviceName'] ?? '未知设备'}），且本机也有记录。\n请选择首次对齐方式：',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('以本机为准（覆盖云端）'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('以云端为准（覆盖本机）'),
              ),
            ],
          ),
        );
        if (useCloud == true) {
          await _pullAndApplyFromCloud();
          _showToast('已用云端备份对齐本机，当前为主设备');
        } else {
          await _syncService.updateRoleState(initialAligned: true, dirty: true);
          await CloudAutoSyncService.instance.uploadNow(isAutoSync: false);
          _showToast('已上传本机数据作为云端基准，当前为主设备');
        }
      } else {
        await _pullAndApplyFromCloud();
        _showToast('登录成功！已自动同步云端数据并设为主设备');
      }
    } else {
      await _syncService.updateRoleState(initialAligned: true, dirty: hasLocal);
      if (hasLocal) {
        await CloudAutoSyncService.instance.uploadNow(isAutoSync: false);
      }
      _showToast(_isRegisterMode ? '注册并设为主设备成功！' : '登录并设为主设备成功！');
    }
    if (mounted) {
      await CloudAutoSyncService.instance.syncNow();
    }
  }

  Future<bool> _pullAndApplyFromCloud() async {
    final res = await _syncService.fetchSnapshot();
    if (res['success'] != true || res['payload'] == null) {
      return false;
    }
    if (!mounted) return false;
    final applied = await _syncService.applySnapshotPayloadToProviders(
      payload: res['payload'],
      plan: context.read<PlanProvider>(),
      record: context.read<RecordProvider>(),
      settings: context.read<SettingsProvider>(),
      onboarding: context.read<OnboardingProvider>(),
      usage: context.read<UsageProvider>(),
      preset: context.read<PresetProvider>(),
    );
    return applied.ok;
  }

  /// 「切换本机为主设备」3 步原子流程：探测状态 -> 二次确认 -> 先拉取对齐再抢主
  Future<void> _switchToPrimary() async {
    setState(() => _isLoading = true);
    final status = await _syncService.fetchSyncStatus();
    if (!mounted) return;
    setState(() => _isLoading = false);

    if (status['success'] != true) {
      _showToast('请先联网对齐云端最新数据后再切换主设备');
      return;
    }

    final primaryName = status['primaryDeviceName']?.toString() ?? '其他设备';
    final hasSnapshot = status['hasSnapshot'] == true;
    final serverVer = (status['snapshotVersion'] as num?)?.toInt() ?? 0;
    final serverAt = (status['serverUpdatedAt'] as num?)?.toInt() ?? 0;
    final timeStr = serverAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(serverAt * 1000).toString().substring(0, 16)
        : '未知时间';

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.workspace_premium, color: AppColors.primary),
            SizedBox(width: 8),
            Text('确认切换为主设备？'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.orangeBg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '当前主设备：$primaryName\n云端最新快照：v$serverVer（$timeStr）',
                style: const TextStyle(fontSize: 12, color: AppColors.text),
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              '1. 切换前将先拉取云端最新数据覆盖对齐本机（保留本机 AI Key 与主题）。\n'
              '2. 原主设备将自动降级为只读模式，其离线未传记录不会自动合并。',
              style: TextStyle(fontSize: 13, height: 1.5),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('同步并设为主设备'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    setState(() => _isLoading = true);
    try {
      // Step 2: 若云端有快照且版本领先，必须先拉取对齐，失败则中止
      if (hasSnapshot && serverVer > _syncService.localVersion) {
        final pulled = await _pullAndApplyFromCloud();
        if (!pulled) {
          _showToast('拉取云端最新数据失败，已中止切换以防数据覆盖');
          return;
        }
      }

      // Step 3: 原子声明主设备（校验 expectedVersion）
      final claimRes = await _syncService.claimPrimary(
        expectedVersion: hasSnapshot ? serverVer : null,
      );
      if (claimRes['success'] == true) {
        await CloudAutoSyncService.instance.syncNow();
        _showToast('已同步最新数据，本机已设为主设备！');
      } else {
        _showToast(claimRes['message']?.toString() ?? '切换主设备失败，请重试');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _editDeviceName() async {
    final ctrl = TextEditingController(text: _syncService.deviceName);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('修改本机设备名称'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '例如：Xiaomi 14 / iPad Air',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (newName != null && newName.isNotEmpty) {
      await _syncService.setDeviceName(newName);
      _showToast('设备名称已更新');
    }
  }

  Future<void> _handleLogout() async {
    if (_syncService.isPrimary) {
      setState(() => _isLoading = true);
      if (_syncService.hasDirtyChanges) {
        await CloudAutoSyncService.instance.uploadNow(isAutoSync: true);
      }
      await _syncService.logout();
      if (mounted) {
        setState(() => _isLoading = false);
        _showToast('已退出登录，本地数据已保留（单机模式）');
      }
      return;
    }

    // 从设备退出登录：询问保留数据转单机 or 清空云端同步数据
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出只读账号'),
        content: const Text('退出后如何处理本机从云端同步下来的数据？\n（本机主题壁纸与 AI API Key 均会保留）'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'clear'),
            child: const Text('清空云端同步数据', style: TextStyle(color: Colors.red)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, 'keep'),
            child: const Text('保留数据转单机'),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;

    setState(() => _isLoading = true);
    if (choice == 'clear') {
      final planP = context.read<PlanProvider>();
      final recordP = context.read<RecordProvider>();
      final settingsP = context.read<SettingsProvider>();
      final obP = context.read<OnboardingProvider>();
      await planP.clearPlan();
      await recordP.clearRecords();
      await settingsP.replaceSettings(AppSettings.defaults());
      await obP.replaceOnboarding(OnboardingState.defaults());
    }
    await _syncService.logout();
    if (mounted) {
      setState(() => _isLoading = false);
      _showToast(choice == 'clear' ? '已退出并清空同步数据' : '已退出，已保留数据转为单机模式');
    }
  }

  Future<void> _showBindQqDialog() async {
    setState(() => _isLoading = true);
    final res = await _syncService.getQqBindCode();
    setState(() => _isLoading = false);

    if (res['success'] != true) {
      _showToast(res['message']?.toString() ?? '获取绑定码失败');
      return;
    }

    final code = res['code']?.toString() ?? '';

    if (!mounted) return;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.link, color: Colors.blue),
            SizedBox(width: 8),
            Text('QQ 账号配对'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('请在手机 QQ 私聊您的 QQMatrix 机器人发送：', style: TextStyle(fontSize: 14)),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
              decoration: BoxDecoration(
                color: Colors.blue.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.blue.withValues(alpha: 0.3)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '绑定 $code',
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.blue),
                  ),
                  IconButton(
                    icon: const Icon(Icons.copy, size: 20),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: '绑定 $code'));
                      _showToast('指令已复制到剪贴板');
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '⚠️ 配对码 5 分钟内有效。配对成功后，机器人识别的午餐照片将自动同步至当前账本。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('我知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _manualSync() async {
    setState(() => _isLoading = true);
    await CloudAutoSyncService.instance.syncNow(showFeedback: true);
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _backupToCloud() async {
    if (!_syncService.isPrimary) {
      _showToast('只读从设备不可覆盖云端快照，请先切换为主设备');
      return;
    }
    setState(() => _isLoading = true);
    try {
      final ok = await CloudAutoSyncService.instance.uploadNow(isAutoSync: false);
      if (ok) {
        _showToast('全量数据已成功备份到云端！');
      } else {
        _showToast('云端备份未完成，请检查网络或设备状态');
      }
    } catch (e) {
      _showToast('备份出错: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _restoreFromCloud() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('从云端恢复数据'),
        content: const Text(
            '从云端拉取全量快照将覆盖本地现有的计划与记录。\n• 为保障资产安全，云端快照不含 API Key 密钥，本地已有密钥将受到保护自动保留。\n• 恢复前本地数据会自动在手机留底保存一份。确定要继续恢复吗？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认覆盖恢复', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    setState(() => _isLoading = true);
    try {
      // 本地先留底一份
      try {
        final currentData = captureBackupData(
          plan: context.read<PlanProvider>(),
          record: context.read<RecordProvider>(),
          settings: context.read<SettingsProvider>(),
          onboarding: context.read<OnboardingProvider>(),
          usage: context.read<UsageProvider>(),
        );
        await BackupService.instance.exportBackup(currentData);
      } catch (_) {}

      final ok = await _pullAndApplyFromCloud();
      if (ok) {
        _showToast('成功从云端恢复全量数据！');
      } else {
        _showToast('获取或解析云端快照失败');
      }
    } catch (e) {
      _showToast('恢复失败: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _showResetPasswordDialog() async {
    final userCtrl = TextEditingController(text: _usernameController.text.trim());
    final codeCtrl = TextEditingController();
    final newPwdCtrl = TextEditingController();
    final confirmPwdCtrl = TextEditingController();
    String? inlineError;
    bool submitting = false;

    final result = await showDialog<({String username, String message})>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> submit() async {
            final u = userCtrl.text.trim();
            final c = codeCtrl.text.trim();
            final p1 = newPwdCtrl.text;
            final p2 = confirmPwdCtrl.text;

            if (u.isEmpty || c.isEmpty || p1.isEmpty || p2.isEmpty) {
              setDialogState(() => inlineError = '请完整填写所有字段');
              return;
            }
            if (!RegExp(r'^\d{6}$').hasMatch(c)) {
              setDialogState(() => inlineError = '验证码必须为 6 位数字');
              return;
            }
            if (p1.length < 6) {
              setDialogState(() => inlineError = '新密码长度至少需 6 位');
              return;
            }
            if (p1 != p2) {
              setDialogState(() => inlineError = '两次输入的新密码不一致');
              return;
            }

            setDialogState(() {
              submitting = true;
              inlineError = null;
            });

            final res = await _syncService.resetPassword(
              username: u,
              code: c,
              newPassword: p1,
            );

            if (!ctx.mounted) return;
            if (res['success'] == true) {
              Navigator.pop(ctx, (
                username: res['username']?.toString() ?? u,
                message: res['message']?.toString() ?? '密码重置成功，请使用新密码登录',
              ));
            } else {
              setDialogState(() {
                submitting = false;
                inlineError = res['message']?.toString() ?? '重置失败，请核对信息后重试';
              });
            }
          }

          return AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.lock_reset, color: AppColors.primary),
                SizedBox(width: 8),
                Text('通过萌萌重置密码'),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.blue.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.blue.withValues(alpha: 0.25)),
                    ),
                    child: const Text(
                      '1. 请用已绑定的 QQ 私聊萌萌发送「重置密码」或「/resetpwd」。\n'
                      '2. 将收到的账号、6 位验证码填入下方并设置新密码（5 分钟内有效，单次使用）。',
                      style: TextStyle(fontSize: 12, height: 1.5, color: AppColors.text),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: userCtrl,
                    enabled: !submitting,
                    decoration: const InputDecoration(
                      labelText: '知轻用户名',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: codeCtrl,
                    enabled: !submitting,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: '6 位验证码',
                      counterText: '',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: newPwdCtrl,
                    enabled: !submitting,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '新密码（至少 6 位）',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: confirmPwdCtrl,
                    enabled: !submitting,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '确认新密码',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (inlineError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      inlineError!,
                      style: const TextStyle(fontSize: 12, color: Colors.red),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: submitting ? null : () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              ElevatedButton(
                onPressed: submitting ? null : submit,
                child: submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('确认重置'),
              ),
            ],
          );
        },
      ),
    );

    userCtrl.dispose();
    codeCtrl.dispose();
    newPwdCtrl.dispose();
    confirmPwdCtrl.dispose();

    if (result != null && mounted) {
      setState(() {
        _isRegisterMode = false;
        _usernameController.text = result.username;
        _passwordController.clear();
      });
      _showToast(result.message);
    }
  }

  void _showToast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _syncService,
      builder: (context, _) {
        final isLoggedIn = _syncService.isLoggedIn;
        final isPrimary = _syncService.isPrimary;

        return Scaffold(
          appBar: AppBar(
            title: const Text('云端同步与 QQ 绑定'),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // 服务端地址配置卡片
              Card(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.dns_outlined, size: 20),
                          SizedBox(width: 8),
                          Text('同步服务器地址', style: TextStyle(fontWeight: FontWeight.bold)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _serverUrlController,
                        decoration: const InputDecoration(
                          hintText: 'https://frp.zhiqing.fun:53262',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          OutlinedButton.icon(
                            icon: const Icon(Icons.network_check, size: 16),
                            onPressed: () async {
                              setState(() => _isLoading = true);
                              final res = await _syncService.testConnection();
                              if (mounted) {
                                setState(() => _isLoading = false);
                                _showToast(res['message']?.toString() ?? '测试完成');
                              }
                            },
                            label: const Text('测试连接'),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton(
                            onPressed: () async {
                              await _syncService.setServerUrl(_serverUrlController.text);
                              _showToast('服务器地址已更新');
                            },
                            child: const Text('保存地址'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              if (isLoggedIn) ...[
                Card(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const CircleAvatar(child: Icon(Icons.person)),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        _syncService.currentUsername ?? '已登录',
                                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                      ),
                                      const SizedBox(width: 8),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: isPrimary ? AppColors.primaryBg : AppColors.orangeBg,
                                          borderRadius: BorderRadius.circular(12),
                                        ),
                                        child: Text(
                                          isPrimary ? '👑 主设备 · 可编辑' : '👁 只读从设备',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: isPrimary ? AppColors.primary : AppColors.orange,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '云端快照 v${_syncService.localVersion} · ${isPrimary ? '自动上传已开启' : '来自 ${_syncService.primaryDeviceName ?? '主设备'}'}',
                                    style: const TextStyle(fontSize: 12, color: AppColors.textSub),
                                  ),
                                ],
                              ),
                            ),
                            TextButton(
                              onPressed: _isLoading ? null : _handleLogout,
                              child: const Text('退出', style: TextStyle(color: Colors.red)),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        // 本机设备角色管理区
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: isPrimary ? AppColors.primaryBg.withValues(alpha: 0.6) : AppColors.orangeBg.withValues(alpha: 0.8),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: (isPrimary ? AppColors.primary : AppColors.orange).withValues(alpha: 0.3),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '📱 当前设备：${_syncService.deviceName}',
                                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                  InkWell(
                                    onTap: _editDeviceName,
                                    child: const Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                      child: Text('改名', style: TextStyle(fontSize: 12, color: AppColors.primary)),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                isPrimary
                                    ? '本机改动将在 10 秒防抖或退后台时自动同步至云端；其他登录本账号的设备将保持只读同步。'
                                    : '当前主设备为【${_syncService.primaryDeviceName ?? '其他设备'}】。为避免多端覆盖冲突，本机仅支持浏览与刷新。',
                                style: const TextStyle(fontSize: 12, color: AppColors.text, height: 1.4),
                              ),
                              if (!isPrimary) ...[
                                const SizedBox(height: 10),
                                SizedBox(
                                  width: double.infinity,
                                  child: ElevatedButton.icon(
                                    onPressed: _isLoading ? null : _switchToPrimary,
                                    icon: const Icon(Icons.workspace_premium, size: 18),
                                    label: const Text('切换本机为主设备'),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const Divider(height: 24),
                        const Text('QQ 机器人收件箱', style: TextStyle(fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Text(
                          isPrimary
                              ? '绑定手机 QQ 后，机器人识别的餐品热量将自动入账并同步至云端快照。'
                              : '只读设备刷新时可同步最新快照并预览未入账的 QQ 新记录。',
                          style: const TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _isLoading ? null : _showBindQqDialog,
                                icon: const Icon(Icons.link),
                                label: const Text('绑定 QQ 机器人'),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: ElevatedButton.icon(
                                onPressed: _isLoading ? null : _manualSync,
                                icon: const Icon(Icons.sync),
                                label: Text(isPrimary ? '立即检查同步' : '刷新云端数据'),
                              ),
                            ),
                          ],
                        ),
                        const Divider(height: 28),
                        const Text('全量云端备份与恢复', style: TextStyle(fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        const Text(
                          '将本机计划、历史打卡、基础设置及预设安全备份至云端（已自动排除 API Key 敏感信息）。',
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: (_isLoading || !isPrimary) ? null : _backupToCloud,
                                icon: Icon(isPrimary ? Icons.cloud_upload_outlined : Icons.lock_outline),
                                label: const Text('备份到云端'),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(foregroundColor: Colors.orange.shade800),
                                onPressed: _isLoading ? null : _restoreFromCloud,
                                icon: const Icon(Icons.cloud_download_outlined),
                                label: const Text('从云端恢复'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ] else ...[
                Card(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              _isRegisterMode ? '注册知轻云端账号' : '登录知轻云端账号',
                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                            ),
                            TextButton(
                              onPressed: () => setState(() => _isRegisterMode = !_isRegisterMode),
                              child: Text(_isRegisterMode ? '已有账号？去登录' : '没有账号？使用邀请码注册'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _usernameController,
                          decoration: const InputDecoration(labelText: '用户名', border: OutlineInputBorder()),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _passwordController,
                          obscureText: true,
                          decoration: const InputDecoration(labelText: '密码', border: OutlineInputBorder()),
                        ),
                        if (_isRegisterMode) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: _inviteCodeController,
                            decoration: const InputDecoration(
                              labelText: '邀请码',
                              hintText: '私有部署邀请码 (如 ZQ8888)',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ] else ...[
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              onPressed: _isLoading ? null : _showResetPasswordDialog,
                              icon: const Icon(Icons.lock_reset, size: 16),
                              label: const Text('忘记密码？通过萌萌重置'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          height: 44,
                          child: ElevatedButton(
                            onPressed: _isLoading ? null : _handleAuth,
                            child: _isLoading
                                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                                : Text(_isRegisterMode ? '立即注册' : '立即登录'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
