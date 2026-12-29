import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jianfei_dazi/providers/record_provider.dart';
import 'package:jianfei_dazi/services/storage_service.dart';
import 'package:jianfei_dazi/services/sync_service.dart';
import 'package:jianfei_dazi/widgets/readonly_sync_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockInboxAdapter implements HttpClientAdapter {
  final List<Map<String, dynamic>> pendingEntries;
  final List<List<String>> ackCalls = [];
  int ackStatusCode = 200;
  Map<String, dynamic> resetPasswordResponse = {'success': true, 'username': 'colorh', 'message': '密码重置成功，请使用新密码登录'};
  int resetPasswordStatusCode = 200;
  Map<String, dynamic>? lastResetPayload;

  _MockInboxAdapter(this.pendingEntries);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path.endsWith('/api/v1/inbox/pending')) {
      return ResponseBody.fromString(
        jsonEncode({'entries': pendingEntries}),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.path.endsWith('/api/v1/inbox/ack')) {
      final ids = (options.data is Map && (options.data as Map)['ids'] is List)
          ? List<String>.from((options.data as Map)['ids'] as List)
          : <String>[];
      ackCalls.add(ids);
      return ResponseBody.fromString(
        jsonEncode(ackStatusCode == 200
            ? {'success': true, 'consumedCount': ids.length}
            : {'error': {'code': 'SERVER_ERROR', 'message': 'mock fail'}}),
        ackStatusCode,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (options.path.endsWith('/api/v1/auth/reset-password')) {
      lastResetPayload = options.data is Map ? Map<String, dynamic>.from(options.data as Map) : null;
      return ResponseBody.fromString(
        jsonEncode(resetPasswordResponse),
        resetPasswordStatusCode,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    return ResponseBody.fromString('{}', 404);
  }

  @override
  void close({bool force = false}) {}
}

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
      expect(sync.serverUrl, 'https://frp.zhiqing.fun:53262');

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

    test('收件箱拉取运动消耗与餐食分流：运动按临时练入库并支持明细兜底与去重', () async {
      final sync = SyncService();
      final oldAdapter = sync.httpClientAdapterForTest;
      final mockAdapter = _MockInboxAdapter([
        {
          'id': 'ex-1',
          'date': '2026-12-03',
          'kind': 'exercise',
          'slot': '',
          'content': '【夜跑与跳绳】\n慢跑 30 分钟，跳绳 10 分钟',
          'calories': 350,
          'protein': 0,
          'carbs': 0,
          'fat': 0,
          'detail': '慢跑30分钟≈240，跳绳10分钟≈110，合计350',
          'items': [
            {'name': '慢跑', 'portion': '30分钟', 'calories': 240},
            {'name': '跳绳', 'portion': '10分钟', 'calories': 110},
          ],
          'source': 'qq_bot',
        },
        {
          'id': 'ex-2',
          'date': '2026-12-03',
          'kind': 'exercise',
          'slot': '',
          'content': '临时运动',
          'calories': 0,
          'detail': '动感单车40分钟≈320，拉伸10分钟≈30，合计350',
          'items': null,
          'source': 'qq_bot',
        },
        {
          'id': 'meal-1',
          'date': '2026-12-03',
          'kind': 'meal',
          'slot': 'dinner',
          'content': '清蒸鱼配米饭',
          'calories': 480,
          'protein': 35,
          'carbs': 55,
          'fat': 12,
          'source': 'qq_bot',
        },
      ]);

      try {
        SharedPreferences.setMockInitialValues({
          'cloud_sync_token': 'mock-jwt',
          'cloud_sync_username': 'colorh',
        });
        await sync.init();
        sync.httpClientAdapterForTest = mockAdapter;

        final recordProvider = RecordProvider(StorageService.instance);
        final count = await sync.syncInboxToLocal(recordProvider, ackOnServer: true);
        expect(count, 3);

        final entries = recordProvider.store.dayEntries['2026-12-03']!;
        expect(entries.length, 3);

        final exEntries = entries.where((e) => e.kind == 'exercise').toList();
        expect(exEntries.length, 2);
        expect(exEntries.every((e) => !e.isPlan && e.source == 'qq_bot'), isTrue);
        expect(exEntries[0].calories, 350);
        expect(exEntries[0].items?.length, 2);

        // ex-2 通过 detail 文本兜底解析 items、合计热量与标题
        expect(exEntries[1].calories, 350);
        expect(exEntries[1].items?.length, 2);
        expect(exEntries[1].content, '动感单车、拉伸');

        final mealEntry = entries.firstWhere((e) => e.kind == 'meal');
        expect(mealEntry.slot, 'dinner');
        expect(mealEntry.calories, 480);

        // 即使以 ackOnServer=false 再次拉取同一批数据，也会命中本地内容与热量去重
        final dupCount = await sync.syncInboxToLocal(recordProvider, ackOnServer: false);
        expect(dupCount, 0);
        expect(recordProvider.store.dayEntries['2026-12-03']!.length, 3);
      } finally {
        sync.httpClientAdapterForTest = oldAdapter;
        await sync.logout();
      }
    });

    test('deferAck 模式下先不发送 ack，仅在显式 ackInboxEntries 成功后才记录已消费', () async {
      final sync = SyncService();
      final oldAdapter = sync.httpClientAdapterForTest;
      final mockAdapter = _MockInboxAdapter([
        {
          'id': 'defer-1',
          'date': '2026-12-24',
          'kind': 'meal',
          'slot': 'breakfast',
          'content': '水煮鸡蛋白',
          'calories': 34,
          'protein': 7,
          'carbs': 1,
          'fat': 0,
          'source': 'qq_bot',
        },
      ]);

      try {
        SharedPreferences.setMockInitialValues({
          'cloud_sync_token': 'mock-jwt',
          'cloud_sync_username': 'colorh',
        });
        await sync.init();
        sync.httpClientAdapterForTest = mockAdapter;

        final recordProvider = RecordProvider(StorageService.instance);
        final ackIds = <String>[];
        final count = await sync.syncInboxToLocal(
          recordProvider,
          ackOnServer: true,
          deferAck: true,
          collectedAckIds: ackIds,
        );

        expect(count, 1);
        expect(ackIds, ['defer-1']);
        // 延迟 ack 模式下，拉取完成时绝不能提前发起 /ack
        expect(mockAdapter.ackCalls, isEmpty);

        // 若 ack 请求失败，本地也不得写入已处理 ID
        mockAdapter.ackStatusCode = 500;
        final failAck = await sync.ackInboxEntries(ackIds);
        expect(failAck, isFalse);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getStringList('cloud_sync_processed_inbox_ids'), isNull);

        // 若 ack 请求成功，本地才记录已处理 ID
        mockAdapter.ackStatusCode = 200;
        final okAck = await sync.ackInboxEntries(ackIds);
        expect(okAck, isTrue);
        expect(prefs.getStringList('cloud_sync_processed_inbox_ids'), contains('defer-1'));
      } finally {
        sync.httpClientAdapterForTest = oldAdapter;
        await sync.logout();
      }
    });

    test('resetPassword 透传参数并正确解析成功与错误响应', () async {
      final sync = SyncService();
      final oldAdapter = sync.httpClientAdapterForTest;
      final mockAdapter = _MockInboxAdapter([]);

      try {
        await sync.init();
        sync.httpClientAdapterForTest = mockAdapter;

        final okRes = await sync.resetPassword(
          username: 'colorh',
          code: '123456',
          newPassword: 'newStrongPassword',
        );
        expect(okRes['success'], isTrue);
        expect(mockAdapter.lastResetPayload, {
          'username': 'colorh',
          'code': '123456',
          'newPassword': 'newStrongPassword',
        });

        mockAdapter.resetPasswordStatusCode = 400;
        mockAdapter.resetPasswordResponse = {
          'error': {'code': 'INVALID_RESET_CODE', 'message': '用户名或验证码无效或已过期'},
        };
        final errRes = await sync.resetPassword(
          username: 'colorh',
          code: '000000',
          newPassword: 'newStrongPassword',
        );
        expect(errRes['success'], isFalse);
        expect(errRes['code'], 'INVALID_RESET_CODE');
        expect(errRes['message'], '用户名或验证码无效或已过期');
      } finally {
        sync.httpClientAdapterForTest = oldAdapter;
      }
    });
  });
}
