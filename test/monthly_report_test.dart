/// 月度减脂复盘报告单元与组件测试
/// 重点覆盖：本月 1 日至今日范围、历史整月、非每日称重跨月串联、漏记天不计为 0 摄入、
/// AI Prompt/Markdown 组装、月报海报渲染与月份切换交互
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:jianfei_dazi/models/onboarding.dart';
import 'package:jianfei_dazi/models/plan_data.dart';
import 'package:jianfei_dazi/models/records.dart';
import 'package:jianfei_dazi/models/settings.dart';
import 'package:jianfei_dazi/models/weight.dart';
import 'package:jianfei_dazi/pages/stats/monthly_report_page.dart';
import 'package:jianfei_dazi/providers/onboarding_provider.dart';
import 'package:jianfei_dazi/providers/plan_provider.dart';
import 'package:jianfei_dazi/providers/record_provider.dart';
import 'package:jianfei_dazi/providers/settings_provider.dart';
import 'package:jianfei_dazi/providers/usage_provider.dart';
import 'package:jianfei_dazi/services/ai_service.dart';
import 'package:jianfei_dazi/services/storage_service.dart';
import 'package:jianfei_dazi/theme/app_theme.dart';
import 'package:jianfei_dazi/utils/monthly_report_utils.dart';
import 'package:jianfei_dazi/widgets/monthly_report_poster.dart';

PlanData _samplePlan({String startedAt = '2026-11-01'}) => PlanData(
      version: '1.0',
      meta: PlanMeta(
        planName: '稳健减脂计划',
        startedAt: startedAt,
        dailyCalorieTarget: 1500,
        targetProtein: 80,
        targetCarbs: 150,
        targetFat: 45,
      ),
      meals: [
        MealItem(
          id: 'm1',
          name: '早餐',
          time: '07:30',
          calories: 400,
          protein: 25,
          carbs: 45,
          fat: 12,
          days: const [1, 2, 3, 4, 5, 6, 7],
        ),
        MealItem(
          id: 'm2',
          name: '午餐',
          time: '12:00',
          calories: 600,
          protein: 35,
          carbs: 65,
          fat: 18,
          days: const [1, 2, 3, 4, 5, 6, 7],
        ),
      ],
      exercises: [
        ExerciseItem(
          id: 'e1',
          name: '慢跑30分钟',
          time: '18:30',
          duration: 30,
          caloriesBurned: 250,
          days: const [1, 3, 5],
        ),
      ],
    );

