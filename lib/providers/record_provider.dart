/// 打卡、加餐、当日调整与临时任务状态层（对应旧版 record.js）
/// 当日数据与整体计划分离：mealAdjust/tempTasks 只影响对应日期，不改动 plan
library;

import 'package:flutter/foundation.dart';

import '../models/plan_data.dart';
import '../models/records.dart';
import '../models/weight.dart';
import '../services/storage_service.dart';
import '../utils/date_utils.dart';
import '../utils/legacy_convert.dart';
import '../utils/plan_utils.dart';
import '../utils/verify_utils.dart';

class RecordProvider extends ChangeNotifier {
  final StorageService _storage;

  RecordStore store;

  RecordProvider(this._storage) : store = RecordStore.empty() {
    _load();
  }

  void _load() {
    store = RecordStore.fromJson({
      'checkRecords': _storage.readMap(StorageService.kCheckRecords),
      'extraFoods': _storage.readMap(StorageService.kExtraFoods),
      'mealAdjust': _storage.readMap(StorageService.kMealAdjust),
      'tempTasks': _storage.readMap(StorageService.kTempTasks),
      'dayEntries': _storage.readMap(StorageService.kDayEntries),
      'weightRecords': _storage.readMap(StorageService.kWeightRecords),
    });
    _prune();
    _migrateExtraFoods();
    _deduplicateAllDayEntries();
  }

  /// 智能清洗指定日期（或今日）的重复脏数据并自动固化
  bool cleanDuplicates(String date) {
    final list = store.dayEntries[date];
    if (list == null || list.isEmpty) return false;
    if (_deduplicateDayEntriesInPlace(date, list)) {
      _persistEntries();
      _persistCheck();
      notifyListeners();
      return true;
    }
    return false;
  }

  /// 扫描清洗存量脏数据：对所有日期快照执行去重合并，防止历史重复计划项残留
  void _deduplicateAllDayEntries() {
    var dirty = false;
    store.dayEntries.forEach((date, list) {
      if (_deduplicateDayEntriesInPlace(date, list)) {
        dirty = true;
      }
    });
    if (dirty) {
      _persistEntries();
      _persistCheck();
    }
  }

  Future<void> _persistAll() async {
    await _storage.writeMap(StorageService.kCheckRecords, store.checkRecords.map((d, m) => MapEntry(d, m.map((k, v) => MapEntry(k, v.toJson())))));
    await _storage.writeMap(StorageService.kExtraFoods, store.extraFoods);
    await _storage.writeMap(StorageService.kMealAdjust, store.mealAdjust.map((d, m) => MapEntry(d, m.map((k, v) => MapEntry(k, v.toJson())))));
    await _storage.writeMap(StorageService.kTempTasks, store.tempTasks.map((d, l) => MapEntry(d, l.map((e) => e.toJson()).toList())));
    await _persistEntries();
    await _persistWeights();
  }

  Future<void> _persistWeights() async {
    await _storage.writeMap(StorageService.kWeightRecords, store.weightRecords.toJson());
  }

  Future<void> _persistEntries() async {
    await _storage.writeMap(StorageService.kDayEntries, store.dayEntries.map((d, l) => MapEntry(d, l.map((e) => e.toJson()).toList())));
  }

  Future<void> _persistCheck() async {
    await _storage.writeMap(StorageService.kCheckRecords, store.checkRecords.map((d, m) => MapEntry(d, m.map((k, v) => MapEntry(k, v.toJson())))));
  }

  Future<void> _persistFoods() async {
    await _storage.writeMap(StorageService.kExtraFoods, store.extraFoods);
  }

  Future<void> _persistAdjust() async {
    await _storage.writeMap(StorageService.kMealAdjust, store.mealAdjust.map((d, m) => MapEntry(d, m.map((k, v) => MapEntry(k, v.toJson())))));
  }

  Future<void> _persistTemps() async {
    await _storage.writeMap(StorageService.kTempTasks, store.tempTasks.map((d, l) => MapEntry(d, l.map((e) => e.toJson()).toList())));
  }

  /// 只保留近 400 天数据，防止无限膨胀
  /// dayEntries（当日条目快照）**不参与裁剪**：历史固化是硬需求（F11 FR11.7）
  void _prune() {
    final limit = addDays(todayStr(), -400);
    var dirty = false;
    store.checkRecords.removeWhere((k, _) => k.compareTo(limit) < 0);
    store.extraFoods.removeWhere((k, _) => k.compareTo(limit) < 0);
    store.mealAdjust.removeWhere((k, _) => k.compareTo(limit) < 0);
    store.tempTasks.removeWhere((k, _) => k.compareTo(limit) < 0);
    // 保守处理：仅在确有删除时标记（简化：加载后总是持久化一次裁剪结果）
    dirty = true;
    if (dirty) _persistAll();
  }

  /// 一次性迁移：旧「加餐记录」并入「今日临时加餐」（两者语义合并后 extraFoods 不再使用）
  void _migrateExtraFoods() {
    if (store.extraFoods.isEmpty) return;
    final migrated = <String, List<TempTask>>{};
    store.extraFoods.forEach((date, list) {
      final tasks = <TempTask>[];
      for (final f in list) {
        if (f is! Map) continue;
        tasks.add(TempTask(
          id: f['id'] is String ? f['id'] as String : genId('t'),
          type: 'snack',
          name: f['name'] is String ? f['name'] as String : '加餐',
          time: f['at'] is String ? f['at'] as String : '12:00',
          calories: f['calories'] is num ? (f['calories'] as num).round() : 0,
          source: f['source'] is String ? f['source'] as String : 'manual',
        ));
      }
      if (tasks.isNotEmpty) {
        migrated[date] = [...(store.tempTasks[date] ?? []), ...tasks];
      }
    });
    if (migrated.isNotEmpty) {
      store.tempTasks.addAll(migrated);
      store.extraFoods.clear();
      _persistTemps();
      _persistFoods();
    }
  }

  // ---------- 打卡 ----------

  bool isChecked(String date, String type, String id) => store.isChecked(date, type, id);

