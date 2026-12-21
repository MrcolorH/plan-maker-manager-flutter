/// 月度减脂数据聚合与复盘 Prompt 组装工具
/// 面向「非每日称重、间隔记录」场景：支持本月 1 日至今日（及任意历史整月）数据串联分析
/// 100% 本地运算，保证数学绝对精确、零等待秒开
library;

import 'dart:math' as math;

import '../models/onboarding.dart';
import '../models/plan_data.dart';
import '../models/records.dart';
import '../models/settings.dart';
import 'calorie_utils.dart';
import 'date_utils.dart';

export 'weekly_report_utils.dart' show kFatLossTips;

/// 单条实际称重/体脂记录点（不掺杂沿用值，保证时间轴真实）
class WeightPoint {
  final String date; // YYYY-MM-DD
  final double weight; // kg
  final double? bodyFat; // %
  final bool isPriorReference; // 是否为月初之前最近一次参考称重

  const WeightPoint({
    required this.date,
    required this.weight,
    this.bodyFat,
    this.isPriorReference = false,
  });

  /// 简洁日期显示：12/3
  String get shortDate {
    final p = parseDate(date);
    return '${p.m}/${p.d}';
  }
}

/// 月度单日聚合快照
class MonthlyDaySnapshot {
  final String date;
  final int day;
  final int weekday; // 1=周一 ... 7=周日
  final DailySummary summary;
  final double? actualWeight; // 仅当天实际录入体重，无则 null
  final double? actualBodyFat; // 仅当天实际录入体脂率，无则 null
  final bool hasData; // 有饮食/运动记录或当天有实际称重
  final bool isFuture;
  final bool isBeforeStart;

  const MonthlyDaySnapshot({
    required this.date,
    required this.day,
    required this.weekday,
    required this.summary,
    this.actualWeight,
    this.actualBodyFat,
    required this.hasData,
    required this.isFuture,
    required this.isBeforeStart,
  });

  /// 是否应计入热量缺口/摄入/消耗汇总（排除未来、计划开始前、未记录的空白天）
  bool get hasCalorieData => !isFuture && !isBeforeStart && summary.hasData;
}

/// 月内按周分段汇总（方便 AI 将间隔称重与各周执行情况串联起来）
class MonthlyWeekBucket {
  final String startDate;
  final String endDate;
  final String label; // 如 "12/1 - 12/6"
  final int elapsedDays; // 本段已过且 >= startedAt 的天数
  final int calorieValidDays; // 本段有饮食/运动记录的天数
  final int avgIntake;
  final int totalDeficit;
  final int avgDeficit;
  final int exerciseDays;
  final List<WeightPoint> weighIns; // 本段实际称重记录

  const MonthlyWeekBucket({
    required this.startDate,
    required this.endDate,
    required this.label,
    required this.elapsedDays,
    required this.calorieValidDays,
    required this.avgIntake,
    required this.totalDeficit,
    required this.avgDeficit,
    required this.exerciseDays,
    required this.weighIns,
  });
}

/// 月度统计数据模型（本月 1 日至今日，或指定历史整月）
class MonthlyReportStats {
  final int year;
  final int month;
  final String startDate; // YYYY-MM-01
  final String endDate; // 当前月 = today；历史月 = 月末
  final String monthTitle; // 如 "2026年12月"
  final String rangeLabel; // 如 "12月1日 - 12月21日 · 截至今日共 21 天"
  final bool isCurrentMonth;
  final int daysInMonth; // 自然月总天数
  final int elapsedDays; // 1 日至 endDate 的天数
  final int eligibleDays; // 排除计划开始日之前的应统计天数
  final String planStartedAt; // 计划开始日（空串表示未设定）

  /// 自然月全部逐日快照（1..daysInMonth，供日历热力图对齐渲染）
  final List<MonthlyDaySnapshot> days;

  /// 月内按自然周分段汇总
  final List<MonthlyWeekBucket> weekBuckets;

  // 体重与体脂（真实记录串联）
  final WeightPoint? priorWeight; // 月初前最近一次实际称重（用于跨月串联）
  final List<WeightPoint> weightRecords; // 本月实际称重记录列表（时间升序）
  final double? startWeight; // 对比起点体重（优先月内首条；仅 1 条时回退 priorWeight）
  final String? startWeightDate;
  final bool startWeightIsPrior; // 起点是否来自上期参考
  final double? endWeight; // 对比终点体重（月内末条）
  final String? endWeightDate;
  final double? weightDelta; // 末 - 初；不足 2 个对比点时为 null（绝不伪造 0.00）
  final double? minWeight; // 月内实际记录最低体重
  final double? maxWeight; // 月内实际记录最高体重
  final double? latestCarriedWeight; // 若本月 0 次称重，最近一次沿用参考体重
  final String? latestCarriedWeightDate;
  final int weightRecordCount; // 本月实际称重次数

