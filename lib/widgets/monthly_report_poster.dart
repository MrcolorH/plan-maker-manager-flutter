/// 月报长图海报组件：用于在 App 内展示，并可通过 RepaintBoundary 导出高清长图分享
/// 专为「非每日称重、整月/月初至今复盘」设计：包含真实称重轨迹图与月度收支日历热力图
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/ai_service.dart';
import '../theme/app_theme.dart';
import '../utils/date_utils.dart';
import '../utils/monthly_report_utils.dart';

export 'weekly_report_poster.dart' show captureBoundaryToPng;

class MonthlyReportPoster extends StatelessWidget {
  final MonthlyReportStats stats;
  final WeeklyAdviceResult? advice;
  final bool isScreenshotMode;

  const MonthlyReportPoster({
    super.key,
    required this.stats,
    this.advice,
    this.isScreenshotMode = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(isScreenshotMode ? 0 : 20),
        boxShadow: isScreenshotMode
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.04),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeader(),
          const SizedBox(height: 18),
          _buildHeroMetrics(),
          if (stats.weightRecords.isNotEmpty) ...[
            const SizedBox(height: 18),
            _buildWeightTrajectory(),
          ],
          if (stats.days.isNotEmpty) ...[
            const SizedBox(height: 18),
            _buildMonthlyCalendarGrid(),
          ],
          const SizedBox(height: 18),
          _buildMacroDistribution(),
          if (stats.totalExerciseBurn > 0 || stats.exerciseDays > 0) ...[
            const SizedBox(height: 18),
            _buildExerciseCard(),
          ],
          if (advice != null) ...[
            const SizedBox(height: 22),
            _buildAiAdviceSection(),
          ],
          const SizedBox(height: 22),
          _buildFooter(),
        ],
      ),
    );
  }

  // ---------- 顶部抬头 ----------
  Widget _buildHeader() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.primaryBg,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('🌿', style: TextStyle(fontSize: 12)),
                  SizedBox(width: 4),
                  Text(
                    '知轻 · 减脂月报',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: AppColors.primary,
                    ),
                  ),
                ],
              ),
            ),
            const Spacer(),
            Text(
              stats.monthTitle,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSub,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        const Text(
          '月度复盘与建议',
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.bold,
            color: AppColors.text,
            letterSpacing: -0.5,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          stats.rangeLabel,
          style: const TextStyle(fontSize: 12, color: AppColors.textSub),
        ),
      ],
    );
  }

  // ---------- 核心成果 4 宫格 ----------
  Widget _buildHeroMetrics() {
    final String wValue;
    final Color wColor;
    final String wSub;

    if (stats.hasWeightDelta) {
      final d = stats.weightDelta!;
      wValue = '${d > 0 ? '+' : ''}${d.toStringAsFixed(2)} kg';
      wColor = d <= 0 ? AppColors.primary : AppColors.orange;
      final sp = parseDate(stats.startWeightDate!);
      final ep = parseDate(stats.endWeightDate!);
      final fromPrefix = stats.startWeightIsPrior ? '上期 ' : '';
      wSub =
          '$fromPrefix${sp.m}/${sp.d} ${stats.startWeight!.toStringAsFixed(1)} ➔ ${ep.m}/${ep.d} ${stats.endWeight!.toStringAsFixed(1)}';
    } else if (stats.weightRecords.length == 1) {
      final p = stats.weightRecords.first;
      wValue = '${p.weight.toStringAsFixed(2)} kg';
      wColor = AppColors.text;
      wSub = '${p.shortDate} 称重（本月仅1次）';
    } else if (stats.latestCarriedWeight != null &&
        stats.latestCarriedWeightDate != null) {
      final cp = parseDate(stats.latestCarriedWeightDate!);
      wValue = '--';
      wColor = AppColors.textSub;
      wSub = '本月未称重 · 参考 ${cp.m}/${cp.d} ${stats.latestCarriedWeight!.toStringAsFixed(1)}kg';
    } else {
      wValue = '--';
      wColor = AppColors.textSub;
      wSub = '本月暂无称重记录';
    }

    final hasCal = stats.calorieValidDays > 0;
    final deficit = stats.totalDeficit;
    final defValue = hasCal ? '${deficit > 0 ? '+' : ''}$deficit kcal' : '--';
    final defColor = hasCal
        ? (deficit >= 0 ? AppColors.primary : AppColors.danger)
        : AppColors.textSub;
    final defSub = hasCal
        ? '有效 ${stats.calorieValidDays} 天 · 日均 ${stats.avgDeficit}'
        : '暂无饮食/运动记录';

    final fatValue =
        hasCal ? '约 ${stats.estimatedFatLossKg.toStringAsFixed(2)} kg' : '--';
    final fatSub = hasCal ? '基于 7700 kcal 纯脂' : '记录饮食/运动后估算';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.tagBg,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: _metricCell(
                  label: '体重变化',
                  value: wValue,
                  valueColor: wColor,
                  subLabel: wSub,
                ),
              ),
              Container(width: 1, height: 44, color: AppColors.chartGray),
              Expanded(
                child: _metricCell(
                  label: '累计热量缺口',
                  value: defValue,
                  valueColor: defColor,
                  subLabel: defSub,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
              height: 1, color: AppColors.chartGray.withValues(alpha: 0.5)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _metricCell(
                  label: '理论减脂估算',
                  value: fatValue,
                  valueColor: hasCal ? AppColors.text : AppColors.textSub,
                  subLabel: fatSub,
                ),
              ),
              Container(width: 1, height: 44, color: AppColors.chartGray),
              Expanded(
                child: _metricCell(
                  label: '记录与打卡',
                  value: '${stats.taskComplianceRate}%',
                  valueColor: AppColors.text,
                  subLabel:
                      '有效 ${stats.calorieValidDays}/${stats.eligibleDays} 天 · 称重 ${stats.weightRecordCount} 次',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metricCell({
    required String label,
    required String value,
    required Color valueColor,
    required String subLabel,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Column(
        children: [
          Text(label,
              style: const TextStyle(fontSize: 11, color: AppColors.textSub)),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.bold,
                color: valueColor,
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subLabel,
            style: const TextStyle(fontSize: 9.5, color: AppColors.textFaint),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  // ---------- 称重记录轨迹（按真实日期间距绘制，串联稀疏称重） ----------
  Widget _buildWeightTrajectory() {
    final points = stats.timelineWeightPoints;
    final span = stats.weightSpanDays;
    final rightNote = (stats.hasWeightDelta && span != null && span > 0)
        ? '本月 ${stats.weightRecordCount} 次 · 跨度 $span 天'
        : '本月称重 ${stats.weightRecordCount} 次';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAF8),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.14)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('⚖️', style: TextStyle(fontSize: 13)),
              const SizedBox(width: 5),
              const Text(
                '称重记录轨迹',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: AppColors.text,
                ),
              ),
              const Spacer(),
              Text(
                rightNote,
                style: const TextStyle(fontSize: 10, color: AppColors.textSub),
              ),
            ],
          ),
          if (points.length >= 2) ...[
            const SizedBox(height: 12),
            SizedBox(
              height: 82,
              width: double.infinity,
              child: CustomPaint(
                painter: _WeightSparklinePainter(points: points),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: points.map((p) {
              final isPrior = p.isPriorReference;
              return Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                decoration: BoxDecoration(
                  color: isPrior ? Colors.white : AppColors.primaryBg,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: isPrior
                        ? AppColors.chartGray
                        : AppColors.primary.withValues(alpha: 0.2),
                  ),
                ),
                child: Text(
                  '${p.shortDate}${isPrior ? '(上期)' : ''} ${p.weight.toStringAsFixed(1)}kg',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: isPrior ? FontWeight.normal : FontWeight.w600,
                    color: isPrior ? AppColors.textSub : AppColors.primary,
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  // ---------- 月度收支日历热力图 ----------
  Widget _buildMonthlyCalendarGrid() {
    final firstWd = stats.days.first.weekday; // 1=周一 ... 7=周日
    final leadEmpty = firstWd - 1;

    // 仅展示至 endDate 所在周的周日，月初（如 12/3）时保持海报紧凑美观
    final endDayNum = parseDate(stats.endDate).d;
    final visibleDays = stats.days.take(endDayNum).toList();
    final trailingFutureCount =
        (7 - ((leadEmpty + visibleDays.length) % 7)) % 7;

    final cells = <MonthlyDaySnapshot?>[
      ...List.filled(leadEmpty, null),
      ...visibleDays,
      ...stats.days.skip(endDayNum).take(trailingFutureCount),
    ];
    // 若跨月末尾已无当月日期，补 null 对齐 7 列
    while (cells.length % 7 != 0) {
      cells.add(null);
    }

    final rows = <List<MonthlyDaySnapshot?>>[];
    for (var i = 0; i < cells.length; i += 7) {
      rows.add(cells.sublist(i, i + 7));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              '月度收支日历',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: AppColors.text,
              ),
            ),
            const Spacer(),
            Text(
              '${stats.month}月1日 - ${stats.month}月$endDayNum日',
              style: const TextStyle(fontSize: 10, color: AppColors.textSub),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Row(
          children: [
            _PosterWeekday('一'),
            _PosterWeekday('二'),
            _PosterWeekday('三'),
            _PosterWeekday('四'),
            _PosterWeekday('五'),
            _PosterWeekday('六'),
            _PosterWeekday('日'),
          ],
        ),
        const SizedBox(height: 6),
        ...rows.map((row) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(
              children: row.map((d) {
                if (d == null) {
                  return const Expanded(child: SizedBox(height: 44));
                }
                return Expanded(child: _buildDayCell(d));
              }).toList(),
            ),
          );
        }),
        const SizedBox(height: 4),
        const Text(
          '绿=缺口，橙=超标，灰=未记录/未开始；底部小字为当天实际称重',
          style: TextStyle(fontSize: 9.5, color: AppColors.textFaint),
        ),
      ],
    );
  }

  Widget _buildDayCell(MonthlyDaySnapshot d) {
    final isFuture = d.isFuture;
    final hasCal = d.hasCalorieData;
    final def = d.summary.deficit.round();
    final isPositive = def >= 0;

    final Color bg;
    final Border? border;
    final Color dayColor;
    final Color defColor;
    final String defText;

    if (isFuture) {
      bg = Colors.transparent;
      border = Border.all(color: AppColors.chartGray.withValues(alpha: 0.45));
      dayColor = AppColors.textFaint;
      defColor = AppColors.textFaint;
      defText = '-';
    } else if (hasCal) {
      bg = isPositive ? AppColors.primaryBg : AppColors.orangeBg;
      border = null;
      dayColor = AppColors.text;
      defColor = isPositive ? AppColors.primary : AppColors.orange;
      defText = isPositive ? '+$def' : '$def';
    } else {
      bg = AppColors.tagBg.withValues(alpha: 0.75);
      border = null;
      dayColor = AppColors.textSub;
      defColor = AppColors.textFaint;
      defText = '·';
    }

    return Container(
      height: 44,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(7),
        border: border,
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            '${d.day}',
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: dayColor,
              height: 1.05,
            ),
          ),
          const SizedBox(height: 1),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              defText,
              style: TextStyle(
                fontSize: 9,
                fontWeight: hasCal ? FontWeight.bold : FontWeight.normal,
                color: defColor,
                height: 1.1,
              ),
            ),
          ),
          if (d.actualWeight != null)
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                d.actualWeight!.toStringAsFixed(1),
                style: const TextStyle(
                  fontSize: 7.5,
                  color: AppColors.primary,
                  fontWeight: FontWeight.w600,
                  height: 1.05,
                ),
              ),
            )
          else
            const SizedBox(height: 7.5),
        ],
      ),
    );
  }

  // ---------- 宏量营养素供能比 ----------
  Widget _buildMacroDistribution() {
    final hasCal = stats.calorieValidDays > 0;
    final hasMacroBar = hasCal &&
        (stats.proteinPercent + stats.carbsPercent + stats.fatPercent) > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text(
              '营养素日均供能比',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: AppColors.text,
              ),
            ),
            Text(
              hasCal
                  ? '日均摄入 ${stats.avgIntake} kcal（${stats.calorieValidDays}天均值）'
                  : '暂无摄入记录',
              style: const TextStyle(fontSize: 10.5, color: AppColors.textSub),
            ),
          ],
        ),
        const SizedBox(height: 10),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 12,
            child: hasMacroBar
                ? Row(
                    children: [
                      if (stats.proteinPercent > 0)
                        Expanded(
                          flex: stats.proteinPercent,
                          child: Container(color: AppColors.primary),
                        ),
                      if (stats.carbsPercent > 0)
                        Expanded(
                          flex: stats.carbsPercent,
                          child: Container(color: AppColors.orange),
                        ),
                      if (stats.fatPercent > 0)
                        Expanded(
                          flex: stats.fatPercent,
                          child: Container(color: const Color(0xFF6B9AC4)),
                        ),
                    ],
                  )
                : Container(color: AppColors.tagBg),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _macroTag(
              label: '蛋白质',
              gram: hasCal ? '${stats.avgProtein}g' : '--',
              percent: hasCal ? '${stats.proteinPercent}%' : '--',
              color: AppColors.primary,
              target: stats.targetProtein != null
                  ? '${stats.targetProtein}g'
                  : null,
            ),
            _macroTag(
              label: '碳水',
              gram: hasCal ? '${stats.avgCarbs}g' : '--',
              percent: hasCal ? '${stats.carbsPercent}%' : '--',
              color: AppColors.orange,
              target:
                  stats.targetCarbs != null ? '${stats.targetCarbs}g' : null,
            ),
            _macroTag(
              label: '脂肪',
              gram: hasCal ? '${stats.avgFat}g' : '--',
              percent: hasCal ? '${stats.fatPercent}%' : '--',
              color: const Color(0xFF6B9AC4),
              target: stats.targetFat != null ? '${stats.targetFat}g' : null,
            ),
          ],
        ),
      ],
    );
  }

  Widget _macroTag({
    required String label,
    required String gram,
    required String percent,
    required Color color,
    String? target,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$label $percent',
              style:
                  const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
            ),
            Text(
              target != null ? '$gram (目标 $target)' : gram,
              style: const TextStyle(fontSize: 9.5, color: AppColors.textSub),
            ),
          ],
        ),
      ],
    );
  }

  // ---------- 运动消耗卡片 ----------
  Widget _buildExerciseCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.primaryBg.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.2)),
      ),
      child: Row(
        children: [
          const Text('🏃', style: TextStyle(fontSize: 16)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      '本月运动 ${stats.exerciseDays} 天',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.text,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '消耗 +${stats.totalExerciseBurn} kcal',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: AppColors.primary,
                      ),
                    ),
                  ],
                ),
                if (stats.exerciseNames.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      '项目：${stats.exerciseNames.join('、')}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: AppColors.textSub,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---------- AI 营养师复盘与建议 ----------
  Widget _buildAiAdviceSection() {
    final a = advice!;
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFFAFBF9),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.25)),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.primary,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.auto_awesome, size: 12, color: Colors.white),
                    SizedBox(width: 4),
                    Text(
                      'AI 营养师指导',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  a.headline,
                  textAlign: TextAlign.end,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: AppColors.primary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (a.review.isNotEmpty) ...[
            const Row(
              children: [
                Text('📋', style: TextStyle(fontSize: 13)),
                SizedBox(width: 4),
                Text(
                  '本阶段点评',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppColors.text,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              a.review,
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.text,
                height: 1.55,
              ),
            ),
            const SizedBox(height: 14),
          ],
          if (a.suggestions.isNotEmpty) ...[
            const Row(
              children: [
                Text('🎯', style: TextStyle(fontSize: 13)),
                SizedBox(width: 4),
                Text(
                  '接下来减脂建议',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppColors.text,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...a.suggestions.asMap().entries.map((entry) {
              final idx = entry.key + 1;
              final item = entry.value;
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 18,
                      height: 18,
                      margin: const EdgeInsets.only(top: 1, right: 8),
                      decoration: BoxDecoration(
                        color: AppColors.primaryBg,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '$idx',
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.text,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),
            const SizedBox(height: 10),
          ],
          if (a.encouragement.isNotEmpty)
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.orangeBg.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(8),
                border:
                    Border.all(color: AppColors.orange.withValues(alpha: 0.2)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('💡', style: TextStyle(fontSize: 12)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      a.encouragement,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.text,
                        height: 1.45,
                        fontStyle: FontStyle.italic,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  // ---------- 底部水印 ----------
  Widget _buildFooter() {
    return Container(
      padding: const EdgeInsets.only(top: 12),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: AppColors.chartGray.withValues(alpha: 0.5)),
        ),
      ),
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            '知轻 · 把日子过轻一点',
            style: TextStyle(fontSize: 10, color: AppColors.textFaint),
          ),
          Text(
            '单机离线优先减脂助手',
            style: TextStyle(fontSize: 10, color: AppColors.textFaint),
          ),
        ],
      ),
    );
  }
}

class _PosterWeekday extends StatelessWidget {
  final String text;
  const _PosterWeekday(this.text);

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Center(
        child: Text(
          text,
          style: const TextStyle(fontSize: 10, color: AppColors.textSub),
        ),
      ),
    );
  }
}