  /// 打卡/取消打卡；返回打卡后的状态
  Future<bool> toggleCheck(String date, String type, String id) async {
    if (!store.checkRecords.containsKey(date)) {
      store.checkRecords[date] = {};
    }
    final key = '$type:$id';
    if (store.checkRecords[date]!.containsKey(key)) {
      store.checkRecords[date]!.remove(key);
    } else {
      store.checkRecords[date]![key] = CheckEntry(checkedAt: DateTime.now().millisecondsSinceEpoch);
    }
    notifyListeners();
    await _persistCheck();
    return store.isChecked(date, type, id);
  }

  // ---------- 加餐食物记录（旧版兼容，新入口走 tempTasks）----------

  List<dynamic> getExtraFoods(String date) => store.extraFoods[date] ?? [];

  int extraTotal(String date) {
    var total = 0;
    for (final f in (store.extraFoods[date] ?? [])) {
      if (f is Map && f['calories'] is num) total += (f['calories'] as num).round();
    }
    return total;
  }

  // ---------- 当日每餐实际热量覆盖（仅当天生效）----------

  AdjustEntry? getAdjust(String date, String type, String id) => store.getAdjust(date, type, id);

  /// val = { calories, note } 或 null（清除，恢复计划值）
  Future<void> setAdjust(String date, String type, String id, Map<String, dynamic>? val) async {
    if (!store.mealAdjust.containsKey(date)) {
      store.mealAdjust[date] = {};
    }
    final k = '$type:$id';
    if (val != null && val['calories'] is num) {
      store.mealAdjust[date]![k] = AdjustEntry(
        calories: (val['calories'] as num).round(),
        note: val['note'] is String ? val['note'] as String : '',
      );
    } else {
      store.mealAdjust[date]!.remove(k);
    }
    notifyListeners();
    await _persistAdjust();
  }

  // ---------- 临时任务（计划外记录，不改整体计划；支持今日与近 3 天补录）----------

  List<TempTask> getTempTasks(String date) => store.getTempTasks(date);

  Future<void> addTempTask(String date,
      {required String type, required String name, String? time, required int calories, String? source}) async {
    final isEx = type == 'exercise';
    if (!store.tempTasks.containsKey(date)) {
      store.tempTasks[date] = [];
    }
    store.tempTasks[date]!.add(TempTask(
      id: genId('t'),
      type: isEx ? 'exercise' : 'snack',
      name: name.isNotEmpty ? name : (isEx ? '临时运动' : '临时加餐'),
      time: (time != null && time.isNotEmpty) ? time : nowTimeStr(),
      calories: calories,
      source: source ?? 'manual',
    ));
    notifyListeners();
    await _persistTemps();
  }

  /// 删除临时任务（连同其打卡状态）
  Future<void> removeTempTask(String date, String id) async {
    final list = store.tempTasks[date];
    if (list != null) {
      list.removeWhere((t) => t.id == id);
    }
    store.checkRecords[date]?.remove('temp:$id');
    notifyListeners();
    await _persistTemps();
    await _persistCheck();
  }

  // ---------- 当日条目快照（F11：计划 = 模板，快照 = 事实）----------

  List<DayEntry> getDayEntries(String date) => store.dayEntries[date] ?? const [];

  /// 当天计划项 → 新建快照列表（不含归档，供 sync 使用）
  List<DayEntry> _instantiatePlan(String date, PlanData plan) {
    final tasks = getTasksForDate(plan, date);
    final out = <DayEntry>[];
    for (final m in tasks.meals) {
      out.add(DayEntry(
        id: m.id,
        kind: 'meal',
        slot: m.type,
        time: m.time,
        content: m.name,
        calories: m.calories,
        protein: m.protein,
        carbs: m.carbs,
        fat: m.fat,
        note: '',
        source: 'plan',
        planItemId: m.id,
      ));
    }
    for (final e in tasks.exercises) {
      out.add(DayEntry(
        id: e.id,
        kind: 'exercise',
        slot: '',
        time: e.time,
        content: e.name,
        calories: e.caloriesBurned,
        note: '',
        source: 'plan',
        planItemId: e.id,
      ));
    }
    return out;
  }