  final double? startBodyFat;
  final String? startBodyFatDate;
  final bool startBodyFatIsPrior;
  final double? endBodyFat;
  final String? endBodyFatDate;
  final double? bodyFatDelta;
  final double? priorBodyFat;
  final String? priorBodyFatDate;

  // 热量与缺口（仅统计 hasCalorieData 的有效记录天，漏记天数不计为 0 摄入）
  final int calorieValidDays;
  final int totalIntake;
  final int avgIntake;
  final int totalBurn;
  final int avgBurn;
  final int totalDeficit;
  final int avgDeficit;
  final double estimatedFatLossKg;

  // 三大宏量营养素（基于 calorieValidDays）
  final int totalProtein;
  final int avgProtein;
  final int totalCarbs;
  final int avgCarbs;
  final int totalFat;
  final int avgFat;
  final int proteinPercent;
  final int carbsPercent;
  final int fatPercent;

  // 目标对比
  final int targetDailyCalories;
  final int? targetProtein;
  final int? targetCarbs;
  final int? targetFat;

  // 打卡与执行度
  final int totalPlannedTasks;
  final int totalDoneTasks;
  final int taskComplianceRate;
  final int recordedDays; // 有饮食/运动记录或有实际称重的天数

  // 运动情况
  final int exerciseDays;
  final int totalExerciseBurn;
  final List<String> exerciseNames;

  const MonthlyReportStats({
    required this.year,
    required this.month,
    required this.startDate,
    required this.endDate,
    required this.monthTitle,
    required this.rangeLabel,
    required this.isCurrentMonth,
    required this.daysInMonth,
    required this.elapsedDays,
    required this.eligibleDays,
    required this.planStartedAt,
    required this.days,
    required this.weekBuckets,
    this.priorWeight,
    required this.weightRecords,
    this.startWeight,
    this.startWeightDate,
    required this.startWeightIsPrior,
    this.endWeight,
    this.endWeightDate,
    this.weightDelta,
    this.minWeight,
    this.maxWeight,
    this.latestCarriedWeight,
    this.latestCarriedWeightDate,
    required this.weightRecordCount,
    this.startBodyFat,
    this.startBodyFatDate,
    required this.startBodyFatIsPrior,
    this.endBodyFat,
    this.endBodyFatDate,
    this.bodyFatDelta,
    this.priorBodyFat,
    this.priorBodyFatDate,
    required this.calorieValidDays,
    required this.totalIntake,
    required this.avgIntake,
    required this.totalBurn,
    required this.avgBurn,
    required this.totalDeficit,
    required this.avgDeficit,
    required this.estimatedFatLossKg,
    required this.totalProtein,
    required this.avgProtein,
    required this.totalCarbs,
    required this.avgCarbs,
    required this.totalFat,
    required this.avgFat,
    required this.proteinPercent,
    required this.carbsPercent,
    required this.fatPercent,
    required this.targetDailyCalories,
    this.targetProtein,
    this.targetCarbs,
    this.targetFat,
    required this.totalPlannedTasks,
    required this.totalDoneTasks,
    required this.taskComplianceRate,
    required this.recordedDays,
    required this.exerciseDays,
    required this.totalExerciseBurn,
    required this.exerciseNames,
  });

  /// 是否有足够的数据生成复盘
  bool get hasSufficientData =>
      calorieValidDays > 0 || weightRecordCount > 0 || recordedDays > 0;

  /// 用于体重折线图绘制的点序列（当本月有称重记录时，若存在上期参考点则一并前置连接，直观呈现跨月趋势）
  List<WeightPoint> get timelineWeightPoints {
    if (weightRecords.isEmpty) return const [];
    return [
      ?priorWeight,
      ...weightRecords,
    ];
  }

  /// 是否有真实的两点体重净变化可对比
  bool get hasWeightDelta =>
      weightDelta != null && startWeight != null && endWeight != null;

  /// 起点与终点日期跨度（天）
  int? get weightSpanDays {
    if (startWeightDate == null || endWeightDate == null) return null;
    final a = parseDate(startWeightDate!).date;
    final b = parseDate(endWeightDate!).date;
    final diff = b.difference(a).inDays;
    return diff >= 0 ? diff : null;
  }

  /// 计划开始日是否落在本月内（即月初存在未开始天数）
  bool get planStartedMidMonth =>
      planStartedAt.isNotEmpty &&
      planStartedAt.compareTo(startDate) > 0 &&
      planStartedAt.compareTo(endDate) <= 0;
}

/// 将任意 (year, month) 钳制到不晚于今天所在月
({int year, int month}) clampToCurrentMonth(int year, int month, {String? today}) {
  final tp = parseDate(today ?? todayStr());
  if (year > tp.y || (year == tp.y && month > tp.m)) {
    return (year: tp.y, month: tp.m);
  }
  return (year: year, month: month);
}

