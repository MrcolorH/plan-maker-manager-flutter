import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/onboarding.dart';
import '../models/records.dart';
import '../models/settings.dart';
import '../providers/onboarding_provider.dart';
import '../providers/plan_provider.dart';
import '../providers/preset_provider.dart';
import '../providers/record_provider.dart';
import '../providers/settings_provider.dart';
import '../providers/usage_provider.dart';
import '../utils/calorie_utils.dart';
import 'ai_service.dart';
import 'backup_service.dart';
import 'storage_service.dart';


/// 云端账号与收件箱同步服务 (单例，支持一主多从角色状态通知)
class SyncService extends ChangeNotifier {
  static final SyncService _instance = SyncService._internal();
  factory SyncService() => _instance;
  SyncService._internal();

  static const String _keyServerUrl = 'cloud_sync_server_url';
  static const String _keyToken = 'cloud_sync_token';
  static const String _keyUsername = 'cloud_sync_username';
  static const String _keyLastSyncAt = 'cloud_sync_last_at';
  static const String _keyProcessedInboxIds = 'cloud_sync_processed_inbox_ids';
  static const String _keyDeviceId = 'cloud_sync_device_id';
  static const String _keyDeviceName = 'cloud_sync_device_name';
  static const String _keyIsPrimary = 'cloud_sync_is_primary';
  static const String _keyPrimaryDeviceId = 'cloud_sync_primary_device_id';
  static const String _keyPrimaryDeviceName = 'cloud_sync_primary_device_name';
  static const String _keyPrimaryEpoch = 'cloud_sync_primary_epoch';
  static const String _keyLocalVersion = 'cloud_sync_local_version';
  static const String _keyInitialAligned = 'cloud_sync_initial_aligned';
  static const String _keyDirty = 'cloud_sync_dirty';