  bool _entriesEqual(List<DayEntry>? a, List<DayEntry>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_entryEq(a[i], b[i])) return false;
    }
    return true;
  }

  bool _entryEq(DayEntry a, DayEntry b) =>
      a.id == b.id &&
      a.kind == b.kind &&
      a.slot == b.slot &&
      a.time == b.time &&
      a.content == b.content &&
      a.calories == b.calories &&
      a.protein == b.protein &&
      a.carbs == b.carbs &&
      a.fat == b.fat &&
      a.note == b.note &&
      a.source == b.source &&
      a.planItemId == b.planItemId &&
      a.detached == b.detached &&
      a.caloriesDirty == b.caloriesDirty;

  /// 对单日条目快照执行就地去重合并：
  /// 1. 同一计划项（同 kind 且同 planItemId）在同一天有且仅能保留一条，多余重复项智能合并（保留打卡状态、损耗、手改热量、备注等事实）；
  /// 2. 当日已有某正餐餐次的有效计划项时，清理多余的未填写的空白正餐骨架；
  /// 返回是否有改动（有改动需落盘）。
  bool _deduplicateDayEntriesInPlace(String date, List<DayEntry> list) {
    if (list.length <= 1) return false;
    final seenPlanKeys = <String, int>{};
    final seenQqBotKeys = <String>{};
    final kept = <DayEntry>[];
    var changed = false;

    final hasPlanMealSlots = <String>{};
    for (final e in list) {
      if (e.isPlan && e.kind == 'meal' && e.slot.isNotEmpty) {
        hasPlanMealSlots.add(e.slot);
      }
    }

    for (final e in list) {
      // 场景 1：无内容且无热量的正餐空白骨架，且当天已有该餐次的日常计划快照 → 自动清理
      if (!e.isPlan &&
          e.kind == 'meal' &&
          e.slot != 'snack' &&
          e.content.trim().isEmpty &&
          e.calories == null &&
          hasPlanMealSlots.contains(e.slot)) {
        changed = true;
        continue;
      }

      // 场景 2：相同日常计划项快照重复 → 智能合并
      if (e.isPlan && e.planItemId.isNotEmpty) {
        final key = '${e.kind}:${e.planItemId}';
        if (seenPlanKeys.containsKey(key)) {
          final idx = seenPlanKeys[key]!;
          final existing = kept[idx];
          changed = true;

          final eChecked = isEntryChecked(date, e);
          final existChecked = isEntryChecked(date, existing);
          if (eChecked && !existChecked) {
            final kExist = checkKeyOf(existing);
            final kE = checkKeyOf(e);
            store.checkRecords[date] ??= {};
            store.checkRecords[date]![kExist] = store.checkRecords[date]![kE] ??
                CheckEntry(checkedAt: DateTime.now().millisecondsSinceEpoch);
          }
          final preferE = e.caloriesDirty ||
              (e.content.isNotEmpty && existing.content.isEmpty) ||
              (e.items != null && e.items!.isNotEmpty);

          kept[idx] = DayEntry(
            id: existing.id,
            kind: existing.kind,
            slot: existing.slot,
            time: (preferE && e.time.isNotEmpty) ? e.time : existing.time,
            content: (preferE && e.content.isNotEmpty) ? e.content : existing.content,
            calories: (preferE && e.caloriesDirty)
                ? e.calories
                : (existing.caloriesDirty ? existing.calories : e.calories),
            protein: (preferE && e.caloriesDirty)
                ? e.protein
                : (existing.caloriesDirty ? existing.protein : e.protein),
            carbs: (preferE && e.caloriesDirty)
                ? e.carbs
                : (existing.caloriesDirty ? existing.carbs : e.carbs),
            fat: (preferE && e.caloriesDirty)
                ? e.fat
                : (existing.caloriesDirty ? existing.fat : e.fat),
            note: e.note.isNotEmpty ? e.note : existing.note,
            source: 'plan',
            planItemId: existing.planItemId,
            detached: existing.detached && e.detached,
            caloriesDirty: existing.caloriesDirty || e.caloriesDirty,
            detail: (preferE && e.detail != null) ? e.detail : existing.detail,
            items: (preferE && e.items != null) ? e.items : existing.items,
          );
          continue;
        } else {
          seenPlanKeys[key] = kept.length;
          kept.add(e);
        }
      } else {
        // 场景 3：外部机器人/云端同步录入项 (source == 'qq_bot') 完全相同（同餐次、同内容、同热量）的重复脏数据 → 自动清洗去重
        if (e.source == 'qq_bot') {
          final firstLine = e.content.split('\n').first.trim();
          final qqKey = '${e.slot}:${e.calories}:${firstLine.isNotEmpty ? firstLine : e.content}';
          if (seenQqBotKeys.contains(qqKey)) {
            changed = true;
            // 清理多余重复项的打卡记录
            final kE = checkKeyOf(e);
            store.checkRecords[date]?.remove(kE);
            continue;
          }
          seenQqBotKeys.add(qqKey);
        }
        kept.add(e);
      }
    }

    if (changed || kept.length != list.length) {
      list.clear();
      list.addAll(kept);
      sortDayEntries(list);
      return true;
    }
    return false;
  }

  /// 同步某天快照与当前计划（幂等；只对 ≤ 今天操作，未来日期不生成）。
  /// 规则（spec day-snapshot-design §4.1）：
  ///   - 计划外条目（加餐/加练，source != plan）原样保留，永不触碰
  ///   - 未脱钩条目跟随计划（content/time/slot；calories 未被手改则跟随）
  ///   - 严禁重复：同一日常计划项在同日仅保留一条，多余重复项就地智能合并，杜绝双重打卡与热量重复计算
  ///   - 未脱钩但计划里已删除（该日无此计划项）→ 移除；脱钩条目永不动
  ///   - 计划里新增 → 追加新快照
  /// 有变化才 notify + 落盘。
  Future<void> syncDayEntries(String date, PlanData plan) async {
    if (date.compareTo(todayStr()) > 0) return; // 未来日期不生成快照
    final planItems = _instantiatePlan(date, plan);
    final old = store.dayEntries[date];
    if (old == null && planItems.isEmpty) {
      // 无快照无计划（新用户/未制定计划）：生成默认早中晚三餐骨架
      await ensureDefaultMealEntries(date);
      return;
    }

    final kept = <DayEntry>[];
    final seenPlanKeys = <String, int>{};

    for (final e in (old ?? const <DayEntry>[])) {
      if (!e.isPlan) {
        // 若当天已有该正餐餐次的日常计划快照，清理掉未填写的空白骨架
        if (e.kind == 'meal' &&
            e.slot != 'snack' &&
            e.content.trim().isEmpty &&
            e.calories == null &&
            planItems.any((p) => p.kind == 'meal' && p.slot == e.slot)) {
          continue;
        }
        kept.add(e);
        continue;
      }

      final isChecked = isEntryChecked(date, e);
      final p = planItems.where((x) => x.kind == e.kind && x.id == e.planItemId).toList();
      if (p.isEmpty) {
        // 核心铁律：已打卡或已脱钩的条目，即使长期计划已删除该项，也永久保留在当日快照中！
        // 用户已经确认打卡，就是今日发生的客观事实，绝不能因修改/删除计划而消失。
        if (e.detached || isChecked) {
          final key = '${e.kind}:${e.planItemId}';
          if (!seenPlanKeys.containsKey(key)) {
            seenPlanKeys[key] = kept.length;
            kept.add(e);
          }
        }
      } else {
        final s = p.first;
        // 核心铁律：若今日已确认打卡，说明它是今日已完成的事实，就算长期计划变更也不覆盖该条目；
        // 若用户想让计划修改在今日生效，应先取消打卡，然后重新打卡。
        final mapped = (!e.detached && !isChecked)
            ? DayEntry(
                id: e.id,
                kind: e.kind,
                slot: s.slot,
                time: s.time,
                content: s.content,
                calories: e.caloriesDirty ? e.calories : s.calories,
                protein: e.caloriesDirty ? e.protein : s.protein,
                carbs: e.caloriesDirty ? e.carbs : s.carbs,
                fat: e.caloriesDirty ? e.fat : s.fat,
                note: e.note,
                source: 'plan',
                planItemId: e.planItemId,
                detached: false,
                caloriesDirty: e.caloriesDirty,
                detail: e.detail,
                items: e.items,
              )
            : e;

        // 去重合并：同一计划项 (kind, planItemId) 严禁在同日重复出现
        final key = '${mapped.kind}:${mapped.planItemId}';
        if (seenPlanKeys.containsKey(key)) {
          final idx = seenPlanKeys[key]!;
          final existing = kept[idx];

          final eChecked = isEntryChecked(date, mapped);
          final existChecked = isEntryChecked(date, existing);
          if (eChecked && !existChecked) {
            final kExist = checkKeyOf(existing);
            final kMapped = checkKeyOf(mapped);
            store.checkRecords[date] ??= {};
            store.checkRecords[date]![kExist] = store.checkRecords[date]![kMapped] ??
                CheckEntry(checkedAt: DateTime.now().millisecondsSinceEpoch);
          }
          final preferMapped = mapped.caloriesDirty ||
              (mapped.content.isNotEmpty && existing.content.isEmpty) ||
              (mapped.items != null && mapped.items!.isNotEmpty);

          kept[idx] = DayEntry(
            id: existing.id,
            kind: existing.kind,
            slot: s.slot,
            time: (preferMapped && mapped.time.isNotEmpty) ? mapped.time : existing.time,
            content: (preferMapped && mapped.content.isNotEmpty) ? mapped.content : existing.content,
            calories: (preferMapped && mapped.caloriesDirty)
                ? mapped.calories
                : (existing.caloriesDirty ? existing.calories : s.calories),
            protein: (preferMapped && mapped.caloriesDirty)
                ? mapped.protein
                : (existing.caloriesDirty ? existing.protein : s.protein),
            carbs: (preferMapped && mapped.caloriesDirty)
                ? mapped.carbs
                : (existing.caloriesDirty ? existing.carbs : s.carbs),
            fat: (preferMapped && mapped.caloriesDirty)
                ? mapped.fat
                : (existing.caloriesDirty ? existing.fat : s.fat),
            note: mapped.note.isNotEmpty ? mapped.note : existing.note,
            source: 'plan',
            planItemId: s.id,
            detached: existing.detached && mapped.detached,
            caloriesDirty: existing.caloriesDirty || mapped.caloriesDirty,
            detail: (preferMapped && mapped.detail != null) ? mapped.detail : existing.detail,
            items: (preferMapped && mapped.items != null) ? mapped.items : existing.items,
          );
        } else {
          seenPlanKeys[key] = kept.length;
          kept.add(mapped);
        }
      }
    }
    for (final p in planItems) {
      if (!kept.any((e) => e.isPlan && e.kind == p.kind && e.planItemId == p.id)) {
        // 如果是正餐（早中晚），且当天该餐次已有已打卡的计划餐，说明该餐今天已经吃过了，不应追加新计划项造成同餐次重复
        if (p.kind == 'meal' &&
            p.slot != 'snack' &&
            kept.any((e) => e.isPlan && e.kind == 'meal' && e.slot == p.slot && isEntryChecked(date, e))) {
          continue;
        }
        kept.add(p);
      }
    }

    // 若当前完全无计划（如清空或尚未制定），且没有任何正餐条目，补全早中晚骨架
    if (!plan.hasPlan && !kept.any((e) => e.kind == 'meal' && e.slot != 'snack')) {
      const defaultSlots = [
        (slot: 'breakfast', time: '08:00'),
        (slot: 'lunch', time: '12:00'),
        (slot: 'dinner', time: '18:30'),
      ];
      for (final s in defaultSlots) {
        kept.add(DayEntry(
          id: genId('m'),
          kind: 'meal',
          slot: s.slot,
          time: s.time,
          content: '',
          calories: null,
          source: 'manual',
          planItemId: '',
          detached: true,
          caloriesDirty: true,
        ));
      }
    }

    sortDayEntries(kept);
    if (_entriesEqual(old, kept)) return;
    store.dayEntries[date] = kept;
    notifyListeners();
    await _persistEntries();
  }

  /// 计划外录入（加餐 / 加练 / 补录）：source 保留；添加即计缺口/消耗，不参与完成度
  Future<void> addDayEntry(
    String date, {
    required String kind, // 'meal' | 'exercise'
    required String content,
    int? calories,
    int? protein,
    int? carbs,
    int? fat,
    String slot = '',
    String? time,
    String note = '',
    String source = 'manual',
    String? detail,
    List<FoodBreakdownItem>? items,
    bool autoCheck = true,
  }) async {
    final list = store.dayEntries.putIfAbsent(date, () => []);
    final entry = DayEntry(
      id: genId(kind == 'exercise' ? 'e' : 'm'),
      kind: kind,
      slot: kind == 'meal' ? (slot.isNotEmpty ? slot : 'snack') : '',
      time: (time != null && time.isNotEmpty) ? time : nowTimeStr(),
      content: content.isNotEmpty ? content : (kind == 'meal' ? '加餐' : '临时运动'),
      calories: calories,
      protein: protein,
      carbs: carbs,
      fat: fat,
      note: note,
      source: source,
      planItemId: '',
      detached: true,
      caloriesDirty: true,
      detail: detail,
      items: items,
    );
    list.add(entry);

    // 用户主动记录的临时加餐与临时加练，录入即视为已吃/已练事实（自动标记为已打卡）
    if (autoCheck) {
      final checkMap = store.checkRecords.putIfAbsent(date, () => {});
      checkMap['temp:${entry.id}'] = CheckEntry(checkedAt: DateTime.now().millisecondsSinceEpoch);
      await _persistCheck();
    }

    sortDayEntries(list);
    notifyListeners();
    await _persistEntries();
  }

  /// 导入外部餐食条目（如 QQ 机器人同步）：
  /// 1. 正餐（breakfast/lunch/dinner）：
  ///    - 优先匹配当天未替换的同餐次计划餐（!detached），执行核销替换，保持 source: 'plan' 并自动打卡；
  ///    - 若已替换（detached），执行同餐次二次追加合并（累加数值、拼接内容与明细）；
  ///    - 若无计划但存在同餐次空白正餐骨架，填充该骨架并自动打卡；
  /// 2. 加餐（snack）或无匹配项：
  ///    - 作为计划外加餐直接新增条目并自动打卡。
  Future<void> importExternalMealEntry(
    String date, {
    required String slot,
    required String content,
    required int calories,
    int? protein,
    int? carbs,
    int? fat,
    String? detail,
    List<FoodBreakdownItem>? items,
    String source = 'qq_bot',
  }) async {
    final normSlot = slot.toLowerCase().trim();
    final isMainMeal = normSlot == 'breakfast' || normSlot == 'lunch' || normSlot == 'dinner';

    if (isMainMeal) {
      final list = store.dayEntries.putIfAbsent(date, () => []);

      // 1. 查找当天同餐次的计划餐：优先未脱钩（!detached），次选已脱钩（detached）
      final unDetachedIdx = list.indexWhere(
        (e) => e.isPlan && e.kind == 'meal' && e.slot == normSlot && !e.detached,
      );

      if (unDetachedIdx != -1) {
        // 2. 首次核销替换：必须保留 id, planItemId, slot, time 且保持 source: 'plan'
        final old = list[unDetachedIdx];
        final oldPlanContent = old.content.trim();
        final noteText = oldPlanContent.isNotEmpty
            ? 'QQ机器人同步（原计划：$oldPlanContent）'
            : 'QQ机器人同步';

        list[unDetachedIdx] = DayEntry(
          id: old.id,
          kind: 'meal',
          slot: normSlot,
          time: old.time.isNotEmpty ? old.time : nowTimeStr(),
          content: content,
          calories: calories,
          protein: protein,
          carbs: carbs,
          fat: fat,
          note: noteText,
          source: 'plan', // 保持 plan 身份以确保参与完成度计算
          planItemId: old.planItemId,
          detached: true,
          caloriesDirty: true,
          detail: detail,
          items: items,
        );

        // 自动写入计划打卡记录
        final checkMap = store.checkRecords.putIfAbsent(date, () => {});
        checkMap['meal:${old.planItemId}'] = CheckEntry(
          checkedAt: DateTime.now().millisecondsSinceEpoch,
        );
        await _persistCheck();

        sortDayEntries(list);
        notifyListeners();
        await _persistEntries();
        return;
      }

      final detachedIdx = list.indexWhere(
        (e) => e.isPlan && e.kind == 'meal' && e.slot == normSlot && e.detached,
      );

      if (detachedIdx != -1) {
        // 3. 同餐次二次追加合并：多段录入不覆盖，累加数值并拼接内容
        final old = list[detachedIdx];
        final mergedContent = old.content.trim().isNotEmpty
            ? '${old.content}\n$content'
            : content;
        final mergedCalories = (old.calories ?? 0) + calories;

        final mergedProtein = (old.protein != null || protein != null)
            ? ((old.protein ?? 0) + (protein ?? 0))
            : null;
        final mergedCarbs = (old.carbs != null || carbs != null)
            ? ((old.carbs ?? 0) + (carbs ?? 0))
            : null;
        final mergedFat = (old.fat != null || fat != null)
            ? ((old.fat ?? 0) + (fat ?? 0))
            : null;

        List<FoodBreakdownItem>? mergedItems;
        if (old.items != null || items != null) {
          mergedItems = [
            if (old.items != null) ...old.items!,
            if (items != null) ...items,
          ];
        }

        String? mergedDetail;
        if (old.detail != null && old.detail!.isNotEmpty) {
          if (detail != null && detail.isNotEmpty) {
            mergedDetail = '${old.detail}\n$detail';
          } else {
            mergedDetail = old.detail;
          }
        } else {
          mergedDetail = detail;
        }

        list[detachedIdx] = DayEntry(
          id: old.id,
          kind: 'meal',
          slot: normSlot,
          time: old.time.isNotEmpty ? old.time : nowTimeStr(),
          content: mergedContent,
          calories: mergedCalories,
          protein: mergedProtein,
          carbs: mergedCarbs,
          fat: mergedFat,
          note: old.note.isNotEmpty ? old.note : 'QQ机器人同步',
          source: 'plan',
          planItemId: old.planItemId,
          detached: true,
          caloriesDirty: true,
          detail: mergedDetail,
          items: mergedItems,
        );

        // 保持打卡状态为已打卡
        final checkMap = store.checkRecords.putIfAbsent(date, () => {});
        checkMap['meal:${old.planItemId}'] ??= CheckEntry(
          checkedAt: DateTime.now().millisecondsSinceEpoch,
        );
        await _persistCheck();

        sortDayEntries(list);
        notifyListeners();
        await _persistEntries();
        return;
      }

      // 4. 无计划骨架填充：若当天无计划，但存在同餐次的空白正餐骨架
      final blankIdx = list.indexWhere(
        (e) => !e.isPlan && e.kind == 'meal' && e.slot == normSlot && e.content.trim().isEmpty && e.calories == null,
      );

      if (blankIdx != -1) {
        final blank = list[blankIdx];
        list[blankIdx] = DayEntry(
          id: blank.id,
          kind: 'meal',
          slot: normSlot,
          time: blank.time.isNotEmpty ? blank.time : nowTimeStr(),
          content: content,
          calories: calories,
          protein: protein,
          carbs: carbs,
          fat: fat,
          note: 'QQ机器人同步',
          source: source,
          planItemId: '',
          detached: true,
          caloriesDirty: true,
          detail: detail,
          items: items,
        );

        final checkMap = store.checkRecords.putIfAbsent(date, () => {});
        checkMap['temp:${blank.id}'] = CheckEntry(
          checkedAt: DateTime.now().millisecondsSinceEpoch,
        );
        await _persistCheck();

        sortDayEntries(list);
        notifyListeners();
        await _persistEntries();
        return;
      }
    }

    // 分支 B：加餐（snack）或上述条件均未命中时，直接作为新条目新增并自动打卡
    await addDayEntry(
      date,
      kind: 'meal',
      slot: normSlot.isNotEmpty ? normSlot : 'snack',
      content: content,
      calories: calories,
      protein: protein,
      carbs: carbs,
      fat: fat,
      note: 'QQ机器人同步',
      source: source,
      detail: detail,
      items: items,
      autoCheck: true,
    );
  }

  /// 导入外部运动消耗条目（如 QQ 机器人同步）：
  /// 一律作为计划外「临时练」（kind: 'exercise'）新增并自动打卡计入当日消耗。
  Future<void> importExternalExerciseEntry(
    String date, {
    required String content,
    required int calories,
    String? detail,
    List<FoodBreakdownItem>? items,
    String source = 'qq_bot',
  }) async {
    await addDayEntry(
      date,
      kind: 'exercise',
      slot: '',
      content: content.trim().isNotEmpty ? content.trim() : '临时运动',
      calories: calories,
      note: 'QQ机器人同步',
      source: source,
      detail: detail,
      items: items,
      autoCheck: true,
    );
  }

  /// 更新某天某条快照的内容（编辑弹窗保存）；不触碰打卡状态（由调用方决定是否 toggleCheck）
  Future<void> updateDayEntry(String date, DayEntry updated) async {
    final list = store.dayEntries[date];
    if (list == null) return;
    final i = list.indexWhere((e) => e.id == updated.id);
    if (i < 0) return;
    list[i] = updated;
    sortDayEntries(list);
    notifyListeners();
    await _persistEntries();
  }

  /// 批量纠偏（今日校验）：针对匹配到的条目修正估算热量与三大营养素
  /// 【核心铁律】：永远不修改 content（用户原始输入），只修正估算数值
  Future<int> batchUpdateEntryCalories(
    String date,
    List<CorrectionItem> corrections,
  ) async {
    final list = store.dayEntries[date];
    if (list == null || list.isEmpty || corrections.isEmpty) return 0;

    var updatedCount = 0;
    for (final item in corrections) {
      if (item.matchedEntry == null) continue;
      final targetId = item.matchedEntry!.id;
      final idx = list.indexWhere((e) => e.id == targetId);
      if (idx < 0) continue;

      final old = list[idx];
      // 保持原始输入不变，仅覆盖估算热量与宏量营养素
      list[idx] = DayEntry(
        id: old.id,
        kind: old.kind,
        slot: old.slot,
        time: old.time,
        content: old.content, // 保持用户原始输入绝对不变
        calories: item.calories ?? old.calories,
        protein: item.protein ?? old.protein,
        carbs: item.carbs ?? old.carbs,
        fat: item.fat ?? old.fat,
        note: old.note,
        source: old.source,
        planItemId: old.planItemId,
        detached: old.detached,
        caloriesDirty: true, // 标记已被纠偏/自定义热量
        detail: old.detail,
        items: old.items,
      );
      updatedCount++;
    }

    if (updatedCount > 0) {
      sortDayEntries(list);
      notifyListeners();
      await _persistEntries();
    }
    return updatedCount;
  }

  /// 删除计划外条目（加餐/加练，可删；正餐/计划运动快照不提供删除入口）
  /// 同时清理其打卡状态（temp:&lt;id&gt;，兼容旧键空间）
  Future<void> removeDayEntry(String date, String id) async {
    final list = store.dayEntries[date];
    if (list == null) return;
    final e = list.where((x) => x.id == id).firstOrNull;
    list.removeWhere((x) => x.id == id);
    if (e != null && !e.isPlan) {
      store.checkRecords[date]?.remove('temp:${e.id}');
      await _persistCheck();
    }
    notifyListeners();
    await _persistEntries();
  }

  /// 打卡键（快照渲染用）：计划条目沿用 meal:/exercise:；计划外条目用 temp:
  /// 例：'meal:abc'（计划餐）、'exercise:abc'（计划运动）、'temp:xyz'（计划外加餐/加练）
  String checkKeyOf(DayEntry e) {
    if (e.isPlan) return '${e.kind == 'meal' ? 'meal' : 'exercise'}:${e.planItemId}';
    return 'temp:${e.id}';
  }

  bool isEntryChecked(String date, DayEntry e) {
    // 临时加餐与临时运动：吃了/练了才录入，天然恒为已打卡事实
    // 只要是计划条目（e.isPlan == true），无论是什么餐次（含计划加餐），均为计划类任务，必须由用户主动打卡，默认不打卡
    if (!e.isPlan && e.slot == 'snack') return true;
    if (!e.isPlan && e.kind == 'exercise') return true;
    return store.checkRecords[date]?.containsKey(checkKeyOf(e)) ?? false;
  }

  /// 对任意快照条目进行打卡/取消打卡（支持计划条目与计划外正餐）
  Future<bool> toggleEntryCheck(String date, DayEntry e, {PlanData? plan}) async {
    // 临时加餐与临时运动无需切换打卡，始终为已完成状态（如有误用户直接删除）
    // 计划条目（含计划加餐）与计划外正餐均支持正常切换打卡状态
    if ((!e.isPlan && e.slot == 'snack') || (!e.isPlan && e.kind == 'exercise')) {
      return true;
    }
    final key = checkKeyOf(e);
    final colonIdx = key.indexOf(':');
    final type = colonIdx > 0 ? key.substring(0, colonIdx) : 'temp';
    final id = colonIdx > 0 ? key.substring(colonIdx + 1) : e.id;
    final nowChecked = await toggleCheck(date, type, id);

    // 核心联动：若用户取消打卡，并且传入了最新计划，立即同步当日快照：
    // 让长期计划中修改或删除的项目在取消打卡后立即生效（用户可重新打卡最新计划）
    if (!nowChecked && plan != null && e.isPlan) {
      await syncDayEntries(date, plan);
    }
    return nowChecked;
  }

  /// 迁移打卡状态（例如条目从计划外 temp: 升级为日常计划 meal: 时，平滑保留打卡标记）
  Future<void> migrateEntryCheck({
    required String date,
    required String oldCheckKey,
    required String newCheckKey,
  }) async {
    if (oldCheckKey == newCheckKey) return;
    final dayCheck = store.checkRecords[date];
    if (dayCheck != null && dayCheck.containsKey(oldCheckKey)) {
      final val = dayCheck.remove(oldCheckKey);
      if (val != null) {
        dayCheck[newCheckKey] = val;
        notifyListeners();
        await _persistCheck();
      }
    }
  }

  /// 确保某天有默认的早中晚三餐骨架（无计划/冷启动或某餐缺位时补齐空白待录入项）
  Future<void> ensureDefaultMealEntries(String date) async {
    if (date.compareTo(todayStr()) > 0) return; // 未来日期不自动补
    final list = store.dayEntries.putIfAbsent(date, () => []);
    const slots = [
      (slot: 'breakfast', time: '08:00'),
      (slot: 'lunch', time: '12:00'),
      (slot: 'dinner', time: '18:30'),
    ];
    var changed = false;
    for (final s in slots) {
      final exists = list.any((e) => e.kind == 'meal' && e.slot == s.slot);
      if (!exists) {
        list.add(DayEntry(
          id: genId('m'),
          kind: 'meal',
          slot: s.slot,
          time: s.time,
          content: '',
          calories: null,
          source: 'manual',
          planItemId: '',
          detached: true,
          caloriesDirty: true,
        ));
        changed = true;
      }
    }
    if (changed) {
      sortDayEntries(list);
      notifyListeners();
      await _persistEntries();
    }
  }

  /// 升级首启迁移：把本机旧格式存量一次性转换为快照（幂等，kDayEntries 已存在则跳过）
  Future<void> migrateIfNeeded(PlanData plan) async {
    if (_storage.readString(StorageService.kDayEntries) != null) return; // 已迁移（含空）
    final converted = convertLegacyToEntries(
      plan: plan,
      checkRecords: _storage.readMap(StorageService.kCheckRecords),
      mealAdjust: _storage.readMap(StorageService.kMealAdjust),
      tempTasks: _storage.readMap(StorageService.kTempTasks),
      extraFoods: _storage.readMap(StorageService.kExtraFoods),
    );
    if (converted.isNotEmpty) {
      store.dayEntries = converted;
      notifyListeners();
      await _persistEntries();
    } else {
      // 无记录也要落一个空标记，防止每次启动重扫
      await _storage.writeMap(StorageService.kDayEntries, {});
    }
  }

  /// v1 老备份 → 快照（导入管线内直接转换；用备份自带 planData 投影）
  /// 返回转换结果供导入概要展示；调用方负责把结果并入 store（merge/replace）
  Map<String, List<DayEntry>> convertBackupEntries({
    required PlanData plan,
    Map<String, dynamic>? checkRecords,
    Map<String, dynamic>? mealAdjust,
    Map<String, dynamic>? tempTasks,
    Map<String, dynamic>? extraFoods,
  }) {
    return convertLegacyToEntries(
      plan: plan,
      checkRecords: checkRecords,
      mealAdjust: mealAdjust,
      tempTasks: tempTasks,
      extraFoods: extraFoods,
    );
  }

  // ---------- 体重记录（F10：历史基础消耗固化）----------

  /// 本机是否有历史记录（供 ensureBaseline 判断是否需要固化）
  bool get hasHistory =>
      store.checkRecords.isNotEmpty ||
      store.tempTasks.isNotEmpty ||
      store.extraFoods.isNotEmpty ||
      store.mealAdjust.isNotEmpty ||
      store.dayEntries.isNotEmpty;

  /// 固化历史基准（幂等）：baseline 已存在则跳过；
  /// [base] = 固化时的基础消耗（baseBurn(settings) 现值）
  Future<void> ensureBaseline(int base) async {
    final w = store.weightRecords;
    if (w.baseline != null || !hasHistory) return;
    if (base <= 0) return;
    w.baseline = WeightBaseline(base: base, date: todayStr());
    notifyListeners();
    await _persistWeights();
  }

  /// 写入/覆盖某天体重与体脂率（同日重复录入刷新 updatedAt）；[bmr] = 录入时快照的 BMR（基础信息不全传 0）
  Future<void> setWeightRecord(
    double weight,
    int bmr, {
    String? date,
    int? updatedAt,
    double? bodyFat,
  }) async {
    final d = (date != null && date.isNotEmpty) ? date : todayStr();
    store.weightRecords.records[d] = WeightEntry(
      weight: weight,
      bmr: bmr,
      bodyFat: bodyFat,
      updatedAt: updatedAt ?? DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
    await _persistWeights();
  }

  /// 删除某天体重记录（删除仅影响展示与后续沿用，不回改 baseline）
  Future<void> removeWeightRecord(String date) async {
    if (store.weightRecords.records.remove(date) != null) {
      notifyListeners();
      await _persistWeights();
    }
  }

  // ---------- 清空 ----------

  /// 仅清空打卡/加餐/调整/临时任务/当日快照/体重记录（保留计划与设置）
  Future<void> clearRecords() async {
    store.checkRecords.clear();
    store.extraFoods.clear();
    store.mealAdjust.clear();
    store.tempTasks.clear();
    store.dayEntries.clear();
    store.weightRecords = WeightData.empty();
    notifyListeners();
    await _persistAll();
  }

  // ---------- 历史备份：增量合并 ----------

  /// bundle = BackupData（或含 checkRecords/mealAdjust/tempTasks/extraFoods/dayEntries 的 Map）
  /// 规则：打卡按 checkedAt 取较新（不把已打卡倒回未打卡）；调整/临时任务/旧加餐按 id 合并，导入文件优先；
  ///       当日快照 dayEntries 按「同 date 内同 id 合并、新 id 追加、导入优先」（v2 备份直入；v1 备份由调用方先转换）
  Future<void> mergeRecords(BackupLike bundle) async {
    // 打卡：同 date 同 key 保留时间戳较大者
    if (bundle.checkRecords != null && bundle.checkRecords!.isNotEmpty) {
      bundle.checkRecords!.forEach((date, dayMap) {
        if (dayMap is! Map) return;
        final target = store.checkRecords.putIfAbsent(date, () => {});
        dayMap.forEach((key, v) {
          if (v is! Map) return;
          final sv = v['checkedAt'];
          if (sv is! num) return;
          final cv = target[key]?.checkedAt;
          if (cv == null || sv.toInt() > cv) {
            target[key] = CheckEntry(checkedAt: sv.toInt());
          }
        });
      });
      await _persistCheck();
    }

    // 当日实际热量覆盖：同 key 以备份覆盖，新 key 追加
    if (bundle.mealAdjust != null && bundle.mealAdjust!.isNotEmpty) {
      bundle.mealAdjust!.forEach((date, dayMap) {
        if (dayMap is! Map) return;
        final target = store.mealAdjust.putIfAbsent(date, () => {});
        dayMap.forEach((k, v) {
          if (v is Map) target[k] = AdjustEntry.fromJson(Map<String, dynamic>.from(v));
        });
      });
      await _persistAdjust();
    }

    // 临时任务 / 旧加餐：按 id 合并（同 id 取备份，新 id 追加；无 id 的旧条目直接追加）
    if (bundle.tempTasks != null && bundle.tempTasks!.isNotEmpty) {
      bundle.tempTasks!.forEach((date, list) {
        if (list is! List) return;
        final merged = _mergeByIdList<TempTask>(store.tempTasks[date] ?? const <TempTask>[], list);
        store.tempTasks[date] = merged;
      });
      await _persistTemps();
    }
    if (bundle.extraFoods != null && bundle.extraFoods!.isNotEmpty) {
      bundle.extraFoods!.forEach((date, list) {
        if (list is! List) return;
        final merged = _mergeByIdList<dynamic>(store.extraFoods[date] ?? const [], list);
        store.extraFoods[date] = merged;
      });
      await _persistFoods();
    }

    // 当日条目快照：同 date 内按 id 合并（导入优先、新 id 追加），合并后按 time 排序
    if (bundle.dayEntries != null && bundle.dayEntries!.isNotEmpty) {
      bundle.dayEntries!.forEach((date, list) {
        if (list is! List) return;
        final d = date.toString();
        final target = store.dayEntries.putIfAbsent(d, () => []);
        final idx = <String, int>{};
        for (var i = 0; i < target.length; i++) {
          idx[target[i].id] = i;
        }
        for (final it in list) {
          if (it is! Map) continue;
          final id = it['id'];
          if (id is! String || id.isEmpty) continue;
          final entry = DayEntry.fromJson(Map<String, dynamic>.from(it));
          if (idx.containsKey(id)) {
            target[idx[id]!] = entry;
          } else {
            idx[id] = target.length;
            target.add(entry);
          }
        }
        sortDayEntries(target);
      });
      await _persistEntries();
    }

    // 体重记录：records 按 updatedAt 取较新；baseline 双方都有取日期较早者（保留更长历史基准）
    if (bundle.weightRecords != null && bundle.weightRecords!.isNotEmpty) {
      final src = WeightData.fromJson(Map<String, dynamic>.from(bundle.weightRecords!));
      final tgt = store.weightRecords;
      if (src.baseline != null) {
        final b = tgt.baseline;
        if (b == null ||
            (src.baseline!.date.isNotEmpty && src.baseline!.date.compareTo(b.date) < 0)) {
          tgt.baseline = src.baseline;
        }
      }
      src.records.forEach((date, e) {
        final cur = tgt.records[date];
        if (cur == null || e.updatedAt >= cur.updatedAt) tgt.records[date] = e;
      });
      await _persistWeights();
    }
    notifyListeners();
  }

  List<T> _mergeByIdList<T>(List<T> target, List<dynamic> list) {
    final out = List<T>.from(target);
    final idx = <String, int>{};
    for (var i = 0; i < out.length; i++) {
      final id = (out[i] as dynamic).id;
      if (id is String) idx[id] = i;
    }
    for (final it in list) {
      if (it is! Map) continue;
      final id = it['id'];
      final casted = _castById<T>(Map<String, dynamic>.from(it));
      if (id is String && idx.containsKey(id)) {
        out[idx[id]!] = casted;
      } else if (id is String) {
        idx[id] = out.length;
        out.add(casted);
      } else {
        out.add(casted);
      }
    }
    return out;
  }

  T _castById<T>(Map<String, dynamic> m) {
    // 由调用方保证类型一致（tempTasks → TempTask；extraFoods → 原始 Map）
    if (T == TempTask) return TempTask.fromJson(m) as T;
    return m as T;
  }

  // ---------- 历史备份：覆盖替换 ----------

  /// 清空现有记录后整体写入备份数据（覆盖导入使用）
  Future<void> replaceRecords(BackupLike bundle) async {
    final b = bundle;
    store.checkRecords = _parseChecks(b.checkRecords ?? {});
    store.mealAdjust = _parseAdjusts(b.mealAdjust ?? {});
    store.tempTasks = _parseTemps(b.tempTasks ?? {});
    store.extraFoods = Map<String, List<dynamic>>.from(b.extraFoods ?? {});
    store.dayEntries = _parseDayEntries(b.dayEntries ?? {});
    store.weightRecords = (b.weightRecords != null && b.weightRecords!.isNotEmpty)
        ? WeightData.fromJson(Map<String, dynamic>.from(b.weightRecords!))
        : WeightData.empty();
    notifyListeners();
    await _persistAll();
  }

  Map<String, Map<String, CheckEntry>> _parseChecks(Map<String, dynamic> src) {
    final out = <String, Map<String, CheckEntry>>{};
    src.forEach((date, dayMap) {
      if (dayMap is! Map) return;
      out[date] = dayMap.map((k, v) {
        if (v is Map && v['checkedAt'] is num) {
          return MapEntry(k.toString(), CheckEntry(checkedAt: (v['checkedAt'] as num).round()));
        }
        return MapEntry(k.toString(), CheckEntry(checkedAt: 0));
      });
    });
    return out;
  }

  Map<String, Map<String, AdjustEntry>> _parseAdjusts(Map<String, dynamic> src) {
    final out = <String, Map<String, AdjustEntry>>{};
    src.forEach((date, dayMap) {
      if (dayMap is! Map) return;
      out[date] = dayMap.map(
          (k, v) => MapEntry(k.toString(), AdjustEntry.fromJson(Map<String, dynamic>.from(v as Map))));
    });
    return out;
  }

  Map<String, List<TempTask>> _parseTemps(Map<String, dynamic> src) {
    final out = <String, List<TempTask>>{};
    src.forEach((date, list) {
      if (list is! List) return;
      out[date] = list
          .whereType<Map>()
          .map((e) => TempTask.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    });
    return out;
  }

  Map<String, List<DayEntry>> _parseDayEntries(Map<String, dynamic> src) {
    final out = <String, List<DayEntry>>{};
    src.forEach((date, list) {
      if (list is! List) return;
      final entries = list
          .whereType<Map>()
          .map((e) => DayEntry.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      sortDayEntries(entries);
      if (entries.isNotEmpty) out[date.toString()] = entries;
    });
    return out;
  }
}

/// 备份数据兼容视图（供 mergeRecords/replaceRecords 使用）
class BackupLike {
  final Map<String, dynamic>? checkRecords;
  final Map<String, dynamic>? mealAdjust;
  final Map<String, dynamic>? tempTasks;
  final Map<String, dynamic>? extraFoods;
  final Map<String, dynamic>? dayEntries;
  final Map<String, dynamic>? weightRecords;
  const BackupLike({
    this.checkRecords,
    this.mealAdjust,
    this.tempTasks,
    this.extraFoods,
    this.dayEntries,
    this.weightRecords,
  });
}