/// 判断 (year, month) 是否晚于或等于今天所在月
bool isAtOrAfterCurrentMonth(int year, int month, {String? today}) {
  final tp = parseDate(today ?? todayStr());
  return year > tp.y || (year == tp.y && month >= tp.m);
}

/// 计算指定月份（当前月：1 日至今日；历史月：1 日至月末）的完整本地统计
MonthlyReportStats calculateMonthlyReportStats({
  required PlanData plan,
  required AppSettings settings,
  required RecordStore records,
  UserProfile? profile,
  required int year,
  required int month,
  String? today,
}) {
  final tStr = today ?? todayStr();
  final tp = parseDate(tStr);
  final clamped = clampToCurrentMonth(year, month, today: tStr);
  final y = clamped.year;
  final m = clamped.month;

  final isCurrentMonth = (y == tp.y && m == tp.m);
  final daysInMonth = DateTime(y, m + 1, 0).day;
  final startDate = fmtDate(DateTime(y, m, 1));
  final endDay = isCurrentMonth ? tp.d : daysInMonth;
  final endDate = fmtDate(DateTime(y, m, endDay));
  final elapsedDays = endDay;

  final monthTitle = '$y年$m月';
  final rangeLabel = isCurrentMonth
      ? '$m月1日 - $m月$endDay日 · 截至今日共 $elapsedDays 天'
      : '$m月1日 - $m月$daysInMonth日 · 共 $daysInMonth 天';

  final startedAt = plan.meta.startedAt;

  // 收集月初之前最近一条有效体重与有效体脂记录（用于跨月串联）
  WeightPoint? priorWeight;
  String? priorWeightDate;
  double? priorBodyFat;
  String? priorBodyFatDate;

  final sortedPriorDates = records.weightRecords.records.keys
      .where((d) => d.compareTo(startDate) < 0)
      .toList()
    ..sort((a, b) => b.compareTo(a));

  for (final d in sortedPriorDates) {
    final entry = records.weightRecords.records[d]!;
    if (priorWeight == null && entry.weight > 0) {
      priorWeightDate = d;
      priorWeight = WeightPoint(
        date: d,
        weight: entry.weight,
        bodyFat: (entry.bodyFat != null && entry.bodyFat! > 0) ? entry.bodyFat : null,
        isPriorReference: true,
      );
    }
    if (priorBodyFat == null && entry.bodyFat != null && entry.bodyFat! > 0) {
      priorBodyFatDate = d;
      priorBodyFat = entry.bodyFat;
    }
    if (priorWeight != null && priorBodyFat != null) break;
  }

  // 逐日统计
  final days = <MonthlyDaySnapshot>[];
  final weightRecordsList = <WeightPoint>[];
  final bodyFatRecordsList = <({String date, double bodyFat})>[];

  var eligibleDays = 0;
  var calorieValidDays = 0;
  var recordedDays = 0;
  var totalIntake = 0;
  var totalBurn = 0;
  var totalProtein = 0;
  var totalCarbs = 0;
  var totalFat = 0;
  var totalPlannedTasks = 0;
  var totalDoneTasks = 0;
  var exerciseDays = 0;
  var totalExerciseBurn = 0;
  final exerciseNames = <String>{};

  for (var d = 1; d <= daysInMonth; d++) {
    final dStr = fmtDate(DateTime(y, m, d));
    final wd = parseDate(dStr).weekday;
    final isFuture = dStr.compareTo(tStr) > 0;
    final isBeforeStart = startedAt.isNotEmpty && dStr.compareTo(startedAt) < 0;
    final summary = dailySummary(plan, settings, records, dStr, profile: profile);

    final wEntry = records.weightRecords.records[dStr];
    final actualWeight = (wEntry != null && wEntry.weight > 0) ? wEntry.weight : null;
    final actualBodyFat = (wEntry?.bodyFat != null && wEntry!.bodyFat! > 0)
        ? wEntry.bodyFat
        : null;

    if (!isFuture) {
      if (actualWeight != null) {
        weightRecordsList.add(WeightPoint(
          date: dStr,
          weight: actualWeight,
          bodyFat: actualBodyFat,
        ));
      }
      if (actualBodyFat != null) {
        bodyFatRecordsList.add((date: dStr, bodyFat: actualBodyFat));
      }
    }

    final hasData = (!isBeforeStart && summary.hasData) || actualWeight != null;
    if (!isFuture && hasData) {
      recordedDays++;
    }

    if (!isFuture && !isBeforeStart) {
      eligibleDays++;
      totalPlannedTasks += summary.taskCount;
      totalDoneTasks += summary.doneCount;

      if (summary.hasData) {
        calorieValidDays++;
        totalIntake += summary.intake.round();
        totalBurn += summary.burn.round();
        totalProtein += summary.intakeProtein;
        totalCarbs += summary.intakeCarbs;
        totalFat += summary.intakeFat;

        if (summary.exerciseBurn > 0) {
          exerciseDays++;
          totalExerciseBurn += summary.exerciseBurn.round();
        }

        // 提取当日实际完成的运动名称（计划运动需已打卡，计划外加练直接计入）
        final entries = records.dayEntries[dStr];
        if (entries != null) {
          final rec = records.checkRecords[dStr] ?? {};
          for (final e in entries.where((e) => e.kind == 'exercise')) {
            if (e.isPlan && !rec.containsKey(entryCheckKey(e))) continue;
            if (e.items != null && e.items!.isNotEmpty) {
              for (final it in e.items!) {
                if (it.name.isNotEmpty) exerciseNames.add(it.name);
              }
            } else if (e.content.isNotEmpty) {
              exerciseNames.add(e.content);
            }
          }
        }
      }
    }

    days.add(MonthlyDaySnapshot(
      date: dStr,
      day: d,
      weekday: wd,
      summary: summary,
      actualWeight: actualWeight,
      actualBodyFat: actualBodyFat,
      hasData: !isFuture && hasData,
      isFuture: isFuture,
      isBeforeStart: isBeforeStart,
    ));
  }

  // 构建月内按周分段汇总（周一至周日切分，仅覆盖 1..endDay）
  final weekBuckets = _buildWeekBuckets(
    days.where((d) => !d.isFuture).toList(),
  );

  // 计算体重对比（避免 1 次称重伪造 0.00kg 或 0 次称重伪造变化）
  double? startWeight;
  String? startWeightDate;
  var startWeightIsPrior = false;
  double? endWeight;
  String? endWeightDate;
  double? weightDelta;
  double? minWeight;
  double? maxWeight;

  if (weightRecordsList.isNotEmpty) {
    for (final p in weightRecordsList) {
      minWeight = (minWeight == null) ? p.weight : math.min(minWeight, p.weight);
      maxWeight = (maxWeight == null) ? p.weight : math.max(maxWeight, p.weight);
    }

    if (weightRecordsList.length >= 2) {
      startWeight = weightRecordsList.first.weight;
      startWeightDate = weightRecordsList.first.date;
      endWeight = weightRecordsList.last.weight;
      endWeightDate = weightRecordsList.last.date;
      weightDelta = endWeight - startWeight;
    } else if (priorWeight != null) {
      startWeight = priorWeight.weight;
      startWeightDate = priorWeightDate;
      startWeightIsPrior = true;
      endWeight = weightRecordsList.first.weight;
      endWeightDate = weightRecordsList.first.date;
      weightDelta = endWeight - startWeight;
    } else {
      startWeight = weightRecordsList.first.weight;
      startWeightDate = weightRecordsList.first.date;
      endWeight = weightRecordsList.first.weight;
      endWeightDate = weightRecordsList.first.date;
      weightDelta = null;
    }
  }

  // 体脂对比（同一规则）
  double? startBodyFat;
  String? startBodyFatDate;
  var startBodyFatIsPrior = false;
  double? endBodyFat;
  String? endBodyFatDate;
  double? bodyFatDelta;

  if (bodyFatRecordsList.length >= 2) {
    startBodyFat = bodyFatRecordsList.first.bodyFat;
    startBodyFatDate = bodyFatRecordsList.first.date;
    endBodyFat = bodyFatRecordsList.last.bodyFat;
    endBodyFatDate = bodyFatRecordsList.last.date;
    bodyFatDelta = endBodyFat - startBodyFat;
  } else if (bodyFatRecordsList.length == 1 && priorBodyFat != null) {
    startBodyFat = priorBodyFat;
    startBodyFatDate = priorBodyFatDate;
    startBodyFatIsPrior = true;
    endBodyFat = bodyFatRecordsList.first.bodyFat;
    endBodyFatDate = bodyFatRecordsList.first.date;
    bodyFatDelta = endBodyFat - startBodyFat;
  } else if (bodyFatRecordsList.length == 1) {
    startBodyFat = bodyFatRecordsList.first.bodyFat;
    startBodyFatDate = bodyFatRecordsList.first.date;
    endBodyFat = bodyFatRecordsList.first.bodyFat;
    endBodyFatDate = bodyFatRecordsList.first.date;
    bodyFatDelta = null;
  }

  // 热量汇总（仅按 calorieValidDays 平均，避免漏记拉低均值/虚增缺口）
  final totalDeficit = calorieValidDays > 0 ? (totalBurn - totalIntake) : 0;
  final divDays = math.max(1, calorieValidDays);
  final avgIntake = calorieValidDays > 0 ? (totalIntake / divDays).round() : 0;
  final avgBurn = calorieValidDays > 0 ? (totalBurn / divDays).round() : 0;
  final avgDeficit = calorieValidDays > 0 ? (totalDeficit / divDays).round() : 0;
  final estimatedFatLossKg = totalDeficit / 7700.0;

  final avgProtein = calorieValidDays > 0 ? (totalProtein / divDays).round() : 0;
  final avgCarbs = calorieValidDays > 0 ? (totalCarbs / divDays).round() : 0;
  final avgFat = calorieValidDays > 0 ? (totalFat / divDays).round() : 0;

  // 供能比计算
  final pCal = totalProtein * 4;
  final cCal = totalCarbs * 4;
  final fCal = totalFat * 9;
  final macroTotalCal = pCal + cCal + fCal;
  final proteinPercent = macroTotalCal > 0 ? (pCal * 100 / macroTotalCal).round() : 0;
  final carbsPercent = macroTotalCal > 0 ? (cCal * 100 / macroTotalCal).round() : 0;
  final fatPercent = macroTotalCal > 0 ? (fCal * 100 / macroTotalCal).round() : 0;

  // 目标
  final targetDailyCalories = (plan.meta.dailyCalorieTarget != null &&
          plan.meta.dailyCalorieTarget! > 0)
      ? plan.meta.dailyCalorieTarget!.round()
      : (settings.dailyCalorieTarget > 0 ? settings.dailyCalorieTarget : settings.tdee);

  final taskComplianceRate = totalPlannedTasks > 0
      ? (totalDoneTasks * 100 / totalPlannedTasks).round()
      : (totalDoneTasks > 0 ? 100 : 0);

  return MonthlyReportStats(
    year: y,
    month: m,
    startDate: startDate,
    endDate: endDate,
    monthTitle: monthTitle,
    rangeLabel: rangeLabel,
    isCurrentMonth: isCurrentMonth,
    daysInMonth: daysInMonth,
    elapsedDays: elapsedDays,
    eligibleDays: eligibleDays,
    planStartedAt: startedAt,
    days: days,
    weekBuckets: weekBuckets,
    priorWeight: priorWeight,
    weightRecords: weightRecordsList,
    startWeight: startWeight,
    startWeightDate: startWeightDate,
    startWeightIsPrior: startWeightIsPrior,
    endWeight: endWeight,
    endWeightDate: endWeightDate,
    weightDelta: weightDelta,
    minWeight: minWeight,
    maxWeight: maxWeight,
    latestCarriedWeight: priorWeight?.weight,
    latestCarriedWeightDate: priorWeightDate,
    weightRecordCount: weightRecordsList.length,
    startBodyFat: startBodyFat,
    startBodyFatDate: startBodyFatDate,
    startBodyFatIsPrior: startBodyFatIsPrior,
    endBodyFat: endBodyFat,
    endBodyFatDate: endBodyFatDate,
    bodyFatDelta: bodyFatDelta,
    priorBodyFat: priorBodyFat,
    priorBodyFatDate: priorBodyFatDate,
    calorieValidDays: calorieValidDays,
    totalIntake: totalIntake,
    avgIntake: avgIntake,
    totalBurn: totalBurn,
    avgBurn: avgBurn,
    totalDeficit: totalDeficit,
    avgDeficit: avgDeficit,
    estimatedFatLossKg: estimatedFatLossKg,
    totalProtein: totalProtein,
    avgProtein: avgProtein,
    totalCarbs: totalCarbs,
    avgCarbs: avgCarbs,
    totalFat: totalFat,
    avgFat: avgFat,
    proteinPercent: proteinPercent,
    carbsPercent: carbsPercent,
    fatPercent: fatPercent,
    targetDailyCalories: targetDailyCalories,
    targetProtein: plan.meta.targetProtein,
    targetCarbs: plan.meta.targetCarbs,
    targetFat: plan.meta.targetFat,
    totalPlannedTasks: totalPlannedTasks,
    totalDoneTasks: totalDoneTasks,
    taskComplianceRate: taskComplianceRate,
    recordedDays: recordedDays,
    exerciseDays: exerciseDays,
    totalExerciseBurn: totalExerciseBurn,
    exerciseNames: exerciseNames.toList(),
  );
}

