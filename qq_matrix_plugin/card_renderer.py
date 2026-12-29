#!/usr/bin/env python3
# -*- coding: utf-8 -*-
from __future__ import annotations
"""
知轻健康日报视觉卡片渲染器
将 /internal/summary/daily 返回的结构化数据渲染为高颜值 HTML，
通过本机 Google Chrome Headless 截图输出为 2x Retina PNG 卡片。
"""

import os
import html
import time
import glob
import uuid
import datetime
import subprocess

CHROME_PATH = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
CARD_OUT_DIR = "/tmp/zhiqing_cards"

SLOT_LABELS = {
    "breakfast": ("早餐", "#f59e0b", "#fef3c7"),
    "lunch": ("午餐", "#10b981", "#d1fae5"),
    "dinner": ("晚餐", "#6366f1", "#e0e7ff"),
    "snack": ("加餐", "#ec4899", "#fce7f3"),
    "meal": ("餐食", "#0ea5e9", "#e0f2fe"),
}

WEEKDAY_CN = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]


def _cleanup_old_cards(max_age_sec: int = 1800) -> None:
    """清理超过 30 分钟的临时卡片图片，避免 /tmp 堆积"""
    try:
        now = time.time()
        for f in glob.glob(os.path.join(CARD_OUT_DIR, "card_*.png")):
            if now - os.path.getmtime(f) > max_age_sec:
                os.remove(f)
    except Exception:
        pass


def _weekday_label(date_str: str) -> str:
    try:
        dt = datetime.date.fromisoformat(date_str)
        return f"{date_str} {WEEKDAY_CN[dt.weekday()]}"
    except Exception:
        return date_str


def _pct(val: float, target: float) -> float:
    if not target or target <= 0:
        return 0.0
    return max(0.0, min(100.0, (val / target) * 100.0))


def _render_meal_rows(meals: list, max_items: int = 8) -> tuple[str, int]:
    if not meals:
        return (
            '<div class="empty-row">暂无饮食记录，发送 <code>/导入知轻</code> 即可快速记账</div>',
            0,
        )

    shown = meals[:max_items]
    hidden_count = max(0, len(meals) - max_items)
    rows = []
    for m in shown:
        slot_key = str(m.get("slot") or "meal").lower()
        slot_name, slot_color, slot_bg = SLOT_LABELS.get(slot_key, SLOT_LABELS["meal"])
        name = html.escape(str(m.get("name") or "餐品"))
        cal = int(m.get("calories") or 0)
        checked = bool(m.get("checked"))
        pending = bool(m.get("pending"))

        if pending or checked:
            badge = '<span class="badge badge-done">已打卡</span>'
            row_cls = "item-row"
        else:
            badge = '<span class="badge badge-todo">未打卡</span>'
            row_cls = "item-row item-dim"

        rows.append(
            f'<div class="{row_cls}">'
            f'  <div class="item-left">'
            f'    <span class="slot-pill" style="color:{slot_color};background:{slot_bg};">{slot_name}</span>'
            f'    <span class="item-name">{name}</span>'
            f'  </div>'
            f'  <div class="item-right">'
            f'    {badge}'
            f'    <span class="item-cal">+{cal} <small>kcal</small></span>'
            f'  </div>'
            f'</div>'
        )
    if hidden_count > 0:
        rows.append(f'<div class="more-row">还有 {hidden_count} 条饮食记录未展开</div>')
    return "\n".join(rows), hidden_count