void main() {
  group('MonthlyReportStats 周期与数据聚合测试', () {
    test('当前月默认统计 1 日截至今日，并串联月内稀疏称重与上期参考值', () {
      final plan = _samplePlan(startedAt: '2026-11-01');
      final settings = AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500);
      final store = RecordStore();

      // 上期参考称重（11月28日）
      store.weightRecords.records['2026-11-28'] =
          WeightEntry(weight: 69.0, bmr: 1400, updatedAt: 1, bodyFat: 24.0);
      // 本月间隔称重（隔7天称一次）
      store.weightRecords.records['2026-12-03'] =
          WeightEntry(weight: 68.5, bmr: 1400, updatedAt: 2, bodyFat: 23.6);
      store.weightRecords.records['2026-12-10'] =
          WeightEntry(weight: 67.9, bmr: 1400, updatedAt: 3);
      store.weightRecords.records['2026-12-17'] =
          WeightEntry(weight: 67.2, bmr: 1400, updatedAt: 4, bodyFat: 22.8);

      // 仅记录 12-03 和 12-04 两天饮食，其余天漏记（绝不能把漏记天算成 0 摄入制造假缺口）
      store.checkRecords['2026-12-03'] = {
        'meal:m1': CheckEntry(checkedAt: 1),
        'meal:m2': CheckEntry(checkedAt: 2),
      };
      store.checkRecords['2026-12-04'] = {
        'meal:m1': CheckEntry(checkedAt: 3),
        'meal:m2': CheckEntry(checkedAt: 4),
      };

      final stats = calculateMonthlyReportStats(
        plan: plan,
        settings: settings,
        records: store,
        profile: UserProfile(gender: 'female', age: 26, height: 165, weight: 68.5),
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );

      expect(stats.startDate, '2026-12-01');
      expect(stats.endDate, '2026-12-21');
      expect(stats.isCurrentMonth, isTrue);
      expect(stats.elapsedDays, 21);
      expect(stats.eligibleDays, 21);
      expect(stats.days.length, 31);

      // 体重串联：月内 3 次，起点 12-03 68.5，终点 12-17 67.2，跨度 14 天
      expect(stats.weightRecordCount, 3);
      expect(stats.startWeight, 68.5);
      expect(stats.startWeightIsPrior, isFalse);
      expect(stats.endWeight, 67.2);
      expect(stats.weightDelta, closeTo(-1.3, 0.001));
      expect(stats.weightSpanDays, 14);
      expect(stats.minWeight, 67.2);
      expect(stats.maxWeight, 68.5);
      // 时间轴包含上期参考点
      expect(stats.timelineWeightPoints.length, 4);
      expect(stats.timelineWeightPoints.first.isPriorReference, isTrue);
      expect(stats.timelineWeightPoints.first.date, '2026-11-28');

      // 体脂串联：12-03 23.6 -> 12-17 22.8
      expect(stats.bodyFatDelta, closeTo(-0.8, 0.001));

      // 热量仅按有效记录 2 天统计：每日摄入 1000，基础消耗 1400*1.2=1680，缺口 680/天
      expect(stats.calorieValidDays, 2);
      expect(stats.avgIntake, 1000);
      expect(stats.avgBurn, 1680);
      expect(stats.totalDeficit, 1360);
      expect(stats.avgDeficit, 680);

      // 有记录天数含仅称重天（12-03, 12-04, 12-10, 12-17）
      expect(stats.recordedDays, 4);
      // 2026年12月：1-6(周二至周日), 7-13, 14-20, 21 共 4 个自然周段
      expect(stats.weekBuckets.length, 4);
    });

    test('本月仅称重 1 次时，自动衔接上期参考称重计算跨月净变化', () {
      final store = RecordStore();
      store.weightRecords.records['2026-11-28'] =
          WeightEntry(weight: 68.3, bmr: 1400, updatedAt: 1, bodyFat: 23.5);
      store.weightRecords.records['2026-12-10'] =
          WeightEntry(weight: 67.5, bmr: 1400, updatedAt: 2, bodyFat: 22.9);

      final stats = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );

      expect(stats.weightRecordCount, 1);
      expect(stats.startWeightIsPrior, isTrue);
      expect(stats.startWeightDate, '2026-11-28');
      expect(stats.startWeight, 68.3);
      expect(stats.endWeightDate, '2026-12-10');
      expect(stats.endWeight, 67.5);
      expect(stats.weightDelta, closeTo(-0.8, 0.001));
      expect(stats.weightSpanDays, 12);
      expect(stats.hasWeightDelta, isTrue);
      expect(stats.bodyFatDelta, closeTo(-0.6, 0.001));
    });

    test('仅 1 次称重且无上期记录时，不伪造 0.00 kg 净变化；0 次称重时仅保留沿用参考', () {
      final storeOne = RecordStore();
      storeOne.weightRecords.records['2026-12-10'] =
          WeightEntry(weight: 67.5, bmr: 1400, updatedAt: 1);

      final statsOne = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: storeOne,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );
      expect(statsOne.weightRecordCount, 1);
      expect(statsOne.hasWeightDelta, isFalse);
      expect(statsOne.weightDelta, isNull);
      expect(statsOne.hasSufficientData, isTrue);

      final storeZero = RecordStore();
      storeZero.weightRecords.records['2026-11-20'] =
          WeightEntry(weight: 68.8, bmr: 1400, updatedAt: 1);
      final statsZero = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: storeZero,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );
      expect(statsZero.weightRecordCount, 0);
      expect(statsZero.hasWeightDelta, isFalse);
      expect(statsZero.latestCarriedWeight, 68.8);
      expect(statsZero.latestCarriedWeightDate, '2026-11-20');
      expect(statsZero.hasSufficientData, isFalse);
    });

    test('计划月中启动时跳过开始日之前的天数，历史整月与未来月钳制准确', () {
      final plan = _samplePlan(startedAt: '2026-12-15');
      final store = RecordStore();

      final midStart = calculateMonthlyReportStats(
        plan: plan,
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );
      expect(midStart.planStartedMidMonth, isTrue);
      expect(midStart.eligibleDays, 7); // 12-15..12-21
      expect(midStart.totalPlannedTasks, greaterThan(0));

      final pastMonth = calculateMonthlyReportStats(
        plan: _samplePlan(startedAt: '2026-10-01'),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 11,
        today: '2026-12-21',
      );
      expect(pastMonth.isCurrentMonth, isFalse);
      expect(pastMonth.startDate, '2026-11-01');
      expect(pastMonth.endDate, '2026-11-30');
      expect(pastMonth.elapsedDays, 30);

      final clampedFuture = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2027,
        month: 3,
        today: '2026-12-21',
      );
      expect(clampedFuture.year, 2026);
      expect(clampedFuture.month, 12);
      expect(clampedFuture.endDate, '2026-12-21');
    });

    test('仅提取已打卡计划运动与计划外运动（含子项目），忽略未打卡计划运动', () {
      final store = RecordStore();
      store.dayEntries['2026-12-08'] = [
        DayEntry(
          id: 'p1',
          kind: 'exercise',
          content: '未打卡训练',
          calories: 200,
          source: 'plan',
          planItemId: 'p1',
        ),
        DayEntry(
          id: 'p2',
          kind: 'exercise',
          content: '综合训练',
          calories: 260,
          source: 'plan',
          planItemId: 'p2',
          items: const [
            FoodBreakdownItem(name: '波比跳', portion: '30个', calories: 120),
            FoodBreakdownItem(name: '跳绳', portion: '1000个', calories: 140),
          ],
        ),
        DayEntry(
          id: 't1',
          kind: 'exercise',
          content: '晚间快走',
          calories: 140,
          source: 'manual',
        ),
      ];
      store.checkRecords['2026-12-08'] = {
        'exercise:p2': CheckEntry(checkedAt: 1),
      };

      final stats = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );
      expect(stats.exerciseDays, 1);
      expect(stats.totalExerciseBurn, 400);
      expect(stats.exerciseNames, isNot(contains('未打卡训练')));
      expect(stats.exerciseNames, containsAll(['波比跳', '跳绳', '晚间快走']));
    });
  });

  group('Prompt、Markdown 与月度文本解析测试', () {
    test('摘要包含按日期称重、上期参考与按周分段执行信息', () {
      final store = RecordStore();
      store.weightRecords.records['2026-11-28'] =
          WeightEntry(weight: 69.0, bmr: 1400, updatedAt: 1);
      store.weightRecords.records['2026-12-03'] =
          WeightEntry(weight: 68.5, bmr: 1400, updatedAt: 2);
      store.weightRecords.records['2026-12-17'] =
          WeightEntry(weight: 67.2, bmr: 1400, updatedAt: 3);
      store.checkRecords['2026-12-03'] = {
        'meal:m1': CheckEntry(checkedAt: 1),
      };

      final stats = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );

      final summary = buildMonthlyStatsSummaryForAi(stats);
      expect(summary, contains('2026-12-01 至 2026-12-21'));
      expect(summary, contains('上期最近参考称重：2026-11-28 69.00 kg'));
      expect(summary, contains('12/3 68.50kg → 12/17 67.20kg'));
      expect(summary, contains('按周分段执行摘要'));

      final prompt = buildExternalMonthlyAiPrompt(stats);
      expect(prompt, contains('并非每天称重'));
      expect(prompt, contains('【减脂月度复盘与后续指导】'));
      expect(prompt, contains('【接下来减脂建议】'));

      final md = buildFullMonthlyMarkdownReport(
        stats: stats,
        headline: '稳步下降',
        review: '月度节奏良好。',
        suggestions: ['补足蛋白质'],
        encouragement: '保持节奏！',
      );
      expect(md, contains('# 🌿 知轻 · 减脂月度复盘报告（2026年12月）'));
      expect(md, contains('称重记录轨迹'));
      expect(md, contains('补足蛋白质'));
    });

    test('parseWeeklyAdvice 支持月度纯文本降级标签与自定义默认标题', () {
      const raw = '''
【本阶段点评】
本月虽只称重 3 次，但整体稳步向下。

【接下来减脂建议】
1. 早餐加一个水煮蛋
2. 维持每 5-7 天同条件下称重

【教练寄语】
长期主义最稳妥。
''';
      final result = parseWeeklyAdvice(raw, defaultHeadline: '减脂月度复盘与建议');
      expect(result.headline, '减脂月度复盘与建议');
      expect(result.review, contains('整体稳步向下'));
      expect(result.suggestions.length, 2);
      expect(result.encouragement, contains('长期主义'));
    });
  });

  group('MonthlyReportPoster 与 MonthlyReportPage 组件测试', () {
    testWidgets('MonthlyReportPoster 正常渲染月度日历、称重轨迹与长标题 AI 建议无溢出',
        (tester) async {
      final store = RecordStore();
      store.weightRecords.records['2026-11-28'] =
          WeightEntry(weight: 69.0, bmr: 1400, updatedAt: 1);
      store.weightRecords.records['2026-12-03'] =
          WeightEntry(weight: 68.5, bmr: 1400, updatedAt: 2);
      store.weightRecords.records['2026-12-10'] =
          WeightEntry(weight: 67.9, bmr: 1400, updatedAt: 3);
      store.weightRecords.records['2026-12-17'] =
          WeightEntry(weight: 67.2, bmr: 1400, updatedAt: 4);
      store.checkRecords['2026-12-03'] = {
        'meal:m1': CheckEntry(checkedAt: 1),
        'meal:m2': CheckEntry(checkedAt: 2),
      };

      final stats = calculateMonthlyReportStats(
        plan: _samplePlan(),
        settings: AppSettings(bmr: 1400, tdee: 1680, dailyCalorieTarget: 1500),
        records: store,
        year: 2026,
        month: 12,
        today: '2026-12-21',
      );
      const advice = WeeklyAdviceResult(
        headline: '稳步下降且缺口合理，蛋白可以再补足一些',
        review: '本月隔周称重记录连贯清晰，整体呈稳健下降趋势。',
        suggestions: ['早餐补一颗水煮蛋', '继续保持 5-7 天空腹称重习惯'],
        encouragement: '慢就是快，你做得很好！',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(
            body: SingleChildScrollView(
              child: MonthlyReportPoster(stats: stats, advice: advice),
            ),
          ),
        ),
      );

      expect(find.text('知轻 · 减脂月报'), findsOneWidget);
      expect(find.text('月度复盘与建议'), findsOneWidget);
      expect(find.text('称重记录轨迹'), findsOneWidget);
      expect(find.text('月度收支日历'), findsOneWidget);
      expect(find.text('-1.30 kg'), findsOneWidget);
      expect(find.text('本阶段点评'), findsOneWidget);
      expect(find.text('接下来减脂建议'), findsOneWidget);
    });

    testWidgets('MonthlyReportPage 支持切换上月与回到本月，并禁用未来月', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final storage = StorageService.instance;
      await storage.init();

      final usageProvider = UsageProvider(storage);
      final recordProvider = RecordProvider(storage);
      final settingsProvider = SettingsProvider(storage);
      final planProvider = PlanProvider(storage, settingsProvider, recordProvider);
      final onboardingProvider =
          OnboardingProvider(storage, planProvider, settingsProvider, recordProvider);

      final now = DateTime.now();
      final curTitle = '${now.year}年${now.month}月';
      final prev = DateTime(now.year, now.month - 1);
      final prevTitle = '${prev.year}年${prev.month}月';

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: planProvider),
            ChangeNotifierProvider.value(value: recordProvider),
            ChangeNotifierProvider.value(value: settingsProvider),
            ChangeNotifierProvider.value(value: onboardingProvider),
            ChangeNotifierProvider.value(value: usageProvider),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            home: const MonthlyReportPage(),
          ),
        ),
      );

      expect(find.text('减脂月度复盘'), findsOneWidget);
      expect(find.text(curTitle), findsNWidgets(2)); // 选择栏 + 海报顶栏
      expect(find.text('回本月'), findsNothing);

      final nextBtn = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.chevron_right),
      );
      expect(nextBtn.onPressed, isNull);

      await tester.tap(find.widgetWithIcon(IconButton, Icons.chevron_left));
      await tester.pumpAndSettle();

      expect(find.text(prevTitle), findsNWidgets(2));
      expect(find.text('回本月'), findsOneWidget);

      await tester.tap(find.text('回本月'));
      await tester.pumpAndSettle();

      expect(find.text(curTitle), findsNWidgets(2));
      expect(find.text('回本月'), findsNothing);
    });
  });
}