List<MonthlyWeekBucket> _buildWeekBuckets(List<MonthlyDaySnapshot> elapsed) {
  if (elapsed.isEmpty) return const [];
  final buckets = <MonthlyWeekBucket>[];
  var current = <MonthlyDaySnapshot>[];

  void flush() {
    if (current.isEmpty) return;
    final first = current.first;
    final last = current.last;
    final fp = parseDate(first.date);
    final lp = parseDate(last.date);
    final label = first.date == last.date
        ? '${fp.m}/${fp.d}'
        : '${fp.m}/${fp.d}-${lp.m}/${lp.d}';

    var eligible = 0;
    var valid = 0;
    var intake = 0;
    var burn = 0;
    var exDays = 0;
    final weighIns = <WeightPoint>[];

    for (final d in current) {
      if (!d.isBeforeStart) eligible++;
      if (d.hasCalorieData) {
        valid++;
        intake += d.summary.intake.round();
        burn += d.summary.burn.round();
        if (d.summary.exerciseBurn > 0) exDays++;
      }
      if (d.actualWeight != null) {
        weighIns.add(WeightPoint(
          date: d.date,
          weight: d.actualWeight!,
          bodyFat: d.actualBodyFat,
        ));
      }
    }

    final totalDef = valid > 0 ? (burn - intake) : 0;
    buckets.add(MonthlyWeekBucket(
      startDate: first.date,
      endDate: last.date,
      label: label,
      elapsedDays: eligible,
      calorieValidDays: valid,
      avgIntake: valid > 0 ? (intake / valid).round() : 0,
      totalDeficit: totalDef,
      avgDeficit: valid > 0 ? (totalDef / valid).round() : 0,
      exerciseDays: exDays,
      weighIns: weighIns,
    ));
    current = <MonthlyDaySnapshot>[];
  }

  for (final d in elapsed) {
    current.add(d);
    if (d.weekday == 7) {
      flush();
    }
  }
  flush();
  return buckets;
}