def _render_exercise_rows(exercises: list, max_items: int = 6) -> tuple[str, int]:
    if not exercises:
        return (
            '<div class="empty-row">暂无运动消耗记录，发送 <code>/导入运动</code> 记录锻炼</div>',
            0,
        )

    shown = exercises[:max_items]
    hidden_count = max(0, len(exercises) - max_items)
    rows = []
    for ex in shown:
        name = html.escape(str(ex.get("name") or "运动"))
        cal = int(ex.get("calories") or 0)
        checked = bool(ex.get("checked"))
        pending = bool(ex.get("pending"))

        if pending or checked:
            badge = '<span class="badge badge-done">已打卡</span>'
            row_cls = "item-row"
        else:
            badge = '<span class="badge badge-todo">未打卡</span>'
            row_cls = "item-row item-dim"

        rows.append(
            f'<div class="{row_cls}">'
            f'  <div class="item-left">'
            f'    <span class="slot-pill" style="color:#0284c7;background:#e0f2fe;">运动</span>'
            f'    <span class="item-name">{name}</span>'
            f'  </div>'
            f'  <div class="item-right">'
            f'    {badge}'
            f'    <span class="item-cal burn-cal">-{cal} <small>kcal</small></span>'
            f'  </div>'
            f'</div>'
        )
    if hidden_count > 0:
        rows.append(f'<div class="more-row">还有 {hidden_count} 条运动记录未展开</div>')
    return "\n".join(rows), hidden_count


