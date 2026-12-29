import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jianfei_dazi/models/plan_data.dart';
import 'package:jianfei_dazi/models/records.dart';
import 'package:jianfei_dazi/models/settings.dart';
import 'package:jianfei_dazi/pages/today/day_meal_detail_page.dart';
import 'package:jianfei_dazi/pages/today/today_page.dart';
import 'package:jianfei_dazi/providers/app_provider.dart';
import 'package:jianfei_dazi/providers/onboarding_provider.dart';
import 'package:jianfei_dazi/providers/plan_provider.dart';
import 'package:jianfei_dazi/providers/preset_provider.dart';
import 'package:jianfei_dazi/providers/record_provider.dart';
import 'package:jianfei_dazi/providers/settings_provider.dart';
import 'package:jianfei_dazi/providers/theme_provider.dart';
import 'package:jianfei_dazi/providers/usage_provider.dart';
import 'package:jianfei_dazi/services/storage_service.dart';
import 'package:jianfei_dazi/utils/calorie_utils.dart';
import 'package:jianfei_dazi/utils/date_utils.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget wrapToday({
    required RecordProvider recordProv,
    required PlanProvider planProv,
    required SettingsProvider settingsProv,
    required OnboardingProvider onboardingProv,
    required UsageProvider usageProv,
    required AppProvider appProv,
    required PresetProvider presetProv,
    required ThemeProvider themeProv,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: recordProv),
        ChangeNotifierProvider.value(value: planProv),
        ChangeNotifierProvider.value(value: settingsProv),
        ChangeNotifierProvider.value(value: onboardingProv),
        ChangeNotifierProvider.value(value: usageProv),
        ChangeNotifierProvider.value(value: appProv),
        ChangeNotifierProvider.value(value: presetProv),
        ChangeNotifierProvider.value(value: themeProv),
      ],
      child: const MaterialApp(
        home: TodayPage(),
      ),
    );
  }

  group('修改记录：手动切换餐次（早餐/午餐/晚餐/加餐，允许不唯一）', () {
    late StorageService storage;
    late RecordProvider recordProv;
    late PlanProvider planProv;
    late SettingsProvider settingsProv;
    late OnboardingProvider onboardingProv;
    late UsageProvider usageProv;
    late AppProvider appProv;
    late PresetProvider presetProv;
    late ThemeProvider themeProv;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      storage = StorageService.instance;
      await storage.init();
      appProv = AppProvider();
      usageProv = UsageProvider(storage);
      recordProv = RecordProvider(storage);
      presetProv = PresetProvider();
      themeProv = ThemeProvider(storage);
      settingsProv = SettingsProvider(storage);
      planProv = PlanProvider(storage, settingsProv, recordProv);
      onboardingProv = OnboardingProvider(storage, planProv, settingsProv, recordProv);
    });

    testWidgets('将早餐改为午餐（已有另一顿午餐时允许共存，两顿午餐均计入摄入）', (tester) async {
      final today = todayStr();
      recordProv.store.dayEntries[today] = [
        DayEntry(
          id: 'meal_b1',
          kind: 'meal',
          slot: 'breakfast',
          time: '08:00',
          content: '第一顿误录早餐',
          calories: 400,
          source: 'qq_bot',
          detached: true,
          caloriesDirty: true,
        ),
        DayEntry(
          id: 'meal_l1',
          kind: 'meal',
          slot: 'lunch',
          time: '12:00',
          content: '鸡胸肉套餐',
          calories: 550,
          source: 'qq_bot',
          detached: true,
          caloriesDirty: true,
        ),
      ];
      recordProv.store.checkRecords[today] = {
        'temp:meal_b1': CheckEntry(checkedAt: 1000),
        'temp:meal_l1': CheckEntry(checkedAt: 2000),
      };

      await tester.pumpWidget(wrapToday(
        recordProv: recordProv,
        planProv: planProv,
        settingsProv: settingsProv,
        onboardingProv: onboardingProv,
        usageProv: usageProv,
        appProv: appProv,
        presetProv: presetProv,
        themeProv: themeProv,
      ));
      await tester.pumpAndSettle();

      // 点击第一条餐食进入详情页 -> 点击「修改记录」
      await tester.tap(find.text('第一顿误录早餐'));
      await tester.pumpAndSettle();
      expect(find.byType(DayMealDetailPage), findsOneWidget);

      await tester.tap(find.text('修改记录'));
      await tester.pumpAndSettle();

      // 弹窗内应展示四个餐次选项
      expect(find.text('餐次：'), findsOneWidget);
      expect(find.text('早餐'), findsWidgets);
      expect(find.text('午餐'), findsWidgets);
      expect(find.text('晚餐'), findsWidgets);
      expect(find.text('加餐'), findsWidgets);

      // 选择弹窗内的「午餐」并保存
      final lunchChip = find.descendant(
        of: find.byType(SingleChildScrollView).last,
        matching: find.text('午餐'),
      );
      await tester.tap(lunchChip);
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final entries = recordProv.store.dayEntries[today]!;
      final lunches = entries.where((e) => e.slot == 'lunch').toList();
      expect(lunches.length, 2);
      expect(lunches.map((e) => e.id).toSet(), {'meal_b1', 'meal_l1'});
      expect(recordProv.isEntryChecked(today, lunches.firstWhere((e) => e.id == 'meal_b1')), isTrue);

      final summary = dailySummary(PlanData.empty(), AppSettings.defaults(), recordProv.store, today);
      expect(summary.intake, 950);
    });

    testWidgets('计划餐食仅修改餐次后标记 detached，syncDayEntries 不会覆盖回原餐次', (tester) async {
      final today = todayStr();
      final weekday = parseDate(today).weekday;
      final planMeal = MealItem(
        id: 'pm_b1',
        type: 'breakfast',
        name: '全麦面包+牛奶',
        time: '08:00',
        calories: 320,
        days: [weekday],
      );
      planProv.plan = PlanData(
        meta: PlanMeta(startedAt: today),
        meals: [planMeal],
      );
      await recordProv.syncDayEntries(today, planProv.plan);

      await tester.pumpWidget(wrapToday(
        recordProv: recordProv,
        planProv: planProv,
        settingsProv: settingsProv,
        onboardingProv: onboardingProv,
        usageProv: usageProv,
        appProv: appProv,
        presetProv: presetProv,
        themeProv: themeProv,
      ));
      await tester.pumpAndSettle();

      // 直接点击卡片上的编辑图标打开编辑弹窗
      await tester.tap(find.byIcon(Icons.edit_outlined).first);
      await tester.pumpAndSettle();

      final dinnerChip = find.descendant(
        of: find.byType(SingleChildScrollView).last,
        matching: find.text('晚餐'),
      );
      await tester.tap(dinnerChip);
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final updated = recordProv.store.dayEntries[today]!.firstWhere((e) => e.planItemId == 'pm_b1');
      expect(updated.slot, 'dinner');
      expect(updated.detached, isTrue);

      // 再次 syncDayEntries（即便未打卡）也不得把餐次回滚为 breakfast
      await recordProv.syncDayEntries(today, planProv.plan);
      final afterSync = recordProv.store.dayEntries[today]!.where((e) => e.planItemId == 'pm_b1').toList();
      expect(afterSync.length, 1);
      expect(afterSync.first.slot, 'dinner');
    });

    testWidgets('非计划加餐改为午餐时保留已打卡状态，避免摄入丢失', (tester) async {
      final today = todayStr();
      recordProv.store.dayEntries[today] = [
        DayEntry(
          id: 'snack_1',
          kind: 'meal',
          slot: 'snack',
          time: '15:00',
          content: '三明治',
          calories: 360,
          source: 'manual',
          detached: true,
          caloriesDirty: true,
        ),
      ];
      // 故意不写入 checkRecords：加餐默认视为已吃

      await tester.pumpWidget(wrapToday(
        recordProv: recordProv,
        planProv: planProv,
        settingsProv: settingsProv,
        onboardingProv: onboardingProv,
        usageProv: usageProv,
        appProv: appProv,
        presetProv: presetProv,
        themeProv: themeProv,
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('三明治'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改记录'));
      await tester.pumpAndSettle();

      final lunchChip = find.descendant(
        of: find.byType(SingleChildScrollView).last,
        matching: find.text('午餐'),
      );
      await tester.tap(lunchChip);
      await tester.pumpAndSettle();

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final updated = recordProv.store.dayEntries[today]!.firstWhere((e) => e.id == 'snack_1');
      expect(updated.slot, 'lunch');
      expect(recordProv.isEntryChecked(today, updated), isTrue);
      final summary = dailySummary(PlanData.empty(), AppSettings.defaults(), recordProv.store, today);
      expect(summary.intake, 360);
    });
  });
}