/// 组装发给 AI 的月度事实数据摘要（免去 AI 算术运算，并串联稀疏称重记录）
String buildMonthlyStatsSummaryForAi(
  MonthlyReportStats stats, {
  UserProfile? profile,
}) {
  final sb = StringBuffer();
  final statusNote = stats.isCurrentMonth ? '截至今日' : '完整整月';
  sb.writeln(
      '【复盘周期】${stats.startDate} 至 ${stats.endDate}（${stats.monthTitle}，$statusNote共 ${stats.elapsedDays} 天，应统计 ${stats.eligibleDays} 天）');
  if (stats.planStartedMidMonth) {
    sb.writeln('【计划起算说明】当前计划于 ${stats.planStartedAt} 开始，此前天数不计入热量统计与打卡率。');
  }

  if (profile != null && profile.complete) {
    sb.writeln(
        '【用户画像】性别：${profile.gender == 'male' ? '男' : '女'}，年龄：${profile.age}岁，身高：${profile.height}cm');
  }

  sb.writeln('【体重与体脂记录（非每日称重，按日期串联）】');
  if (stats.priorWeight != null) {
    final bfStr = stats.priorWeight!.bodyFat != null
        ? '（体脂 ${stats.priorWeight!.bodyFat!.toStringAsFixed(1)}%）'
        : '';
    sb.writeln(
        '- 上期最近参考称重：${stats.priorWeight!.date} ${stats.priorWeight!.weight.toStringAsFixed(2)} kg$bfStr');
  }
  if (stats.weightRecords.isNotEmpty) {
    final pointsText = stats.weightRecords.map((p) {
      final bf = p.bodyFat != null ? '(体脂${p.bodyFat!.toStringAsFixed(1)}%)' : '';
      return '${p.shortDate} ${p.weight.toStringAsFixed(2)}kg$bf';
    }).join(' → ');
    sb.writeln('- 本月共称重 ${stats.weightRecordCount} 次：$pointsText');

    if (stats.hasWeightDelta) {
      final d = stats.weightDelta!;
      final sign = d > 0 ? '+' : '';
      final fromTag = stats.startWeightIsPrior ? '（上期参考）' : '';
      final span = stats.weightSpanDays;
      final spanText = span != null ? '，跨度 $span 天' : '';
      sb.writeln(
          '- 净变化对比：${stats.startWeightDate}$fromTag ${stats.startWeight!.toStringAsFixed(2)} kg ➔ ${stats.endWeightDate} ${stats.endWeight!.toStringAsFixed(2)} kg$spanText（净变化：$sign${d.toStringAsFixed(2)} kg）');
    } else if (stats.weightRecords.length == 1) {
      sb.writeln('- 本月仅记录 1 次称重，暂无上期参考值可用于净变化对比。');
    }

    if (stats.minWeight != null &&
        stats.maxWeight != null &&
        stats.weightRecordCount >= 2) {
      sb.writeln(
          '- 本月称重区间：最高 ${stats.maxWeight!.toStringAsFixed(2)} kg，最低 ${stats.minWeight!.toStringAsFixed(2)} kg');
    }
  } else if (stats.latestCarriedWeight != null) {
    sb.writeln(
        '- 本月暂无新称重记录（沿用最近参考体重：${stats.latestCarriedWeightDate} ${stats.latestCarriedWeight!.toStringAsFixed(2)} kg）');
  } else {
    sb.writeln('- 本月暂无体重记录');
  }

  if (stats.bodyFatDelta != null &&
      stats.startBodyFat != null &&
      stats.endBodyFat != null) {
    final d = stats.bodyFatDelta!;
    final sign = d > 0 ? '+' : '';
    final fromTag = stats.startBodyFatIsPrior ? '（上期参考）' : '';
    sb.writeln(
        '- 体脂率变化：${stats.startBodyFatDate}$fromTag ${stats.startBodyFat!.toStringAsFixed(1)}% ➔ ${stats.endBodyFatDate} ${stats.endBodyFat!.toStringAsFixed(1)}%（$sign${d.toStringAsFixed(1)}%）');
  }

  sb.writeln('【热量收支与缺口（仅统计有效记录 ${stats.calorieValidDays} 天，漏记天数不计为0摄入）】');
  sb.writeln('- 每日目标摄入：${stats.targetDailyCalories} kcal');
  if (stats.calorieValidDays > 0) {
    sb.writeln(
        '- 有效记录日均摄入：${stats.avgIntake} kcal（${stats.calorieValidDays} 天累计 ${stats.totalIntake} kcal）');
    sb.writeln(
        '- 有效记录日均消耗：${stats.avgBurn} kcal（${stats.calorieValidDays} 天累计 ${stats.totalBurn} kcal，含基础消耗与运动）');
    sb.writeln(
        '- 累计热量缺口：${stats.totalDeficit} kcal（日均缺口：${stats.avgDeficit} kcal）');
    sb.writeln('- 理论消耗纯脂肪估算：约 ${stats.estimatedFatLossKg.toStringAsFixed(2)} kg');
  } else {
    sb.writeln('- 本周期暂无饮食/运动热量记录');
  }

  if (stats.calorieValidDays > 0) {
    sb.writeln('【三大宏量营养素日均摄入（按有效记录 ${stats.calorieValidDays} 天）】');
    sb.writeln(
        '- 蛋白质：日均 ${stats.avgProtein}g（供能占比约 ${stats.proteinPercent}%）${stats.targetProtein != null ? '，目标 ${stats.targetProtein}g' : ''}');
    sb.writeln(
        '- 碳水化合物：日均 ${stats.avgCarbs}g（供能占比约 ${stats.carbsPercent}%）${stats.targetCarbs != null ? '，目标 ${stats.targetCarbs}g' : ''}');
    sb.writeln(
        '- 脂肪：日均 ${stats.avgFat}g（供能占比约 ${stats.fatPercent}%）${stats.targetFat != null ? '，目标 ${stats.targetFat}g' : ''}');
  }

  sb.writeln('【执行与运动】');
  sb.writeln(
      '- 计划打卡完成率：${stats.taskComplianceRate}%（共完成 ${stats.totalDoneTasks}/${stats.totalPlannedTasks} 项）');
  sb.writeln(
      '- 有效饮食/运动记录天数：${stats.calorieValidDays}/${stats.eligibleDays} 天（含称重共 ${stats.recordedDays} 天有记录）');
  sb.writeln(
      '- 运动记录：共运动 ${stats.exerciseDays} 天，总计额外消耗 ${stats.totalExerciseBurn} kcal');
  if (stats.exerciseNames.isNotEmpty) {
    sb.writeln('- 主要运动项目：${stats.exerciseNames.join('、')}');
  }

  if (stats.weekBuckets.isNotEmpty) {
    sb.writeln('【按周分段执行摘要（辅助串联称重间隔）】');
    for (final b in stats.weekBuckets) {
      final wText = b.weighIns.isEmpty
          ? '无称重'
          : '称重 ${b.weighIns.map((p) => '${p.shortDate} ${p.weight.toStringAsFixed(1)}kg').join('、')}';
      if (b.calorieValidDays > 0) {
        final defSign = b.avgDeficit >= 0 ? '+' : '';
        sb.writeln(
            '- ${b.label}：有效记录 ${b.calorieValidDays} 天，日均摄入 ${b.avgIntake} kcal，日均缺口 $defSign${b.avgDeficit} kcal，运动 ${b.exerciseDays} 天，$wText');
      } else {
        sb.writeln('- ${b.label}：无饮食/运动记录，$wText');
      }
    }
  }

  return sb.toString();
}