def build_summary_html(data: dict) -> tuple[str, int]:
    user = data.get("user") or {}
    username = html.escape(str(user.get("username") or "知轻用户"))
    date_str = str(data.get("date") or "")
    date_label = _weekday_label(date_str)
    pending_count = int(data.get("pendingCount") or 0)
    has_snapshot = bool(data.get("hasSnapshot"))

    targets = data.get("targets") or {}
    target_cal = int(targets.get("calories") or 0)
    target_p = int(targets.get("protein") or 0)
    target_c = int(targets.get("carbs") or 0)
    target_f = int(targets.get("fat") or 0)

    summary = data.get("summary") or {}
    intake = int(summary.get("intake") or 0)
    base_burn = int(summary.get("baseBurn") or 0)
    ex_burn = int(summary.get("exerciseBurn") or 0)
    total_burn = int(summary.get("totalBurn") or 0)
    raw_deficit = summary.get("deficit")
    deficit = int(raw_deficit) if raw_deficit is not None else None
    p = int(summary.get("protein") or 0)
    c = int(summary.get("carbs") or 0)
    f = int(summary.get("fat") or 0)
    task_count = int(summary.get("taskCount") or 0)
    done_count = int(summary.get("doneCount") or 0)

    meals = data.get("meals") or []
    exercises = data.get("exercises") or []

    # 热量进度与剩余额度
    if has_snapshot and target_cal > 0:
        intake_pct = _pct(intake, target_cal)
        remain_cal = target_cal - intake
        target_sub_text = f"目标 {target_cal} kcal"
        goal_title_text = f"每日热量目标进度 ({intake_pct:.0f}%)"
        if remain_cal >= 0:
            remain_text = f"距目标还可摄入 <strong>{remain_cal}</strong> kcal"
            intake_bar_color = "linear-gradient(90deg, #10b981, #34d399)"
        else:
            remain_text = f"已超出目标 <strong>{abs(remain_cal)}</strong> kcal"
            intake_bar_color = "linear-gradient(90deg, #f97316, #ef4444)"
    else:
        intake_pct = 0.0
        target_sub_text = "未上传云端全量存档"
        goal_title_text = "每日热量目标"
        remain_text = "需在 App 上传一次云端存档以获取目标"
        intake_bar_color = "#cbd5e1"

    # 消耗与热量缺口样式
    if has_snapshot:
        burn_val_html = f'{total_burn} <small>kcal</small>'
        burn_sub_text = f"基础 {base_burn} + 运动 {ex_burn}"
    else:
        burn_val_html = f'{ex_burn} <small>kcal</small>'
        burn_sub_text = f"仅运动消耗（缺基础代谢存档）"

    if deficit is None:
        deficit_val_html = '-- <small>kcal</small>'
        deficit_cls = ""
        deficit_sub = "需基础代谢存档"
    elif deficit >= 0:
        deficit_val_html = f'+{deficit} <small>kcal</small>'
        deficit_cls = "metric-good"
        deficit_sub = "已制造热量缺口"
    else:
        deficit_val_html = f'{deficit} <small>kcal</small>'
        deficit_cls = "metric-warn"
        deficit_sub = "今日热量盈余"

    p_target_str = f"/{target_p}g" if target_p > 0 else "g"
    c_target_str = f"/{target_c}g" if target_c > 0 else "g"
    f_target_str = f"/{target_f}g" if target_f > 0 else "g"

    # 顶部日期标签

    meal_html, meal_hidden = _render_meal_rows(meals, max_items=8)
    ex_html, ex_hidden = _render_exercise_rows(exercises, max_items=6)

    # 动态估算卡片总高度以适配 Chrome viewport
    shown_meals = min(len(meals), 8) if meals else 1
    shown_exs = min(len(exercises), 6) if exercises else 1
    extra_rows = (1 if meal_hidden > 0 else 0) + (1 if ex_hidden > 0 else 0)
    est_height = 560 + (shown_meals + shown_exs + extra_rows) * 40

    html_doc = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<style>
  * {{ box-sizing: border-box; margin: 0; padding: 0; }}
  body {{
    font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
    background: linear-gradient(145deg, #eef6f2 0%, #e5f0f6 100%);
    width: 460px;
    min-height: {est_height}px;
    padding: 18px;
    color: #0f172a;
    display: flex;
    align-items: center;
    justify-content: center;
  }}
  .card {{
    width: 100%;
    background: rgba(255, 255, 255, 0.96);
    border-radius: 22px;
    padding: 20px 20px 16px;
    box-shadow: 0 12px 32px rgba(15, 23, 42, 0.08);
    border: 1px solid rgba(255, 255, 255, 0.9);
  }}
  .header {{
    display: flex;
    justify-content: space-between;
    align-items: flex-start;
    margin-bottom: 16px;
  }}
  .brand-row {{
    display: flex;
    align-items: center;
    gap: 8px;
  }}
  .logo-dot {{
    width: 28px;
    height: 28px;
    border-radius: 9px;
    background: linear-gradient(135deg, #10b981, #059669);
    color: #fff;
    font-weight: 700;
    font-size: 14px;
    display: flex;
    align-items: center;
    justify-content: center;
  }}
  .title {{
    font-size: 17px;
    font-weight: 700;
    color: #0f172a;
    line-height: 1.2;
  }}
  .subtitle {{
    font-size: 12px;
    color: #64748b;
    margin-top: 2px;
  }}
  .header-right {{
    text-align: right;
  }}
  .date-text {{
    font-size: 12px;
    font-weight: 600;
    color: #334155;
    margin-bottom: 4px;
  }}
  .sync-pill {{
    display: inline-block;
    font-size: 10px;
    font-weight: 600;
    padding: 2px 8px;
    border-radius: 999px;
  }}
  .sync-ok {{ background: #dcfce7; color: #15803d; }}
  .sync-pending {{ background: #fef3c7; color: #b45309; }}
  .sync-warn {{ background: #f1f5f9; color: #64748b; }}

  .hero-grid {{
    display: grid;
    grid-template-columns: repeat(3, 1fr);
    gap: 10px;
    margin-bottom: 14px;
  }}
  .metric-box {{
    background: #f8fafc;
    border-radius: 14px;
    padding: 12px 10px;
    border: 1px solid #f1f5f9;
  }}
  .metric-label {{
    font-size: 11px;
    color: #64748b;
    font-weight: 500;
    margin-bottom: 4px;
  }}
  .metric-val {{
    font-size: 21px;
    font-weight: 800;
    color: #0f172a;
    letter-spacing: -0.5px;
    line-height: 1.1;
  }}
  .metric-val small {{
    font-size: 11px;
    font-weight: 600;
    color: #64748b;
  }}
  .metric-sub {{
    font-size: 10px;
    color: #64748b;
    margin-top: 4px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }}
  .metric-good .metric-val {{ color: #059669; }}
  .metric-warn .metric-val {{ color: #e11d48; }}

  .goal-box {{
    background: #f8fafc;
    border-radius: 14px;
    padding: 12px 14px;
    margin-bottom: 14px;
    border: 1px solid #f1f5f9;
  }}
  .goal-top {{
    display: flex;
    justify-content: space-between;
    align-items: center;
    font-size: 12px;
    margin-bottom: 8px;
  }}
  .goal-title {{ font-weight: 600; color: #334155; }}
  .goal-remain {{ color: #475569; }}
  .goal-remain strong {{ color: #0f172a; }}
  .bar-track {{
    width: 100%;
    height: 8px;
    background: #e2e8f0;
    border-radius: 999px;
    overflow: hidden;
  }}
  .bar-fill {{
    height: 100%;
    border-radius: 999px;
  }}

  .macros-grid {{
    display: grid;
    grid-template-columns: repeat(3, 1fr);
    gap: 10px;
    margin-bottom: 16px;
  }}
  .macro-card {{
    background: #ffffff;
    border: 1px solid #eef2f7;
    border-radius: 12px;
    padding: 9px 10px;
  }}
  .macro-head {{
    display: flex;
    justify-content: space-between;
    font-size: 11px;
    margin-bottom: 5px;
  }}
  .macro-name {{ color: #475569; font-weight: 600; }}
  .macro-num {{ color: #0f172a; font-weight: 700; }}
  .macro-num small {{ color: #94a3b8; font-weight: 500; }}
  .macro-track {{
    height: 5px;
    background: #f1f5f9;
    border-radius: 999px;
    overflow: hidden;
  }}
  .macro-fill {{ height: 100%; border-radius: 999px; }}

  .section {{
    margin-bottom: 14px;
  }}
  .section-title {{
    display: flex;
    justify-content: space-between;
    align-items: center;
    font-size: 12px;
    font-weight: 700;
    color: #334155;
    margin-bottom: 8px;
    padding-left: 2px;
  }}
  .section-count {{
    font-size: 11px;
    font-weight: 500;
    color: #94a3b8;
  }}
  .list-box {{
    background: #f8fafc;
    border-radius: 14px;
    padding: 6px 12px;
    border: 1px solid #f1f5f9;
  }}
  .item-row {{
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 7px 0;
    border-bottom: 1px dashed #e2e8f0;
    font-size: 12px;
  }}
  .item-row:last-child {{ border-bottom: none; }}
  .item-dim {{ opacity: 0.55; }}
  .item-left {{
    display: flex;
    align-items: center;
    gap: 7px;
    min-width: 0;
    flex: 1;
    padding-right: 8px;
  }}
  .slot-pill {{
    flex-shrink: 0;
    font-size: 10px;
    font-weight: 700;
    padding: 2px 6px;
    border-radius: 6px;
  }}
  .item-name {{
    color: #1e293b;
    font-weight: 500;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }}
  .item-right {{
    display: flex;
    align-items: center;
    gap: 6px;
    flex-shrink: 0;
  }}
  .badge {{
    font-size: 9px;
    font-weight: 600;
    padding: 1px 5px;
    border-radius: 5px;
  }}
  .badge-done {{ background: #dcfce7; color: #15803d; }}
  .badge-todo {{ background: #e2e8f0; color: #64748b; }}
  .badge-pending {{ background: #fef3c7; color: #b45309; }}
  .badge-cloud {{ background: #e0f2fe; color: #0369a1; }}
  .item-cal {{
    font-weight: 700;
    color: #0f172a;
    min-width: 58px;
    text-align: right;
  }}
  .burn-cal {{ color: #0284c7; }}
  .item-cal small {{ font-weight: 500; color: #64748b; font-size: 10px; }}
  .empty-row, .more-row {{
    padding: 10px 0;
    text-align: center;
    font-size: 11px;
    color: #94a3b8;
  }}
  .empty-row code {{
    background: #e2e8f0;
    color: #334155;
    padding: 1px 5px;
    border-radius: 4px;
    font-family: monospace;
  }}

  .footer {{
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding-top: 8px;
    border-top: 1px solid #f1f5f9;
    font-size: 10.5px;
    color: #94a3b8;
  }}
</style>
</head>
<body>
  <div class="card">
    <div class="header">
      <div class="brand-row">
        <div class="logo-dot">轻</div>
        <div>
          <div class="title">知轻 · 每日能量账单</div>
          <div class="subtitle">@{username}</div>
        </div>
      </div>
      <div class="header-right">
        <div class="date-text">{date_label}</div>
      </div>
    </div>

    <div class="hero-grid">
      <div class="metric-box">
        <div class="metric-label">今日摄入</div>
        <div class="metric-val">{intake} <small>kcal</small></div>
        <div class="metric-sub">{target_sub_text}</div>
      </div>
      <div class="metric-box">
        <div class="metric-label">今日总消耗</div>
        <div class="metric-val">{burn_val_html}</div>
        <div class="metric-sub">{burn_sub_text}</div>
      </div>
      <div class="metric-box {deficit_cls}">
        <div class="metric-label">热量缺口</div>
        <div class="metric-val">{deficit_val_html}</div>
        <div class="metric-sub">{deficit_sub}</div>
      </div>
    </div>

    <div class="goal-box">
      <div class="goal-top">
        <span class="goal-title">{goal_title_text}</span>
        <span class="goal-remain">{remain_text}</span>
      </div>
      <div class="bar-track">
        <div class="bar-fill" style="width:{intake_pct:.1f}%;background:{intake_bar_color};"></div>
      </div>
    </div>

    <div class="macros-grid">
      <div class="macro-card">
        <div class="macro-head">
          <span class="macro-name">蛋白质</span>
          <span class="macro-num">{p}<small>{p_target_str}</small></span>
        </div>
        <div class="macro-track">
          <div class="macro-fill" style="width:{_pct(p, target_p):.1f}%;background:#10b981;"></div>
        </div>
      </div>
      <div class="macro-card">
        <div class="macro-head">
          <span class="macro-name">碳水</span>
          <span class="macro-num">{c}<small>{c_target_str}</small></span>
        </div>
        <div class="macro-track">
          <div class="macro-fill" style="width:{_pct(c, target_c):.1f}%;background:#f59e0b;"></div>
        </div>
      </div>
      <div class="macro-card">
        <div class="macro-head">
          <span class="macro-name">脂肪</span>
          <span class="macro-num">{f}<small>{f_target_str}</small></span>
        </div>
        <div class="macro-track">
          <div class="macro-fill" style="width:{_pct(f, target_f):.1f}%;background:#ec4899;"></div>
        </div>
      </div>
    </div>

    <div class="section">
      <div class="section-title">
        <span>🍽️ 饮食摄入明细</span>
        <span class="section-count">{len(meals)} 项</span>
      </div>
      <div class="list-box">
        {meal_html}
      </div>
    </div>

    <div class="section">
      <div class="section-title">
        <span>🏃 运动消耗明细</span>
        <span class="section-count">{len(exercises)} 项</span>
      </div>
      <div class="list-box">
        {ex_html}
      </div>
    </div>

    <div class="footer">
      <span>计划打卡进度：{done_count} / {task_count} 项</span>
      <span>知轻 · 云端记录</span>
    </div>
  </div>
</body>
</html>"""
    return html_doc, est_height


def render_daily_card_png(data: dict) -> str | None:
    """将汇总数据渲染为 PNG 卡片图片，返回图片绝对路径；失败返回 None"""
    if not os.path.exists(CHROME_PATH):
        return None

    os.makedirs(CARD_OUT_DIR, exist_ok=True)
    _cleanup_old_cards()

    html_doc, est_height = build_summary_html(data)
    uid = uuid.uuid4().hex[:10]
    html_path = os.path.join(CARD_OUT_DIR, f"card_{uid}.html")
    png_path = os.path.join(CARD_OUT_DIR, f"card_{uid}.png")

    try:
        with open(html_path, "w", encoding="utf-8") as f:
            f.write(html_doc)

        cmd = [
            CHROME_PATH,
            "--headless=new",
            "--disable-gpu",
            "--no-sandbox",
            "--hide-scrollbars",
            "--force-device-scale-factor=2",
            f"--window-size=460,{est_height}",
            f"--screenshot={png_path}",
            f"file://{html_path}",
        ]
        proc = subprocess.run(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=12,
        )
        if proc.returncode == 0 and os.path.exists(png_path) and os.path.getsize(png_path) > 1000:
            return png_path
        return None
    except Exception:
        return None
    finally:
        try:
            if os.path.exists(html_path):
                os.remove(html_path)
        except Exception:
            pass