/// 按真实日期间距绘制的轻量称重趋势折线图（无第三方图表依赖，高清适配海报导出）
class _WeightSparklinePainter extends CustomPainter {
  final List<WeightPoint> points;
  const _WeightSparklinePainter({required this.points});

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;

    const topPad = 18.0;
    const bottomPad = 16.0;
    const sidePad = 18.0;
    final chartW = math.max(1.0, size.width - sidePad * 2);
    final chartH = math.max(1.0, size.height - topPad - bottomPad);

    final dates = points.map((p) => parseDate(p.date).date).toList();
    final minDate = dates.first;
    final totalDays = math.max(1, dates.last.difference(minDate).inDays);

    var minW = points.first.weight;
    var maxW = points.first.weight;
    for (final p in points) {
      minW = math.min(minW, p.weight);
      maxW = math.max(maxW, p.weight);
    }
    final wRange = math.max(0.4, maxW - minW);
    final yMin = minW - wRange * 0.15;
    final yMax = maxW + wRange * 0.15;
    final ySpan = math.max(0.1, yMax - yMin);

    // 柔和参考基线
    final gridPaint = Paint()
      ..color = AppColors.chartGray.withValues(alpha: 0.45)
      ..strokeWidth = 0.8;
    canvas.drawLine(
      Offset(sidePad, topPad + chartH),
      Offset(size.width - sidePad, topPad + chartH),
      gridPaint,
    );
    canvas.drawLine(
      Offset(sidePad, topPad),
      Offset(size.width - sidePad, topPad),
      gridPaint,
    );