/// 组装「一键复制向外部 AI 提问」的完整 Prompt
String buildExternalMonthlyAiPrompt(
  MonthlyReportStats stats, {
  UserProfile? profile,
}) {
  final summary = buildMonthlyStatsSummaryForAi(stats, profile: profile);
  final periodDesc = stats.isCurrentMonth ? '本月月初截至今日' : '该完整自然月';
  return '''你是资深临床营养师与国家级运动减脂教练。
以下是我在减脂记录 App 中统计出的$periodDesc真实减脂数据。
提示：我并非每天称重，一般会隔几天甚至一周以上才称一次，请串联全部带日期的称重记录（含上期参考称重）以及按周分段的热量缺口来综合分析。

$summary

请根据以上客观数据，为我出具一份高质量的【减脂月度复盘与后续指导】：

1. 🌟【本阶段整体点评】（150~260字）：
   - 串联全部称重记录评价减脂趋势与掉秤节奏，并对照有效记录期的理论缺口判断是否匹配；
   - 分析我的饮食结构优缺点（如：蛋白质是否达标、脂肪是否偏高、热量缺口是否过大或偏小）；
   - 评价运动频次与记录连续性。

2. 🎯【接下来减脂建议】（务必具体、可落地，3条清晰行动指令）：
   - 摄入目标或宏量营养素微调建议；
   - 三餐具体微习惯改进（如：“早餐增加一个水煮蛋提升饱腹感”、“外卖菜少喝汤减少隐藏油脂”等）；
   - 运动与称重/记录节奏建议（不要求每天焦虑称重，给出更稳健的追踪方式）。

3. 💡【教练寄语与心态锦囊】（50~100字）：
   - 针对波动期、平台期或长期主义给一句真诚暖心的支持与提醒。

要求：
- 语气专业温和、像有温度的私人专属教练；
- 拒绝假大空的套话，不要把漏记天数误判为绝食，也不要凭空编造数据；
- 建议不限定于“下周”，请以当下阶段可持续落地为准。''';
}

