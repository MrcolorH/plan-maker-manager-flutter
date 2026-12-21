/// 月度减脂复盘报告页
/// 支持按月选取（本月为 1 日截至今日，历史月为整月），串联非每日称重的全部记录
/// 本地数据秒开呈现 + AI 营养师复盘建议（真实异步无假等待）+ 长图分享/文本复制/外部Prompt双轨导出
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../models/onboarding.dart';
import '../../providers/onboarding_provider.dart';
import '../../providers/plan_provider.dart';
import '../../providers/record_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/usage_provider.dart';
import '../../services/ai_service.dart';
import '../../services/storage_service.dart';
import '../../theme/app_theme.dart';
import '../../utils/monthly_report_utils.dart';
import '../../widgets/monthly_report_poster.dart';
import '../settings/ai_config_page.dart';

class MonthlyReportPage extends StatefulWidget {
  final int? initialYear;
  final int? initialMonth;

  const MonthlyReportPage({
    super.key,
    this.initialYear,
    this.initialMonth,
  });

  @override
  State<MonthlyReportPage> createState() => _MonthlyReportPageState();
}

class _MonthlyReportPageState extends State<MonthlyReportPage> {
  late int _year;
  late int _month;
  WeeklyAdviceResult? _advice;
  bool _isGenerating = false;
  bool _isCapturing = false;
  String? _errorMessage;

  // 防切换月份时的异步回写竞态
  int _requestToken = 0;

  // 动态思考与小贴士轮播状态（真实在途时伴读，AI 一返回立即销毁）
  int _elapsedSeconds = 0;
  int _tipIndex = 0;
  Timer? _timer;
  Timer? _tipTimer;

