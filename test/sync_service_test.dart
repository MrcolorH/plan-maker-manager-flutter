import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jianfei_dazi/providers/record_provider.dart';
import 'package:jianfei_dazi/services/storage_service.dart';
import 'package:jianfei_dazi/services/sync_service.dart';
import 'package:jianfei_dazi/widgets/readonly_sync_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
  });

  group('SyncService 逻辑与数据持久化测试', () {
    test('初始状态与服务器配置', () async {
      final sync = SyncService();
      await sync.init();

      expect(sync.isLoggedIn, isFalse);
      expect(sync.currentUsername, isNull);
      expect(sync.serverUrl, 'https://api.zhiqing.fun');

      await sync.setServerUrl('http://127.0.0.1:3000/');
      expect(sync.serverUrl, 'http://127.0.0.1:3000');
    });

    test('未登录时拉取收件箱与快照返回保护', () async {
      final sync = SyncService();
      await sync.init();

      final recordProvider = RecordProvider(StorageService.instance);
      final count = await sync.syncInboxToLocal(recordProvider);
      expect(count, equals(0));

      final snapshotRes = await sync.fetchSnapshot();
      expect(snapshotRes['success'], isFalse);

      final bindCodeRes = await sync.getQqBindCode();
      expect(bindCodeRes['success'], isFalse);
    });

    test('模拟本地收件箱拉取入库打卡逻辑', () async {
      final recordProvider = RecordProvider(StorageService.instance);
      const testDate = '2026-11-09';

      await recordProvider.addDayEntry(
        testDate,
        kind: 'meal',
        slot: 'lunch',
        content: '午餐打卡 (测试)',
        calories: 520,
        source: 'qq_bot',
        autoCheck: true,
      );

      final entries = recordProvider.store.dayEntries[testDate];
      expect(entries, isNotNull);
      expect(entries!.length, 1);
      expect(entries.first.content, '午餐打卡 (测试)');
      expect(entries.first.calories, 520);
      expect(entries.first.source, 'qq_bot');

      // 验证 autoCheck 已自动记录打卡
      final checkRecords = recordProvider.store.checkRecords[testDate];
      expect(checkRecords, isNotNull);
      expect(checkRecords!.containsKey('temp:${entries.first.id}'), isTrue);
    });

    test('设备 ID 持久化与主从角色状态流转', () async {
      final sync = SyncService();
      await sync.init();
      expect(sync.deviceId.isNotEmpty, isTrue);
      final firstId = sync.deviceId;

      await sync.init();
      expect(sync.deviceId, equals(firstId));

      // 模拟已登录且降级为只读从设备
      SharedPreferences.setMockInitialValues({
        'cloud_sync_token': 'mock-jwt',
        'cloud_sync_username': 'colorh',
        'cloud_sync_device_id': firstId,
      });
      await sync.init();
      await sync.updateRoleState(
        isPrimary: false,
        primaryDeviceId: 'other-device',
        primaryDeviceName: 'Xiaomi 14',
        localVersion: 12,
        initialAligned: true,
      );

      expect(sync.isLoggedIn, isTrue);
      expect(sync.isReadonlyReplica, isTrue);
      expect(sync.canWriteLocalData, isFalse);
      expect(sync.localVersion, equals(12));

      // 退出登录应重置角色并保留 deviceId
      await sync.logout();
      expect(sync.isLoggedIn, isFalse);
      expect(sync.isReadonlyReplica, isFalse);
      expect(sync.canWriteLocalData, isTrue);
      expect(sync.deviceId, equals(firstId));
    });

    testWidgets('只读横幅显示与 guardWritable 写拦截提示', (tester) async {
      final sync = SyncService();
      SharedPreferences.setMockInitialValues({
        'cloud_sync_token': 'mock-jwt',
        'cloud_sync_username': 'colorh',
        'cloud_sync_is_primary': false,
        'cloud_sync_primary_device_id': 'other-dev',
        'cloud_sync_primary_device_name': 'Xiaomi 14',
      });
      await sync.init();

      bool? writeResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const ReadonlySyncBanner(),
                Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () {
                      writeResult = guardWritable(ctx, actionName: '打卡');
                    },
                    child: const Text('打卡'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.textContaining('只读浏览 · 同步自 Xiaomi 14'), findsOneWidget);

      await tester.tap(find.text('打卡'));
      await tester.pump();
      expect(writeResult, isFalse);
      expect(find.textContaining('只读设备不可「打卡」'), findsOneWidget);

      await sync.logout();
    });
  });
}