    final coords = <Offset>[];
    for (var i = 0; i < points.length; i++) {
      final dx = dates[i].difference(minDate).inDays / totalDays;
      final x = sidePad + dx * chartW;
      final dy = (points[i].weight - yMin) / ySpan;
      final y = topPad + chartH * (1 - dy);
      coords.add(Offset(x, y));
    }

    // 渐变面积填充
    final areaPath = Path()..moveTo(coords.first.dx, topPad + chartH);
    for (final c in coords) {
      areaPath.lineTo(c.dx, c.dy);
    }
    areaPath
      ..lineTo(coords.last.dx, topPad + chartH)
      ..close();
    final areaPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          AppColors.primary.withValues(alpha: 0.18),
          AppColors.primary.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(0, topPad, size.width, chartH));
    canvas.drawPath(areaPath, areaPaint);

    // 连接折线（若首点为上期参考，第一段用虚线区分）
    final solidLine = Paint()
      ..color = AppColors.primary
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final dashedLine = Paint()
      ..color = AppColors.textSub.withValues(alpha: 0.65)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;

    for (var i = 0; i < coords.length - 1; i++) {
      if (points[i].isPriorReference) {
        _drawDashedLine(canvas, coords[i], coords[i + 1], dashedLine);
      } else {
        canvas.drawLine(coords[i], coords[i + 1], solidLine);
      }
    }

    // 节点与数值标注（点数较多时仅标注首/末/最低/最高避免重叠）
    final labelIndices = <int>{0, coords.length - 1};
    var minIdx = 0;
    var maxIdx = 0;
    for (var i = 0; i < points.length; i++) {
      if (points[i].weight < points[minIdx].weight) minIdx = i;
      if (points[i].weight > points[maxIdx].weight) maxIdx = i;
    }
    if (points.length <= 6) {
      for (var i = 0; i < points.length; i++) {
        labelIndices.add(i);
      }
    } else {
      labelIndices.add(minIdx);
      labelIndices.add(maxIdx);
    }

    var lastLabelX = -100.0;
    for (var i = 0; i < coords.length; i++) {
      final c = coords[i];
      final p = points[i];
      if (p.isPriorReference) {
        canvas.drawCircle(c, 3.8, Paint()..color = Colors.white);
        canvas.drawCircle(
          c,
          3.8,
          Paint()
            ..color = AppColors.textSub
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4,
        );
      } else {
        canvas.drawCircle(c, 4.0, Paint()..color = AppColors.primary);
        canvas.drawCircle(
          c,
          4.0,
          Paint()
            ..color = Colors.white
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2,
        );
      }

      final isEndpoint = (i == 0 || i == coords.length - 1);
      final clearFromPrev = (c.dx - lastLabelX) >= 32;
      final clearFromLast =
          i == coords.length - 1 || (coords.last.dx - c.dx) >= 32;
      if (labelIndices.contains(i) &&
          (isEndpoint || (clearFromPrev && clearFromLast))) {
        lastLabelX = c.dx;
        final tp = TextPainter(
          text: TextSpan(
            text: p.weight.toStringAsFixed(1),
            style: TextStyle(
              fontSize: 9,
              fontWeight:
                  p.isPriorReference ? FontWeight.normal : FontWeight.bold,
              color: p.isPriorReference ? AppColors.textSub : AppColors.primary,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final lx = (c.dx - tp.width / 2).clamp(2.0, size.width - tp.width - 2.0);
        tp.paint(canvas, Offset(lx, math.max(0.0, c.dy - 14.0)));
      }

      // 首末日期底标
      if (i == 0 || i == coords.length - 1) {
        final dp = TextPainter(
          text: TextSpan(
            text: p.shortDate,
            style: const TextStyle(fontSize: 8.5, color: AppColors.textFaint),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final lx = (c.dx - dp.width / 2).clamp(2.0, size.width - dp.width - 2.0);
        dp.paint(canvas, Offset(lx, topPad + chartH + 4));
      }
    }
  }

  void _drawDashedLine(Canvas canvas, Offset a, Offset b, Paint paint) {
    final dist = (b - a).distance;
    if (dist <= 0) return;
    const dashLen = 4.0;
    const gapLen = 3.0;
    final dir = (b - a) / dist;
    var curr = 0.0;
    while (curr < dist) {
      final end = math.min(curr + dashLen, dist);
      canvas.drawLine(a + dir * curr, a + dir * end, paint);
      curr += dashLen + gapLen;
    }
  }

  @override
  bool shouldRepaint(covariant _WeightSparklinePainter oldDelegate) =>
      oldDelegate.points != points;
}