  final GlobalKey _posterKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    final initY = widget.initialYear ?? now.year;
    final initM = widget.initialMonth ?? now.month;
    final clamped = clampToCurrentMonth(initY, initM);
    _year = clamped.year;
    _month = clamped.month;
    _loadCachedAdvice();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _tipTimer?.cancel();
    super.dispose();
  }

  String _cacheKey(MonthlyReportStats stats) =>
      '${stats.startDate}_${stats.endDate}';

  void _loadCachedAdvice() {
    final plan = context.read<PlanProvider>().plan;
    final settings = context.read<SettingsProvider>().settings;
    final records = context.read<RecordProvider>().store;
    final profile = context.read<OnboardingProvider>().state.profile;

    final stats = calculateMonthlyReportStats(
      plan: plan,
      settings: settings,
      records: records,
      profile: profile,
      year: _year,
      month: _month,
    );

    final cache =
        StorageService.instance.readMap(StorageService.kMonthlyReportCache);
    final key = _cacheKey(stats);
    if (cache.containsKey(key) && cache[key] is Map) {
      setState(() {
        _advice = WeeklyAdviceResult.fromJson(
          Map<String, dynamic>.from(cache[key] as Map),
        );
        _errorMessage = null;
      });
    } else {
      setState(() {
        _advice = null;
        _errorMessage = null;
      });
    }
  }

  void _switchMonth(int deltaMonths) {
    final next = DateTime(_year, _month + deltaMonths);
    final clamped = clampToCurrentMonth(next.year, next.month);
    if (clamped.year == _year && clamped.month == _month) return;

    _requestToken++;
    _timer?.cancel();
    _tipTimer?.cancel();
    setState(() {
      _year = clamped.year;
      _month = clamped.month;
      _isGenerating = false;
      _errorMessage = null;
    });
    _loadCachedAdvice();
  }

  void _jumpToCurrentMonth() {
    final now = DateTime.now();
    if (_year == now.year && _month == now.month) return;

    _requestToken++;
    _timer?.cancel();
    _tipTimer?.cancel();
    setState(() {
      _year = now.year;
      _month = now.month;
      _isGenerating = false;
      _errorMessage = null;
    });
    _loadCachedAdvice();
  }

  // ---------- 触发 AI 生成（纯真异步，绝不人为等待） ----------
  Future<void> _generateAdvice({bool force = false}) async {
    final settings = context.read<SettingsProvider>().settings;
    final plan = context.read<PlanProvider>().plan;
    final records = context.read<RecordProvider>().store;
    final profile = context.read<OnboardingProvider>().state.profile;

    final stats = calculateMonthlyReportStats(
      plan: plan,
      settings: settings,
      records: records,
      profile: profile,
      year: _year,
      month: _month,
    );

    if (!stats.hasSufficientData) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该月暂无饮食、运动或称重记录，先记录后再生成复盘')),
      );
      return;
    }

    if (settings.ai.apiKey.trim().isEmpty) {
      _showNoApiKeyDialog(stats, profile);
      return;
    }

    final token = ++_requestToken;
    final targetKey = _cacheKey(stats);

    setState(() {
      _isGenerating = true;
      _errorMessage = null;
      _elapsedSeconds = 0;
      _tipIndex = 0;
    });

    _timer?.cancel();
    _tipTimer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _elapsedSeconds++);
    });
    _tipTimer = Timer.periodic(const Duration(milliseconds: 3500), (_) {
      if (mounted) {
        setState(() {
          _tipIndex = (_tipIndex + 1) % kFatLossTips.length;
        });
      }
    });

    try {
      final summary = buildMonthlyStatsSummaryForAi(stats, profile: profile);
      final result = await AiService.instance.generateMonthlyAdvice(
        settings.ai,
        summary,
        onUsage: (u) => context.read<UsageProvider>().addUsage(u),
      );

      // 无论是否切月，始终先写入该月自己的缓存，避免浪费 token
      final cache =
          StorageService.instance.readMap(StorageService.kMonthlyReportCache);
      cache[targetKey] = result.toJson();
      await StorageService.instance
          .writeMap(StorageService.kMonthlyReportCache, cache);

      if (!mounted || token != _requestToken) return;
      _timer?.cancel();
      _tipTimer?.cancel();
      setState(() {
        _isGenerating = false;
        _advice = result;
      });
    } catch (e) {
      if (!mounted || token != _requestToken) return;
      _timer?.cancel();
      _tipTimer?.cancel();
      setState(() {
        _isGenerating = false;
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  // ---------- 未配置 API Key 时的贴心弹窗 ----------
  void _showNoApiKeyDialog(MonthlyReportStats stats, UserProfile? profile) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        decoration: const BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: AppColors.orangeBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text('💡', style: TextStyle(fontSize: 16)),
                ),
                const SizedBox(width: 10),
                const Text(
                  '尚未配置 AI 服务',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: AppColors.text,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              '知轻支持单机直接调用 AI 生成月度复盘点评，也支持随时免费复制完整 Prompt 粘贴到外部大模型（如 DeepSeek、ChatGPT、Kimi 等）。',
              style: TextStyle(
                fontSize: 13,
                color: AppColors.textSub,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _copyExternalPrompt(stats, profile);
                    },
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.text,
                      side: const BorderSide(color: AppColors.chartGray),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: const Text('复制 Prompt 去外部'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const AiConfigPage()),
                      );
                    },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: const Text('前往配置 API'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ---------- 复制外部提问 Prompt ----------
  void _copyExternalPrompt(MonthlyReportStats stats, UserProfile? profile) {
    final prompt = buildExternalMonthlyAiPrompt(stats, profile: profile);
    Clipboard.setData(ClipboardData(text: prompt));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '✅ 已复制${stats.monthTitle}数据与提问 Prompt，可直接粘贴给外部 AI 提问',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  // ---------- 导出并分享高清长图 ----------
  Future<void> _exportAndShareImage(MonthlyReportStats stats) async {
    if (_isCapturing) return;
    setState(() => _isCapturing = true);

    try {
      await Future.delayed(const Duration(milliseconds: 60));
      final bytes = await captureBoundaryToPng(_posterKey, pixelRatio: 3.0);
      if (bytes == null || bytes.isEmpty) {
        throw Exception('渲染月报长图失败，请重试');
      }

      final temp = await getTemporaryDirectory();
      final file = File(
        '${temp.path}/zhiqing_monthly_report_${stats.startDate}_${stats.endDate}.png',
      );
      await file.writeAsBytes(bytes, flush: true);

      if (!mounted) return;
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'image/png')],
        text: '知轻 · 减脂月度复盘报告（${stats.monthTitle}）',
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('导出图片失败：${e.toString().replaceFirst('Exception: ', '')}'),
        ),
      );
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }

  // ---------- 复制 Markdown 完整文本 ----------
  void _copyMarkdownReport(MonthlyReportStats stats, UserProfile? profile) {
    final md = buildFullMonthlyMarkdownReport(
      stats: stats,
      headline: _advice?.headline ?? '',
      review: _advice?.review ?? '',
      suggestions: _advice?.suggestions ?? [],
      encouragement: _advice?.encouragement ?? '',
      profile: profile,
    );
    Clipboard.setData(ClipboardData(text: md));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('✅ 报告文本已复制到剪贴板，可粘贴至备忘录或外部对话'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  // ---------- 预览与复制 Prompt 弹窗 ----------
  void _showPromptPreviewModal(MonthlyReportStats stats, UserProfile? profile) {
    final prompt = buildExternalMonthlyAiPrompt(stats, profile: profile);
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.75,
        maxChildSize: 0.9,
        minChildSize: 0.4,
        builder: (_, scrollCtrl) => Container(
          decoration: const BoxDecoration(
            color: AppColors.card,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.chartGray,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    '外部 AI 提问提示词',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.bold,
                      color: AppColors.text,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _copyExternalPrompt(stats, profile);
                    },
                    icon: const Icon(Icons.copy, size: 14, color: AppColors.primary),
                    label: const Text(
                      '一键复制',
                      style: TextStyle(fontSize: 13, color: AppColors.primary),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '包含 ${stats.monthTitle}（${stats.rangeLabel}）的全部客观统计与带日期称重记录，可粘贴至任意 AI 追问：',
                style: const TextStyle(fontSize: 12, color: AppColors.textSub),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.tagBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.chartGray.withValues(alpha: 0.5),
                    ),
                  ),
                  child: SingleChildScrollView(
                    controller: scrollCtrl,
                    child: SelectableText(
                      prompt,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.text,
                        height: 1.5,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _copyExternalPrompt(stats, profile);
                  },
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('复制并关闭', style: TextStyle(fontSize: 15)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = context.watch<PlanProvider>().plan;
    final settings = context.watch<SettingsProvider>().settings;
    final records = context.watch<RecordProvider>().store;
    final profile = context.watch<OnboardingProvider>().state.profile;

    final stats = calculateMonthlyReportStats(
      plan: plan,
      settings: settings,
      records: records,
      profile: profile,
      year: _year,
      month: _month,
    );

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        title: const Text('减脂月度复盘'),
        centerTitle: true,
        actions: [
          IconButton(
            tooltip: '复制外部提问 Prompt',
            icon: const Icon(Icons.chat_outlined, size: 20),
            onPressed: () => _showPromptPreviewModal(stats, profile),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            _buildMonthSelectorBar(stats),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                child: Column(
                  children: [
                    RepaintBoundary(
                      key: _posterKey,
                      child: MonthlyReportPoster(
                        stats: stats,
                        advice: _advice,
                        isScreenshotMode: false,
                      ),
                    ),
                    const SizedBox(height: 16),
                    _buildAiTriggerCard(stats, profile),
                  ],
                ),
              ),
            ),
            _buildBottomActionBar(stats, profile),
          ],
        ),
      ),
    );
  }

  // ---------- 月份选择器 ----------
  Widget _buildMonthSelectorBar(MonthlyReportStats stats) {
    final canGoNext = !isAtOrAfterCurrentMonth(_year, _month);

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: () => _switchMonth(-1),
            icon: const Icon(Icons.chevron_left, size: 22),
            color: AppColors.textSub,
            tooltip: '上个月',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          ),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      stats.monthTitle,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: AppColors.text,
                      ),
                    ),
                    if (!stats.isCurrentMonth) ...[
                      const SizedBox(width: 6),
                      GestureDetector(
                        onTap: _jumpToCurrentMonth,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.primaryBg,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            '回本月',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: AppColors.primary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  stats.rangeLabel,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: AppColors.textSub,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: canGoNext ? () => _switchMonth(1) : null,
            icon: const Icon(Icons.chevron_right, size: 22),
            color: AppColors.textSub,
            disabledColor: AppColors.chartGray,
            tooltip: '下个月',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          ),
        ],
      ),
    );
  }

  // ---------- AI 触发或正在生成状态卡片 ----------
  Widget _buildAiTriggerCard(MonthlyReportStats stats, UserProfile? profile) {
    if (_isGenerating) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.primary.withValues(alpha: 0.3)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.03),
              blurRadius: 10,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          children: [
            const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: AppColors.primary,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'AI 营养师正在深度思考 (${_elapsedSeconds}s)...',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '正在串联${stats.monthTitle}（${stats.elapsedDays} 天）的称重与饮食运动记录，完成后立即呈现',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 11, color: AppColors.textSub),
            ),
            const SizedBox(height: 16),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 400),
              child: Container(
                key: ValueKey(_tipIndex),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: AppColors.tagBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('💡', style: TextStyle(fontSize: 13)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        kFatLossTips[_tipIndex],
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textSub,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: AppColors.dangerBg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.danger.withValues(alpha: 0.2)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: AppColors.danger),
                SizedBox(width: 6),
                Text(
                  'AI 服务响应异常',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: AppColors.danger,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _errorMessage!,
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.text,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                ElevatedButton(
                  onPressed: () => _generateAdvice(force: true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.danger,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    minimumSize: Size.zero,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: const Text('重试', style: TextStyle(fontSize: 12)),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () => _copyExternalPrompt(stats, profile),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.text,
                    side: const BorderSide(color: AppColors.chartGray),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    minimumSize: Size.zero,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: const Text(
                    '复制 Prompt 去网页版',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (!stats.hasSufficientData) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          children: [
            const Text('📭', style: TextStyle(fontSize: 24)),
            const SizedBox(height: 8),
            Text(
              '${stats.monthTitle}暂无可用记录',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '完成饮食打卡、运动记录或称重后即可生成 AI 月度复盘，也可以点击上方箭头查看其他月份。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: AppColors.textSub,
                height: 1.45,
              ),
            ),
          ],
        ),
      );
    }

    if (_advice == null) {
      final scopeHint = stats.isCurrentMonth ? '1 日截至今日' : '全月';
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(16),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.03),
              blurRadius: 8,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Column(
          children: [
            const Text(
              '✨ 获取 AI 营养师月度复盘与建议',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: AppColors.text,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '串联${stats.monthTitle}$scopeHint的全部称重与饮食运动记录（不要求每天称重），生成阶段趋势分析与可执行建议。',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textSub,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => _generateAdvice(),
                icon: const Icon(Icons.auto_awesome, size: 16),
                label: Text(
                  stats.isCurrentMonth
                      ? '生成本月至今 AI 复盘'
                      : '生成${stats.month}月 AI 复盘',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        TextButton.icon(
          onPressed: () => _generateAdvice(force: true),
          icon: const Icon(Icons.refresh, size: 14, color: AppColors.textSub),
          label: Text(
            '重新生成${stats.isCurrentMonth ? '本月' : '${stats.month}月'}建议',
            style: const TextStyle(fontSize: 12, color: AppColors.textSub),
          ),
        ),
      ],
    );
  }

  // ---------- 底部悬浮操作栏 ----------
  Widget _buildBottomActionBar(MonthlyReportStats stats, UserProfile? profile) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      decoration: BoxDecoration(
        color: AppColors.card,
        border: Border(
          top: BorderSide(color: AppColors.chartGray.withValues(alpha: 0.5)),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 10,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: Row(
        children: [
          OutlinedButton.icon(
            onPressed: () => _copyMarkdownReport(stats, profile),
            icon: const Icon(Icons.copy, size: 15, color: AppColors.text),
            label: const Text(
              '复制文本',
              style: TextStyle(fontSize: 13, color: AppColors.text),
            ),
            style: OutlinedButton.styleFrom(
              side: const BorderSide(color: AppColors.chartGray),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: ElevatedButton.icon(
              onPressed: _isCapturing ? null : () => _exportAndShareImage(stats),
              icon: _isCapturing
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.share_outlined, size: 16),
              label: Text(
                _isCapturing ? '正在生成长图...' : '📸 保存 / 分享完整长图',
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