  // 默认指向正式公网入口（Sakura FRP -> 本地统一 HTTPS 网关 -> 知轻同步服务）
  static const String defaultServerUrl = 'https://frp.zhiqing.fun:53262';

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );

  @visibleForTesting
  HttpClientAdapter get httpClientAdapterForTest => _dio.httpClientAdapter;

  @visibleForTesting
  set httpClientAdapterForTest(HttpClientAdapter adapter) {
    _dio.httpClientAdapter = adapter;
  }

  String? _token;
  String? _username;
  String _serverUrl = defaultServerUrl;
  int _lastSyncAt = 0;
  String? lastSyncError;

  String _deviceId = '';
  String _deviceName = '知轻手机客户端';
  bool _isPrimary = true;
  String? _primaryDeviceId;
  String? _primaryDeviceName;
  int _primaryEpoch = 0;
  int _localVersion = 0;
  bool _initialAligned = false;
  bool _dirty = false;

  // 客户端已消费信箱 ID 集合 (内存 + 本地持久化，实现强幂等防重)
  final Set<String> _processedInboxIds = {};

  // 同步任务活跃 Future 锁 (单例防抖，并发时合并为一个请求)
  Future<int>? _activeSyncFuture;

  bool get isLoggedIn => _token != null && _token!.isNotEmpty;
  String? get currentUsername => _username;
  String get serverUrl => _serverUrl;
  int get lastSyncAt => _lastSyncAt;

  String get deviceId => _deviceId;
  String get deviceName => _deviceName;
  bool get isPrimary => _isPrimary;
  bool get isReadonlyReplica => isLoggedIn && !_isPrimary;
  bool get canWriteLocalData => !isLoggedIn || _isPrimary;
  String? get primaryDeviceId => _primaryDeviceId;
  String? get primaryDeviceName => _primaryDeviceName;
  int get primaryEpoch => _primaryEpoch;
  int get localVersion => _localVersion;
  bool get initialAligned => _initialAligned;
  bool get hasDirtyChanges => _dirty;

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _serverUrl = prefs.getString(_keyServerUrl) ?? defaultServerUrl;
    _token = prefs.getString(_keyToken);
    _username = prefs.getString(_keyUsername);
    _lastSyncAt = prefs.getInt(_keyLastSyncAt) ?? 0;

    var savedDeviceId = prefs.getString(_keyDeviceId);
    if (savedDeviceId == null || savedDeviceId.trim().isEmpty) {
      savedDeviceId = _generateUuidV4();
      await prefs.setString(_keyDeviceId, savedDeviceId);
    }
    _deviceId = savedDeviceId;

    var savedDeviceName = prefs.getString(_keyDeviceName);
    if (savedDeviceName == null || savedDeviceName.trim().isEmpty) {
      savedDeviceName = _defaultDeviceName();
      await prefs.setString(_keyDeviceName, savedDeviceName);
    }
    _deviceName = savedDeviceName;

    _isPrimary = prefs.getBool(_keyIsPrimary) ?? true;
    _primaryDeviceId = prefs.getString(_keyPrimaryDeviceId);
    _primaryDeviceName = prefs.getString(_keyPrimaryDeviceName);
    _primaryEpoch = prefs.getInt(_keyPrimaryEpoch) ?? 0;
    _localVersion = prefs.getInt(_keyLocalVersion) ?? 0;
    _initialAligned = prefs.getBool(_keyInitialAligned) ?? false;
    _dirty = prefs.getBool(_keyDirty) ?? false;

    _processedInboxIds.clear();
    final savedIds = prefs.getStringList(_keyProcessedInboxIds);
    if (savedIds != null) {
      _processedInboxIds.addAll(savedIds);
    }
    notifyListeners();
  }

  static String _generateUuidV4() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    final b = bytes.map(hex).toList();
    return '${b[0]}${b[1]}${b[2]}${b[3]}-${b[4]}${b[5]}-${b[6]}${b[7]}-${b[8]}${b[9]}-${b[10]}${b[11]}${b[12]}${b[13]}${b[14]}${b[15]}';
  }

  static String _defaultDeviceName() {
    try {
      if (Platform.isAndroid) return 'Android 手机';
      if (Platform.isIOS) return 'iPhone / iPad';
      if (Platform.isMacOS) return 'Mac 客户端';
      if (Platform.isWindows) return 'Windows 客户端';
    } catch (_) {}
    return '知轻客户端';
  }

  Future<void> setDeviceName(String name) async {
    final clean = name.trim();
    if (clean.isEmpty) return;
    _deviceName = clean;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyDeviceName, clean);
    notifyListeners();
  }

  Future<void> updateRoleState({
    bool? isPrimary,
    String? primaryDeviceId,
    String? primaryDeviceName,
    int? primaryEpoch,
    int? localVersion,
    bool? initialAligned,
    bool? dirty,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (isPrimary != null) {
      _isPrimary = isPrimary;
      await prefs.setBool(_keyIsPrimary, isPrimary);
    }
    if (primaryDeviceId != null) {
      _primaryDeviceId = primaryDeviceId;
      await prefs.setString(_keyPrimaryDeviceId, primaryDeviceId);
    }
    if (primaryDeviceName != null) {
      _primaryDeviceName = primaryDeviceName;
      await prefs.setString(_keyPrimaryDeviceName, primaryDeviceName);
    }
    if (primaryEpoch != null) {
      _primaryEpoch = primaryEpoch;
      await prefs.setInt(_keyPrimaryEpoch, primaryEpoch);
    }
    if (localVersion != null) {
      _localVersion = localVersion;
      await prefs.setInt(_keyLocalVersion, localVersion);
    }
    if (initialAligned != null) {
      _initialAligned = initialAligned;
      await prefs.setBool(_keyInitialAligned, initialAligned);
    }
    if (dirty != null) {
      _dirty = dirty;
      await prefs.setBool(_keyDirty, dirty);
    }
    notifyListeners();
  }

  Future<void> _saveProcessedInboxIds() async {
    final prefs = await SharedPreferences.getInstance();
    final list = _processedInboxIds.toList();
    if (list.length > 500) {
      list.removeRange(0, list.length - 500);
    }
    await prefs.setStringList(_keyProcessedInboxIds, list);
  }

  Future<void> setServerUrl(String url) async {
    _serverUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyServerUrl, _serverUrl);
  }

  /// 一键检测云端微服务连接健康度
  Future<Map<String, dynamic>> testConnection() async {
    try {
      final res = await _dio.get(
        '$_serverUrl/health',
        options: Options(
          receiveTimeout: const Duration(seconds: 5),
          sendTimeout: const Duration(seconds: 5),
        ),
      );
      if (res.statusCode == 200) {
        return {'success': true, 'message': '云端微服务与安全隧道畅通 ✅'};
      }
      return {'success': false, 'message': '服务响应异常 (HTTP ${res.statusCode}) ⚠️'};
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) {
        return {'success': false, 'message': '接口不存在 (404)，请检查地址是否为 $defaultServerUrl ❌'};
      }
      if (e.response?.statusCode == 530) {
        return {'success': false, 'message': '隧道未就绪 (530)，请确认电脑端网关服务已开启 ❌'};
      }
      return {'success': false, 'message': '连接失败 (${e.response?.statusCode ?? e.type.name}) ❌'};
    } catch (e) {
      return {'success': false, 'message': '探测异常: $e'};
    }
  }

  /// 账号注册 (需有效邀请码)
  Future<Map<String, dynamic>> register({
    required String username,
    required String password,
    required String inviteCode,
  }) async {
    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/auth/register',
        data: {
          'username': username,
          'password': password,
          'inviteCode': inviteCode,
        },
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = res.data as Map;
        await _saveAuth(data['token'] as String, username);
        return {'success': true};
      }
      return {'success': false, 'message': '注册失败'};
    } on DioException catch (e) {
      return _handleDioError(e);
    }
  }

  /// 账号登录
  Future<Map<String, dynamic>> login({
    required String username,
    required String password,
  }) async {
    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/auth/login',
        data: {
          'username': username,
          'password': password,
        },
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = res.data as Map;
        await _saveAuth(data['token'] as String, username);
        return {'success': true};
      }
      return {'success': false, 'message': '登录失败'};
    } on DioException catch (e) {
      return _handleDioError(e);
    }
  }

  /// 通过已绑定 QQ（萌萌下发的一次性 6 位验证码）重置密码
  Future<Map<String, dynamic>> resetPassword({
    required String username,
    required String code,
    required String newPassword,
  }) async {
    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/auth/reset-password',
        data: {
          'username': username,
          'code': code,
          'newPassword': newPassword,
        },
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = Map<String, dynamic>.from(res.data as Map);
        return {
          'success': true,
          'username': data['username']?.toString() ?? username,
          'message': data['message']?.toString() ?? '密码重置成功，请使用新密码登录',
        };
      }
      return {'success': false, 'message': '重置密码失败'};
    } on DioException catch (e) {
      return _handleDioError(e);
    } catch (e) {
      return {'success': false, 'message': '重置密码异常: $e'};
    }
  }

  /// 退出登录
  Future<void> logout() async {
    _token = null;
    _username = null;
    _isPrimary = true;
    _primaryDeviceId = null;
    _primaryDeviceName = null;
    _primaryEpoch = 0;
    _localVersion = 0;
    _initialAligned = false;
    _dirty = false;
    _processedInboxIds.clear();

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyToken);
    await prefs.remove(_keyUsername);
    await prefs.remove(_keyIsPrimary);
    await prefs.remove(_keyPrimaryDeviceId);
    await prefs.remove(_keyPrimaryDeviceName);
    await prefs.remove(_keyPrimaryEpoch);
    await prefs.remove(_keyLocalVersion);
    await prefs.remove(_keyInitialAligned);
    await prefs.remove(_keyDirty);
    await prefs.remove(_keyProcessedInboxIds);
    notifyListeners();
  }

  /// 轻量级探测云端同步状态（不拉取大 payload）
  Future<Map<String, dynamic>> fetchSyncStatus() async {
    if (!isLoggedIn) return {'success': false, 'message': '请先登录云端账号'};
    try {
      final res = await _dio.get(
        '$_serverUrl/api/v1/sync/status',
        options: _authOptions(),
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = Map<String, dynamic>.from(res.data as Map);
        return {'success': true, ...data};
      }
      return {'success': false, 'message': '获取云端状态失败'};
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) await logout();
      return _handleDioError(e);
    } catch (e) {
      return {'success': false, 'message': '探测状态异常: $e'};
    }
  }

  /// 声明 / 切换本机为主设备
  Future<Map<String, dynamic>> claimPrimary({int? expectedVersion}) async {
    if (!isLoggedIn) return {'success': false, 'message': '请先登录云端账号'};
    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/sync/claim-primary',
        data: {
          'deviceId': _deviceId,
          'deviceName': _deviceName,
          if (expectedVersion != null) 'expectedVersion': expectedVersion,
        },
        options: _authOptions(),
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = Map<String, dynamic>.from(res.data as Map);
        await updateRoleState(
          isPrimary: true,
          primaryDeviceId: data['primaryDeviceId'] as String? ?? _deviceId,
          primaryDeviceName: data['primaryDeviceName'] as String? ?? _deviceName,
          primaryEpoch: (data['primaryEpoch'] as num?)?.toInt() ?? _primaryEpoch,
          localVersion: (data['snapshotVersion'] as num?)?.toInt() ?? _localVersion,
          initialAligned: true,
        );
        return {'success': true, ...data};
      }
      return {'success': false, 'message': '切换主设备失败'};
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) await logout();
      return _handleDioError(e);
    } catch (e) {
      return {'success': false, 'message': '切换主设备异常: $e'};
    }
  }

  /// 获取 6 位 QQ 绑定配对码 (5分钟有效)
  Future<Map<String, dynamic>> getQqBindCode() async {
    if (!isLoggedIn) return {'success': false, 'message': '请先登录知轻云端账号'};
    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/account/qq-bind-code',
        options: _authOptions(),
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = res.data as Map;
        return {
          'success': true,
          'code': data['code'],
          'expiresIn': data['expiresIn'],
          'tip': data['tip']
        };
      }
      return {'success': false, 'message': '生成绑定码失败'};
    } on DioException catch (e) {
      return _handleDioError(e);
    }
  }

  /// 拉取收件箱并自动注入本地打卡事实源 (核心无感同步方法)
  /// [ackOnServer]：主设备为 true（正式消费并通知服务端）；只读从设备为 false（仅本地临时叠加预览）
  /// [deferAck]：为 true 时仅把待确认 ID 填入 [collectedAckIds]，由调用方在快照上传成功后调用 [ackInboxEntries]
  Future<int> syncInboxToLocal(
    RecordProvider recordProvider, {
    AiConfig? aiConfig,
    UserProfile? userProfile,
    void Function(Map<String, dynamic>)? onUsage,
    bool ackOnServer = true,
    bool deferAck = false,
    List<String>? collectedAckIds,
  }) {
    if (!isLoggedIn) return Future.value(0);

    // 并发合并互斥锁：如果当前已有同步任务正在进行中，直接复用同一个 Future，杜绝并发竞争与重复拉取
    if (_activeSyncFuture != null) {
      return _activeSyncFuture!;
    }

    final future = _doSyncInboxToLocal(
      recordProvider,
      aiConfig: aiConfig,
      userProfile: userProfile,
      onUsage: onUsage,
      ackOnServer: ackOnServer,
      deferAck: deferAck,
      collectedAckIds: collectedAckIds,
    );
    _activeSyncFuture = future;
    return future.whenComplete(() {
      _activeSyncFuture = null;
    });
  }

  /// 向服务端正式确认收件箱条目已消费，仅在确认成功后才写入本地已处理集合
  Future<bool> ackInboxEntries(List<String> ids) async {
    if (!isLoggedIn || ids.isEmpty) return false;
    final uniqueIds = ids.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) return false;

    try {
      final res = await _dio.post(
        '$_serverUrl/api/v1/inbox/ack',
        data: {'ids': uniqueIds, 'deviceId': _deviceId},
        options: _authOptions(),
      );
      if (res.statusCode == 200) {
        _processedInboxIds.addAll(uniqueIds);
        await _saveProcessedInboxIds();
        return true;
      }
      return false;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        await logout();
      } else {
        final err = _handleDioError(e);
        if (err['code'] == 'PRIMARY_CHANGED') {
          await updateRoleState(
            isPrimary: false,
            primaryDeviceId: err['primaryDeviceId'] as String?,
            primaryDeviceName: err['primaryDeviceName'] as String?,
            primaryEpoch: (err['primaryEpoch'] as num?)?.toInt(),
          );
        }
      }
      debugPrint('[SyncService] 确认消费收件箱异常: $e');
      return false;
    } catch (e) {
      debugPrint('[SyncService] 确认消费收件箱异常: $e');
      return false;
    }
  }

  Future<int> _doSyncInboxToLocal(
    RecordProvider recordProvider, {
    AiConfig? aiConfig,
    UserProfile? userProfile,
    void Function(Map<String, dynamic>)? onUsage,
    bool ackOnServer = true,
    bool deferAck = false,
    List<String>? collectedAckIds,
  }) async {
    try {
      final res = await _dio.get(
        '$_serverUrl/api/v1/inbox/pending',
        options: _authOptions(),
      );

      if (res.statusCode != 200 || res.data is! Map) return 0;
      final entriesData = (res.data as Map)['entries'] as List?;
      if (entriesData == null || entriesData.isEmpty) return 0;

      final ackIds = <String>[];
      int newlyAddedCount = 0;

      for (final raw in entriesData) {
        if (raw is! Map) continue;
        final item = Map<String, dynamic>.from(raw);
        final id = item['id'] as String;
        final date = item['date'] as String;
        final rawKind = (item['kind'] as String? ?? '').toLowerCase().trim();
        final kind = rawKind == 'exercise' ? 'exercise' : 'meal';
        final isExercise = kind == 'exercise';

        String content = item['content'] as String? ?? (isExercise ? '临时运动' : '餐品打卡');
        int calories = (item['calories'] as num?)?.round() ?? 0;
        int? protein = isExercise ? null : (item['protein'] as num?)?.round();
        int? carbs = isExercise ? null : (item['carbs'] as num?)?.round();
        int? fat = isExercise ? null : (item['fat'] as num?)?.round();
        final slot = isExercise ? '' : (item['slot'] as String? ?? 'lunch');
        final detail = item['detail'] as String?;

        // 1. 本地信箱 ID 幂等去重检查：仅在正式消费模式启用
        if (ackOnServer && _processedInboxIds.contains(id)) {
          ackIds.add(id);
          continue;
        }

        final existingEntries = recordProvider.store.dayEntries[date] ?? [];
        bool matchesExisting(String checkContent, int checkCalories) {
          final firstLine = checkContent.split('\n').first.trim();
          return existingEntries.any((e) {
            final isQqSynced = e.source == 'qq_bot' || (e.isPlan && e.detached && e.note.contains('QQ机器人'));
            if (!isQqSynced || e.kind != kind) return false;
            if (!isExercise && e.slot != slot) return false;
            return e.calories == checkCalories &&
                (e.content == checkContent || (firstLine.isNotEmpty && e.content.contains(firstLine)));
          });
        }

        // 2. 前置快速去重：若服务端已给出完整标题与热量且命中本地已存在记录，跳过后续 AI/文本兜底
        final hasResolvedMeta = calories > 0 && content != '餐品打卡' && content != '临时运动' && !content.endsWith('打卡');
        if (hasResolvedMeta && matchesExisting(content, calories)) {
          if (ackOnServer) {
            if (!deferAck) _processedInboxIds.add(id);
            ackIds.add(id);
          }
          continue;
        }

        List<FoodBreakdownItem>? breakdownItems;
        if (item['items'] is List) {
          breakdownItems = (item['items'] as List)
              .map((e) => e is Map ? FoodBreakdownItem.fromJson(Map<String, dynamic>.from(e)) : null)
              .whereType<FoodBreakdownItem>()
              .toList();
        }

        // 若云端信箱尚未解析出明细项 (breakdownItems 为空) 且手机端配置了 AI 服务，在客户端套用提示词进行容灾转换
        final bool needClientAiParse = (breakdownItems == null || breakdownItems.isEmpty || calories <= 0) &&
            aiConfig != null &&
            AiService.instance.hasConfig(aiConfig) &&
            detail != null &&
            detail.trim().length > 15;

        if (needClientAiParse) {
          try {
            if (isExercise) {
              final wd = weightForDate(recordProvider.store, date);
              final aiRes = await AiService.instance.estimateBurn(
                aiConfig,
                detail,
                weight: wd ?? userProfile?.weight,
                gender: (userProfile?.complete ?? false) ? userProfile!.gender : null,
                age: (userProfile?.complete ?? false) ? userProfile!.age : null,
                height: (userProfile?.complete ?? false) ? userProfile!.height : null,
                onUsage: onUsage,
              );
              final aiCal = aiRes['calories'] as int? ?? 0;
              if (aiCal > 0) {
                calories = aiCal;
                final aiName = aiRes['name'] as String?;
                if (aiName != null && aiName.isNotEmpty && aiName != '运动') {
                  content = aiName;
                }
                final aiItems = aiRes['items'] as List<FoodBreakdownItem>?;
                if (aiItems != null && aiItems.isNotEmpty) {
                  breakdownItems = aiItems;
                }
              }
            } else {
              final aiRes = await AiService.instance.queryCalorie(
                aiConfig,
                detail,
                onUsage: onUsage,
              );
              final aiCal = aiRes['calories'] as int? ?? 0;
              if (aiCal != 0) {
                calories = aiCal;
                protein = aiRes['protein'] as int? ?? protein;
                carbs = aiRes['carbs'] as int? ?? carbs;
                fat = aiRes['fat'] as int? ?? fat;
                final aiName = aiRes['name'] as String?;
                if (aiName != null && aiName.isNotEmpty && aiName != '食物') {
                  content = aiName;
                }
                final aiItems = aiRes['items'] as List<FoodBreakdownItem>?;
                if (aiItems != null && aiItems.isNotEmpty) {
                  breakdownItems = aiItems;
                }
              }
            }
          } catch (e) {
            debugPrint('[SyncService] 客户端 AI 转换兜底异常: $e');
          }
        }

        // 统一双重兜底：若未能解出 items 但有 detail 文本，在客户端使用知轻一致的 AiService 规则进行整段文案解析
        if ((breakdownItems == null || breakdownItems.isEmpty) && detail != null && detail.isNotEmpty) {
          final parsed = AiService.parseBreakdownFromText(detail);
          if (parsed.isNotEmpty) {
            breakdownItems = parsed;
          }
        }

        // 统一宏量营养素双重兜底（仅饮食条目适用）
        if (!isExercise &&
            (protein == null || protein == 0) &&
            (carbs == null || carbs == 0) &&
            (fat == null || fat == 0) &&
            detail != null &&
            detail.isNotEmpty) {
          final pMatch = RegExp(r'(?:蛋白质|蛋白|P)\s*[:：约约为\s]*(\d+(?:\.\d+)?)\s*g?', caseSensitive: false).firstMatch(detail);
          if (pMatch != null) protein = double.tryParse(pMatch.group(1) ?? '')?.round();
          final cMatch = RegExp(r'(?:碳水化合物|碳水|C)\s*[:：约约为\s]*(\d+(?:\.\d+)?)\s*g?', caseSensitive: false).firstMatch(detail);
          if (cMatch != null) carbs = double.tryParse(cMatch.group(1) ?? '')?.round();
          final fMatch = RegExp(r'(?:脂肪|油脂|F)\s*[:：约约为\s]*(\d+(?:\.\d+)?)\s*g?', caseSensitive: false).firstMatch(detail);
          if (fMatch != null) fat = double.tryParse(fMatch.group(1) ?? '')?.round();
        }

        // 若总热量为 0 或未解析，而 breakdownItems 存在，自动计算合计
        if (calories <= 0 && breakdownItems != null && breakdownItems.isNotEmpty) {
          calories = breakdownItems.fold<int>(0, (sum, it) => sum + it.calories);
        }

        // 若标题依然是通用占位词且有具体明细项，提炼所有明细名称作为兜底标题
        if ((content == '餐品打卡' || content == '临时运动' || content.endsWith('打卡')) &&
            breakdownItems != null &&
            breakdownItems.isNotEmpty) {
          final names = breakdownItems.map((e) => e.name).where((n) => n.isNotEmpty).join('、');
          if (names.isNotEmpty) {
            content = names;
          }
        }

        // 3. 解析兜底后的最终幂等去重检查（防止原始热量/标题为占位符的条目在预览模式下重复入库）
        if (matchesExisting(content, calories)) {
          if (ackOnServer) {
            if (!deferAck) _processedInboxIds.add(id);
            ackIds.add(id);
          }
          continue;
        }

        // 调用本地 RecordProvider 原生录入（运动一律新增为临时练；饮食按餐次核销/加餐）
        if (isExercise) {
          await recordProvider.importExternalExerciseEntry(
            date,
            content: content,
            calories: calories,
            detail: detail,
            items: breakdownItems,
            source: 'qq_bot',
          );
        } else {
          await recordProvider.importExternalMealEntry(
            date,
            slot: slot,
            content: content,
            calories: calories,
            protein: protein,
            carbs: carbs,
            fat: fat,
            detail: detail,
            items: breakdownItems,
            source: 'qq_bot',
          );
        }

        if (ackOnServer) {
          if (!deferAck) _processedInboxIds.add(id);
          ackIds.add(id);
        }
        newlyAddedCount++;
      }

      // 批量向服务端确认已消费 (仅主设备执行)
      // - deferAck=true：交由 CloudAutoSyncService 在快照上传成功后显式调用 ackInboxEntries，杜绝“已消费但快照未更新”
      // - deferAck=false：直接等待 ack 成功并持久化本地已处理 ID 集合
      if (ackOnServer && ackIds.isNotEmpty) {
        if (deferAck) {
          collectedAckIds?.addAll(ackIds);
        } else {
          await ackInboxEntries(ackIds);
        }
      }

      _lastSyncAt = DateTime.now().millisecondsSinceEpoch;
      lastSyncError = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_keyLastSyncAt, _lastSyncAt);

      return newlyAddedCount;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        lastSyncError = '登录凭据已失效，请重新登录';
        await logout();
      } else if (e.response?.statusCode == 404) {
        lastSyncError = '同步接口不存在 (404)，请检查服务器地址是否为 $defaultServerUrl';
      } else if (e.response?.statusCode == 530) {
        lastSyncError = '隧道离线 (530)，微服务重连中';
      } else {
        lastSyncError = '网络请求异常 (${e.response?.statusCode ?? e.type.name})';
      }
      return 0;
    } catch (e) {
      lastSyncError = '同步异常: $e';
      return 0;
    }
  }

  /// 上传全量快照备份至云端 (带主设备鉴权与版本号乐观锁)
  Future<Map<String, dynamic>> uploadSnapshot({
    required Map<String, dynamic> payload,
    String? deviceName,
    String? reason,
    int? baseVersion,
    bool isAutoSync = false,
  }) async {
    if (!isLoggedIn) return {'success': false, 'message': '请先登录云端账号'};
    try {
      final res = await _dio.put(
        '$_serverUrl/api/v1/sync/snapshot',
        data: {
          'payload': payload,
          'deviceId': _deviceId,
          'deviceName': deviceName ?? _deviceName,
          'clientUpdatedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'reason': reason ?? (isAutoSync ? 'auto_sync' : 'manual_backup'),
          if (baseVersion != null) 'baseVersion': baseVersion,
          'isAutoSync': isAutoSync,
        },
        options: _authOptions(),
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = res.data as Map;
        final newVer = (data['version'] as num?)?.toInt();
        final serverAt = (data['serverUpdatedAt'] as num?)?.toInt();
        if (serverAt != null) {
          _lastSyncAt = serverAt * 1000;
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt(_keyLastSyncAt, _lastSyncAt);
        }
        await updateRoleState(
          localVersion: newVer ?? _localVersion,
          initialAligned: true,
          dirty: false,
        );
        return {
          'success': true,
          'version': newVer,
          'message': data['message'] ?? '云端备份成功',
        };
      }
      return {'success': false, 'message': '备份失败'};
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) await logout();
      final err = _handleDioError(e);
      if (err['code'] == 'PRIMARY_CHANGED') {
        await updateRoleState(
          isPrimary: false,
          primaryDeviceId: err['primaryDeviceId'] as String?,
          primaryDeviceName: err['primaryDeviceName'] as String?,
          primaryEpoch: (err['primaryEpoch'] as num?)?.toInt(),
        );
      }
      return err;
    } catch (e) {
      return {'success': false, 'message': '备份异常: $e'};
    }
  }

  /// 从云端拉取全量快照数据
  Future<Map<String, dynamic>> fetchSnapshot() async {
    if (!isLoggedIn) return {'success': false, 'message': '请先登录云端账号'};
    try {
      final res = await _dio.get(
        '$_serverUrl/api/v1/sync/snapshot',
        options: _authOptions(),
      );
      if (res.statusCode == 200 && res.data is Map) {
        final data = res.data as Map;
        final ver = (data['version'] as num?)?.toInt() ?? _localVersion;
        final pId = data['primaryDeviceId'] as String?;
        final pName = data['primaryDeviceName'] as String?;
        final pEpoch = (data['primaryEpoch'] as num?)?.toInt();
        await updateRoleState(
          isPrimary: pId == null ? _isPrimary : (pId == _deviceId),
          primaryDeviceId: pId,
          primaryDeviceName: pName,
          primaryEpoch: pEpoch,
          localVersion: ver,
          initialAligned: true,
          dirty: false,
        );
        return {
          'success': true,
          'payload': data['payload'],
          'version': ver,
          'serverUpdatedAt': data['serverUpdatedAt'],
          'deviceName': data['deviceName'],
          'primaryDeviceId': pId,
          'primaryDeviceName': pName,
        };
      }
      return {'success': false, 'message': '未获取到云端快照'};
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) await logout();
      return _handleDioError(e);
    } catch (e) {
      return {'success': false, 'message': '获取快照异常: $e'};
    }
  }

  /// 将云端快照 payload 安全落地到本地各 Provider（自动保留本机 AI API Key 与主题）
  Future<({bool ok, String? error})> applySnapshotPayloadToProviders({
    required dynamic payload,
    required PlanProvider plan,
    required RecordProvider record,
    required SettingsProvider settings,
    required OnboardingProvider onboarding,
    required UsageProvider usage,
    PresetProvider? preset,
  }) async {
    final rawText = payload is String ? payload : jsonEncode(payload);
    final parseRes = BackupService.instance.parseBackupText(rawText);
    if (!parseRes.ok || parseRes.data == null) {
      return (ok: false, error: parseRes.error ?? '云端快照解析失败');
    }
    final data = parseRes.data!;
    await plan.replacePlan(data.planData);
    await record.replaceRecords(BackupLike(
      checkRecords: data.checkRecords,
      mealAdjust: data.mealAdjust,
      tempTasks: data.tempTasks,
      extraFoods: data.extraFoods,
      dayEntries: data.dayEntries,
      weightRecords: data.weightRecords,
    ));
    await settings.replaceSettings(data.settings);
    await onboarding.replaceOnboarding(data.onboardingState);
    usage.replaceUsage(data.apiUsage);
    if (data.userPresets.isNotEmpty) {
      await StorageService.instance.writeMap(StorageService.kUserPresets, data.userPresets);
    }
    if (data.userFoods.isNotEmpty) {
      await StorageService.instance.writeMap(StorageService.kUserFoods, data.userFoods);
    }
    preset?.refresh();
    return (ok: true, error: null);
  }

  Options _authOptions() {
    return Options(
      headers: {
        'Authorization': 'Bearer $_token',
      },
    );
  }

  Future<void> _saveAuth(String token, String username) async {
    _token = token;
    _username = username;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyToken, token);
    await prefs.setString(_keyUsername, username);
    notifyListeners();
  }

  Map<String, dynamic> _handleDioError(DioException e) {
    if (e.response?.data is Map) {
      final errObj = (e.response!.data as Map)['error'];
      if (errObj is Map) {
        return {
          'success': false,
          if (errObj['code'] != null) 'code': errObj['code'].toString(),
          if (errObj['message'] != null) 'message': errObj['message'].toString(),
          if (errObj['primaryDeviceId'] != null) 'primaryDeviceId': errObj['primaryDeviceId'],
          if (errObj['primaryDeviceName'] != null) 'primaryDeviceName': errObj['primaryDeviceName'],
          if (errObj['primaryEpoch'] != null) 'primaryEpoch': errObj['primaryEpoch'],
          if (errObj['snapshotVersion'] != null) 'snapshotVersion': errObj['snapshotVersion'],
        };
      }
    }
    return {'success': false, 'message': '网络连接失败，请检查服务地址或网络状态'};
  }
}