/// 组装完整 Markdown 文本报告
String buildFullMonthlyMarkdownReport({
  required MonthlyReportStats stats,
  required String headline,
  required String review,
  required List<String> suggestions,
  required String encouragement,
  UserProfile? profile,
}) {
  final sb = StringBuffer();
  sb.writeln('# 🌿 知轻 · 减脂月度复盘报告（${stats.monthTitle}）');
  sb.writeln('> 周期：${stats.startDate} 至 ${stats.endDate}（${stats.rangeLabel}）\n');

  sb.writeln('## 📊 本月核心数据看板');
  if (stats.hasWeightDelta) {
    final d = stats.weightDelta!;
    final sign = d > 0 ? '+' : '';
    final fromTag = stats.startWeightIsPrior ? '(上期)' : '';
    sb.writeln(
        '- **体重变化**：${stats.startWeightDate}$fromTag ${stats.startWeight!.toStringAsFixed(2)} kg ➔ ${stats.endWeightDate} ${stats.endWeight!.toStringAsFixed(2)} kg（**$sign${d.toStringAsFixed(2)} kg**）');
  } else if (stats.weightRecords.length == 1) {
    final p = stats.weightRecords.first;
    sb.writeln('- **本月称重**：${p.date} ${p.weight.toStringAsFixed(2)} kg（仅 1 次记录）');
  } else if (stats.latestCarriedWeight != null) {
    sb.writeln(
        '- **本月称重**：暂无新记录（最近参考：${stats.latestCarriedWeightDate} ${stats.latestCarriedWeight!.toStringAsFixed(2)} kg）');
  }
  if (stats.calorieValidDays > 0) {
    sb.writeln(
        '- **热量收支**：日均摄入 ${stats.avgIntake} kcal / 日均消耗 ${stats.avgBurn} kcal（按有效记录 ${stats.calorieValidDays} 天）');
    sb.writeln(
        '- **累计缺口**：${stats.totalDeficit} kcal（日均 ${stats.avgDeficit} kcal，理论减脂约 ${stats.estimatedFatLossKg.toStringAsFixed(2)} kg）');
    sb.writeln(
        '- **营养宏量**：蛋白质 ${stats.avgProtein}g (${stats.proteinPercent}%) · 碳水 ${stats.avgCarbs}g (${stats.carbsPercent}%) · 脂肪 ${stats.avgFat}g (${stats.fatPercent}%)');
  }
  sb.writeln(
      '- **执行完成**：打卡率 ${stats.taskComplianceRate}% · 有效记录 ${stats.calorieValidDays}/${stats.eligibleDays} 天 · 称重 ${stats.weightRecordCount} 次 · 运动 ${stats.exerciseDays} 天（消耗 ${stats.totalExerciseBurn} kcal）\n');

  if (stats.weightRecords.isNotEmpty) {
    sb.writeln('### ⚖️ 称重记录轨迹');
    final line = stats.timelineWeightPoints
        .map((p) => '${p.shortDate}${p.isPriorReference ? '(上期)' : ''} ${p.weight.toStringAsFixed(2)}kg')
        .join(' → ');
    sb.writeln('$line\n');
  }

  sb.writeln('---');
  sb.writeln('## 🤖 AI 营养师复盘与指导');
  if (headline.isNotEmpty) {
    sb.writeln('### 🌟 $headline\n');
  }
  if (review.isNotEmpty) {
    sb.writeln('### 📋 本阶段点评\n$review\n');
  }
  if (suggestions.isNotEmpty) {
    sb.writeln('### 🎯 接下来减脂建议');
    for (var i = 0; i < suggestions.length; i++) {
      sb.writeln('${i + 1}. ${suggestions[i]}');
    }
    sb.writeln();
  }
  if (encouragement.isNotEmpty) {
    sb.writeln('### 💡 教练寄语\n> $encouragement\n');
  }

  sb.writeln('---\n*由「知轻」减脂助手生成 · 把日子过轻一点*');
  return sb.toString();
}
