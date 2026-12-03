/// 只读从设备全局提示横幅 + 统一写权限拦截助手
library;

import 'package:flutter/material.dart';

import '../pages/settings/cloud_sync_page.dart';
import '../services/cloud_auto_sync_service.dart';
import '../services/sync_service.dart';
import '../theme/app_theme.dart';

/// 检查当前设备是否可写；若为只读从设备则弹出统一轻提示并返回 false
bool guardWritable(BuildContext context, {String? actionName}) {
  final sync = SyncService();
  if (sync.canWriteLocalData) return true;

  final label = (actionName != null && actionName.isNotEmpty)
      ? '只读设备不可「$actionName」'
      : '当前为只读从设备，不可修改数据';
  final primaryName = sync.primaryDeviceName ?? '主设备';

  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text('$label，请在【$primaryName】操作'),
        duration: const Duration(seconds: 3),
        action: SnackBarAction(
          label: '去切换',
          textColor: AppColors.orange,
          onPressed: () {
            Navigator.of(context).push(
              AppRoutes.fade<void>(const CloudSyncPage()),
            );
          },
        ),
      ),
    );
  return false;
}

/// 只读从设备顶部轻提示横幅（主设备与单机模式自动隐藏）
class ReadonlySyncBanner extends StatefulWidget {
  const ReadonlySyncBanner({super.key});

  @override
  State<ReadonlySyncBanner> createState() => _ReadonlySyncBannerState();
}

class _ReadonlySyncBannerState extends State<ReadonlySyncBanner> {
  bool _refreshing = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await CloudAutoSyncService.instance.syncNow(showFeedback: true);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sync = SyncService();
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        if (!sync.isReadonlyReplica) return const SizedBox.shrink();
        final primaryName = sync.primaryDeviceName ?? '主设备';
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
          child: Material(
            color: AppColors.orangeBg,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () {
                Navigator.of(context).push(
                  AppRoutes.fade<void>(const CloudSyncPage()),
                );
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.orange.withValues(alpha: 0.3)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.visibility_outlined, size: 16, color: AppColors.orange),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '只读浏览 · 同步自 $primaryName',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.orange,
                            ),
                          ),
                          const Text(
                            '点击可管理设备角色或切换为主设备',
                            style: TextStyle(fontSize: 10.5, color: AppColors.textSub),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: _refreshing ? null : _refresh,
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: AppColors.orange.withValues(alpha: 0.35)),
                        ),
                        child: _refreshing
                            ? const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(strokeWidth: 1.8, color: AppColors.orange),
                              )
                            : const Text(
                                '↻ 刷新',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.orange,
                                ),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
