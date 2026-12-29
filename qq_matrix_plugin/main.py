#!/usr/bin/env python3
import os
import sys
import json
import re
import time
import shutil
import datetime
import subprocess
import urllib.request
import urllib.error
import urllib.parse

SERVER_BASE = "http://127.0.0.1:3000"

def check_service_status():
    """检查本地微服务状态，若未运行则唤醒守护进程"""
    local_ok = False
    try:
        with urllib.request.urlopen("http://127.0.0.1:3000/health", timeout=0.8) as r:
            if r.getcode() == 200:
                local_ok = True
    except Exception:
        local_ok = False

    # 若本地微服务未就绪，唤醒 daemon 守护进程拉起服务
    if not local_ok:
        daemon_sh = os.path.join(os.path.dirname(os.path.abspath(__file__)), "daemon.sh")
        if os.path.exists(daemon_sh):
            try:
                subprocess.Popen(
                    ["/bin/zsh", daemon_sh],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    preexec_fn=os.setpgrp
                )
                for _ in range(8):
                    time.sleep(0.5)
                    try:
                        with urllib.request.urlopen("http://127.0.0.1:3000/health", timeout=0.8) as r:
                            if r.getcode() == 200:
                                local_ok = True
                                break
                    except Exception:
                        pass
            except Exception:
                pass

    return local_ok

# 知轻中国营养学会专业营养师标准结构化转换提示词 (餐食摄入)
ZHIQING_MEAL_PROMPT = """你是中国营养学会专业营养师。请把用户输入的餐食描述及AI助手的长文估算回复，精准转换为标准的纯 JSON 对象，用于录入到“知轻”健康 App 的记录输入框中。

【核心规则】
1. content 字段（用于知轻 App 的记录输入框，不限字数，供用户日后回顾这顿吃了什么、怎么做的）：
   - 必须完整保留：规范菜品名称、具体食材及份量（如：番茄300g、鸡蛋100g、烹调油5g、荞麦面60g）、详细做法步骤（若用户或助手提到了放多少油、加水焖/炒/煮/煎等步骤必须完整保留！）；
   - 坚决剔除：任何 AI 客套寒暄与问候（如“这道菜很健康”、“萌萌这就帮主人整理出来啦”、“👉 请核对以上识别是否有误”等）、中间折算计算说明、以及营养建议废话；
   - 严禁粗暴缩略为“xxxx等几项”！
2. items 数组包含所有独立食材项（含烹调油、面条、肉类、蔬菜、主食等）及该项热量；
3. 输出总热量整数（kcal）、蛋白质（g）、碳水化合物（g）、脂肪（g）；
4. slot 字段：仅当用户描述或回复文本中【明确出现】餐次时间词（如早餐/早饭/午餐/午饭/中饭/晚餐/晚饭/加餐/零食/下午茶/夜宵）时，才填写对应值 ("breakfast"、"lunch"、"dinner" 或 "snack")；若文本未明确提及餐次，必须返回空字符串 ""，严禁根据食物种类自行猜测！

严格只返回一个标准 JSON 对象，不要输出任何其他文字、解释或 markdown 代码块：
{"kind":"meal","name":"规范菜名","slot":"breakfast|lunch|dinner|snack|","content":"输入框完整详实描述（含菜名、做法步骤与具体食材清单）","calories":总热量整数kcal,"protein":蛋白质整数g,"carbs":碳水整数g,"fat":脂肪整数g,"items":[{"name":"食物名","portion":"重量或份量","calories":该项热量整数}],"detail":"一句话拆解"}"""

# 知轻运动生理学专家标准结构化转换提示词 (运动消耗)
ZHIQING_EXERCISE_PROMPT = """你是运动消耗估算与运动生理学专家。请把用户输入的运动描述或AI助手的运动消耗估算回复，精准转换为标准的纯 JSON 对象，用于录入到“知轻”健康 App 的临时运动记录中。

【核心规则】
1. 若文本中已给出明确的消耗卡路里数值，请以该数值为主并保证分项与总计严格一致；若仅描述了运动项目与时长/距离/组数，请按成人常见 MET 强度（默认 65kg，若文本提供体重则按实际体重）科学估算各项消耗。
2. content 字段（用于知轻 App 的运动记录展示，供日后回顾）：
   - 必须完整保留所有真实发生的运动项目、时长/距离/组数/强度及关键备注；
   - 坚决剔除任何 AI 客套寒暄、问候语（如“萌萌帮主人算好啦”、“👉 请核对以上识别是否有误”等）与无关建议。
3. items 数组拆解列出所有运动项目，每项包含：
   - name: 运动项目名称（如 "室外慢跑"、"跳绳"、"哑铃弯举"、"静态拉伸"）
   - portion: 时长、距离、组数或次数（如 "30分钟"、"1000个"、"5公里"、"4组共40次"）
   - calories: 该子项预估消耗整数（kcal）
   若只有一项运动，items 数组也包含该单项。
4. calories 字段为总消耗整数（kcal），必须严格等于 items 各项 calories 之和。

严格只返回一个标准 JSON 对象，不要输出任何其他文字、解释或 markdown 代码块：
{"kind":"exercise","name":"运动概述名称（如：慢跑与拉伸）","content":"完整运动项目与时长描述","calories":总消耗整数kcal,"items":[{"name":"运动项目名","portion":"时长或运动量","calories":该项消耗整数}],"detail":"一句话分项拆解，如：慢跑30分钟≈220，静态拉伸10分钟≈30，合计250"}"""

# 知轻自动判别提示词 (当用户直接发送通用“导入知轻”时自动区分饮食摄入还是运动消耗)
ZHIQING_AUTO_PROMPT = """你是“知轻”健康助手，需要把用户输入或AI回复转换为纯 JSON 结构化记录。
首先精准判断这段记录是【饮食摄入 (meal)】还是【运动消耗 (exercise)】：
- 若描述的是跑步、快走、骑行、游泳、跳绳、健身房撸铁、打球、拉伸、爬山、消耗卡路里等体育锻炼，必须判为 "exercise"；
- 若描述的是吃饭、菜品、饮料、零食、食材克数、营养素摄入等，判为 "meal"。

要求：
1. 无论哪种类型，都必须剔除 AI 寒暄客套与无关建议，完整保留真实食物/运动细节，严禁缩略为“等几项”。
2. 若为 "meal"，严格返回（注意 slot 仅在文本明确出现早/午/中/晚/加餐/零食/夜宵/下午茶等餐次词时填写，未明确提及必须留空 ""，严禁自行猜测）：
{"kind":"meal","name":"规范菜名","slot":"breakfast|lunch|dinner|snack|","content":"完整菜品与食材步骤描述","calories":总热量整数kcal,"protein":蛋白质整数g,"carbs":碳水整数g,"fat":脂肪整数g,"items":[{"name":"食物名","portion":"重量或份量","calories":该项热量整数}],"detail":"一句话拆解"}
3. 若为 "exercise"，严格返回：
{"kind":"exercise","name":"运动概述名称","content":"完整运动项目与时长描述","calories":总消耗整数kcal,"items":[{"name":"运动项目名","portion":"时长或运动量","calories":该项消耗整数}],"detail":"一句话分项拆解"}

严格只返回一个标准 JSON 对象，不要输出任何其他文字、解释或 markdown 代码块。"""

GENERIC_SYNC_CMDS = {
    "sync", "导入", "记入", "同步",
    "导入知轻", "同步知轻", "记入知轻", "导入云端", "同步到知轻",
    "导入知青", "同步知青", "记入知青"
}

QUALIFIER_ARGS = {
    "早餐", "早饭", "午餐", "午饭", "中饭", "晚餐", "晚饭", "加餐", "零食",
    "运动", "消耗", "运动消耗"
}

EXERCISE_KEYWORDS = ("运动", "消耗", "exercise", "burn", "workout", "加练", "锻炼", "健身")
MEAL_KEYWORDS = ("早", "午", "中", "晚", "加餐", "零食", "food", "meal")

def _detect_explicit_kind(cmd="", args=""):
    """根据指令或前导修饰词显式识别记录类型 ('exercise' | 'meal' | None)"""
    c = (cmd or "").lower().strip()
    if any(k in c for k in EXERCISE_KEYWORDS):
        return "exercise"
    if any(k in c for k in MEAL_KEYWORDS):
        return "meal"

    if args:
        a = args.strip()
        first_word = a.split()[0].lower() if a.split() else ""
        if first_word in {"运动", "消耗", "运动消耗"}:
            return "exercise"
        if first_word in {"早餐", "早饭", "午餐", "午饭", "中饭", "晚餐", "晚饭", "加餐", "零食"}:
            return "meal"
    return None

def _strip_leading_qualifier(cmd, args):
    """若通过通用指令（如 /导入 运动 慢跑30分钟）传入前导修饰词，剥离修饰词保留纯描述"""
    if not args:
        return ""
    c = (cmd or "").lower().strip()
    if c not in GENERIC_SYNC_CMDS:
        return args.strip()
    parts = args.strip().split(None, 1)
    if parts and parts[0].lower() in QUALIFIER_ARGS:
        return parts[1].strip() if len(parts) > 1 else ""
    return args.strip()

def _resolve_meal_slot(cmd="", args="", ai_slot=None):
    """
    按三级优先级判定餐次 slot (breakfast / lunch / dinner / snack):
    1. 第一级（显式指令优先）：
       - cmd 含明确餐次关键词
       - 或 args 首词为明确餐次词，或短参数中出现完整双字餐次词（避免“鸡中翅/中份/昨晚剩菜”等单字误判）
    2. 第二级（AI 语义识别）：若一级未指定且 ai_slot 合法，则采用该值
    3. 第三级（本地当前时间兜底）：
       05:00 ~ 10:29 -> breakfast
       10:30 ~ 14:59 -> lunch
       15:00 ~ 16:59 -> snack
       17:00 ~ 20:59 -> dinner
       21:00 ~ 04:59 -> snack
    """
    valid_slots = {"breakfast", "lunch", "dinner", "snack"}
    explicit_slot_map = [
        (("加餐", "零食", "下午茶", "夜宵", "宵夜"), "snack"),
        (("早餐", "早饭"), "breakfast"),
        (("午餐", "午饭", "中饭"), "lunch"),
        (("晚餐", "晚饭"), "dinner"),
    ]

    def _match_cmd_keyword(text):
        if not text:
            return None
        t = text.lower().strip()
        for kws, slot_val in explicit_slot_map:
            if any(k in t for k in kws):
                return slot_val
        if "早" in t:
            return "breakfast"
        if "午" in t or "中" in t:
            return "lunch"
        if "晚" in t:
            return "dinner"
        return None

    def _match_explicit_phrase(text):
        if not text:
            return None
        t = text.lower().strip()
        for kws, slot_val in explicit_slot_map:
            if any(k in t for k in kws):
                return slot_val
        return None

    # 第一级：检测 cmd
    slot = _match_cmd_keyword(cmd)
    if slot:
        return slot

    # 检测 args 首词或明确双字餐次词
    if args:
        stripped_args = args.strip()
        first_word = stripped_args.split()[0] if stripped_args else ""
        slot = _match_explicit_phrase(first_word)
        if slot:
            return slot
        if len(stripped_args) <= 15:
            slot = _match_explicit_phrase(stripped_args)
            if slot:
                return slot

    # 第二级：AI 语义识别结果
    if ai_slot and str(ai_slot).lower().strip() in valid_slots:
        return str(ai_slot).lower().strip()

    # 第三级：本地当前系统时间兜底
    now = time.localtime()
    minutes = now.tm_hour * 60 + now.tm_min
    if 300 <= minutes <= 629:      # 05:00 ~ 10:29
        return "breakfast"
    elif 630 <= minutes <= 899:    # 10:30 ~ 14:59
        return "lunch"
    elif 900 <= minutes <= 1019:   # 15:00 ~ 16:59
        return "snack"
    elif 1020 <= minutes <= 1259:  # 17:00 ~ 20:59
        return "dinner"
    else:                          # 21:00 ~ 04:59
        return "snack"

def build_rich_content_local(assistant_text, user_raw, items):
    """本地高精度构建丰满输入框内容：包含菜品名、做法描述及全部食材明细，剔除 AI 废话"""
    clean_text = assistant_text.strip() if assistant_text else ""
    
    # 1. 提炼菜品名称 (例如：从“这道番茄鸡蛋荞麦焖面的搭配很健康”中提炼)
    meal_name = ""
    m_dish = re.search(r'这(?:道|顿|餐|份)(.+?)(?:的搭配|很|非常|做好了|理出来)', clean_text)
    if m_dish:
        meal_name = m_dish.group(1).replace('：', '').replace(':', '').strip()
    
    sections = []
    if meal_name:
        sections.append(f"【{meal_name}】")
    
    if user_raw:
        sections.append(f"做法与描述：{user_raw.strip()}")
    
    if items:
        item_parts = []
        for it in items:
            name = it.get('name', '')
            portion = it.get('portion', '')
            if portion:
                item_parts.append(f"{name} ({portion})")
            else:
                item_parts.append(name)
        sections.append("食材明细：" + "、".join(item_parts))
    elif not user_raw and not meal_name:
        sections.append("餐品打卡")

    return "\n".join(sections)

def convert_via_ai(text, user_raw="", explicit_kind=None):
    """在 QQ 侧套用知轻专业提示词，调用本地 AI 引擎进行高精度结构化转换"""
    if not text or len(text.strip()) < 2:
        return None

    if explicit_kind == "exercise":
        prompt_tpl = ZHIQING_EXERCISE_PROMPT
        label = "待转换的运动描述或消耗估算回复："
    elif explicit_kind == "meal":
        prompt_tpl = ZHIQING_MEAL_PROMPT
        label = "待转换的餐品描述与估算回复："
    else:
        prompt_tpl = ZHIQING_AUTO_PROMPT
        label = "待转换的记录描述或估算回复："

    user_ctx = f"\n用户原始输入/补充描述：{user_raw}" if user_raw else ""
    full_prompt = f"{prompt_tpl}\n\n{label}{user_ctx}\n{text.strip()}"

    # 1. 优先调用本地 AI 网关 (QQMatrix Gemini Sidecar / OpenAI 兼容接口，响应仅需 3~9 秒)
    api_url = "http://127.0.0.1:8080/v1/chat/completions"
    api_model = "gemini-4-hydrogen"
    api_key = ""
    config_path = os.path.expanduser("~/.qqmatrix/config.json")
    if os.path.exists(config_path):
        try:
            with open(config_path, "r", encoding="utf-8") as f:
                cfg = json.load(f)
                base = cfg.get("apiBaseUrl", "").rstrip("/")
                if base:
                    api_url = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
                api_model = cfg.get("apiModel") or api_model
                api_key = (cfg.get("apiKey") or "").strip()
        except Exception:
            pass

    # 若目标是本地伴生网关，先用 1 秒快速探测可用性与登录凭据状态，不可用则直接走 CLI 兜底，避免空等超时
    can_try_api = True
    parsed_url = urllib.parse.urlparse(api_url)
    if parsed_url.hostname in ("127.0.0.1", "localhost"):
        health_url = f"{parsed_url.scheme}://{parsed_url.netloc}/health"
        try:
            with urllib.request.urlopen(health_url, timeout=1.0) as hr:
                if hr.getcode() == 200:
                    hdata = json.loads(hr.read().decode("utf-8"))
                    if "cookie_valid" in hdata and not hdata.get("cookie_valid"):
                        can_try_api = False
                else:
                    can_try_api = False
        except Exception:
            can_try_api = False

    if can_try_api:
        try:
            req_data = {
                "model": api_model,
                "user": "sys:zhiqing_sync",
                "ephemeral": True,
                "messages": [{"role": "user", "content": full_prompt}],
                "temperature": 0.2
            }
            headers = {"Content-Type": "application/json"}
            if api_key:
                headers["Authorization"] = f"Bearer {api_key}"
            req = urllib.request.Request(
                api_url,
                data=json.dumps(req_data).encode("utf-8"),
                headers=headers,
                method="POST"
            )
            with urllib.request.urlopen(req, timeout=22) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                choices = data.get("choices", [])
                if choices:
                    out = choices[0].get("message", {}).get("content", "")
                    m = re.search(r'\{[\s\S]*\}', out)
                    if m:
                        obj = json.loads(m.group(0))
                        if isinstance(obj, dict) and "calories" in obj:
                            return obj
        except Exception:
            pass

    # 2. 回退调用 agy CLI
    home_dir = os.path.expanduser("~")
    agy_path = shutil.which("agy") or os.path.join(home_dir, ".local", "bin", "agy")
    if agy_path and os.path.exists(agy_path):
        env = os.environ.copy()
        env["HOME"] = home_dir
        try:
            res = subprocess.run(
                [agy_path, "-p", full_prompt, "--dangerously-skip-permissions"],
                env=env,
                capture_output=True,
                text=True,
                timeout=35
            )
            if res.returncode == 0 and res.stdout:
                out = res.stdout.strip()
                m = re.search(r'\{[\s\S]*\}', out)
                if m:
                    obj = json.loads(m.group(0))
                    if isinstance(obj, dict) and "calories" in obj:
                        return obj
        except Exception:
            pass

    return None

def is_matrix_owner(qq_id):
    """判断当前发送者是否为 QQMatrix 机器人主人 (Owner)"""
    if os.environ.get("QQMATRIX_IS_MASTER") == "1" or os.environ.get("TGBOT_IS_MASTER") == "1":
        return True

    if not qq_id:
        return False

    home = os.path.expanduser("~")
    config_paths = [
        os.path.join(home, ".qqmatrix", "config.json"),
        os.path.join(home, ".tgbot", "config.json")
    ]
    for p in config_paths:
        if os.path.exists(p):
            try:
                with open(p, "r", encoding="utf-8") as f:
                    cfg = json.load(f)
                    master_raw = cfg.get("qqMasterAdminIds", "")
                    master_list = [x.strip() for x in str(master_raw).split(",") if x.strip()]
                    if str(qq_id).strip() in master_list:
                        return True
            except Exception:
                pass

    return False

def handle_invite(qq_id, args):
    if not is_matrix_owner(qq_id):
        print("⛔️ 权限受限：创建和管理知轻云端邀请码仅限机器人所有者（Owner）操作。")
        return

    sub_cmd = args.strip()

    if sub_cmd.lower() in ["list", "列表", "查看", "ls"]:
        url = f"{SERVER_BASE}/internal/invite/list"
        req = urllib.request.Request(url, headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=3) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                invites = data.get("invites", [])
                if not invites:
                    print("📋 当前暂无未使用的邀请码。\n👉 发送【/邀请码】或【生成邀请码】即可立即生成一个！")
                    return
                lines = [f"📋 当前有效未使用的邀请码 (共 {len(invites)} 个):"]
                for i, item in enumerate(invites, 1):
                    lines.append(f"  {i}. {item.get('code')} ({item.get('created_time', '')})")
                lines.append("\n💡 用户在知轻 App [设置 -> 云端同步] 使用上述任意一个邀请码即可完成注册。")
                print("\n".join(lines))
        except Exception as e:
            print(f"❌ 获取邀请码失败，请确认知轻微服务正常运行: {e}")
        return

    url = f"{SERVER_BASE}/internal/invite/create"
    payload_data = {}
    if sub_cmd:
        payload_data["code"] = sub_cmd

    payload = json.dumps(payload_data).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})

    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("success"):
                code = data.get("code")
                print(f"🎟️【知轻云端邀请码创建成功】\n\n新邀请码：{code}\n\n📱 使用说明：新用户在知轻 App [设置 -> 云端同步 -> 没有账号？使用邀请码注册] 中填入此邀请码即可完成注册。\n(每个邀请码仅可注册一次，注册后自动核销)")
            else:
                print(f"❌ 创建邀请码失败: {data.get('message', '未知错误')}")
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            msg = err_body.get("error", {}).get("message", str(e))
            print(f"❌ 创建邀请码失败: {msg}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
    except Exception as e:
        print(f"⚠️ 无法连接到本地知轻服务端，请确保微服务已启动: {e}")

def handle_bind(qq_id, args):
    if not args and len(sys.argv) > 1:
        args = sys.argv[1].strip()

    if not args:
        print("💡 请输入 6 位配对码，例如：/bind 839102")
        return

    code = args.split()[0]
    if len(code) != 6 or not code.isdigit():
        print("❌ 配对码必须为 6 位纯数字，请在知轻 App [设置 -> 云端同步] 中查看或重新生成")
        return

    url = f"{SERVER_BASE}/internal/account/qq-bind-confirm"
    payload = json.dumps({"qqId": qq_id, "code": code}).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})

    try:
        with urllib.request.urlopen(req, timeout=3) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("success"):
                print(f"🎉 绑定成功！已将当前 QQ ({qq_id}) 绑定至知轻账号【{data.get('username')}】！\n现在估算餐品后发送【导入知轻】即可一键入账。")
            else:
                print(f"❌ 绑定失败: {data.get('message', '未知错误')}")
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            msg = err_body.get("error", {}).get("message", str(e))
            print(f"❌ {msg}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
    except Exception:
        print("⚠️ 无法连接到本地知轻服务端，请确保知轻微服务已启动 (127.0.0.1:3000)")

def handle_password_reset(qq_id):
    group_id = os.environ.get("QQMATRIX_GROUP_ID", "").strip()
    if group_id:
        print("🔒 为保障账号安全，请在与萌萌的【私聊窗口】发送【重置密码】或【/resetpwd】获取验证码，切勿在群聊中操作。")
        return

    if not qq_id:
        print("❌ 未获取到当前 QQ 号，无法申请密码重置验证码。")
        return

    url = f"{SERVER_BASE}/internal/account/password-reset-code"
    payload = json.dumps({"qqId": qq_id}).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})

    try:
        with urllib.request.urlopen(req, timeout=4) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("success"):
                code = data.get("code", "")
                username = data.get("username", "")
                print(
                    f"🔐【知轻密码重置验证码】\n\n"
                    f"关联账号：{username}\n"
                    f"验证码：{code}\n\n"
                    f"请在知轻 App [设置 → 云端同步 → 忘记密码？] 中填入上方账号、6 位验证码与新密码完成重置。\n"
                    f"⚠️ 验证码 5 分钟内有效，单次使用，请勿转发给他人。"
                )
            else:
                print(f"❌ 获取验证码失败: {data.get('message', '未知错误')}")
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            err = err_body.get("error", {})
            if err.get("code") == "QQ_NOT_BOUND":
                print(
                    f"🔗 当前 QQ ({qq_id}) 尚未绑定知轻账号，无法通过萌萌重置密码。\n"
                    f"👉 若您仍记得旧密码，请在 App 登录后绑定 QQ；否则请联系管理员协助重置。"
                )
            else:
                print(f"❌ 获取验证码失败: {err.get('message', str(e))}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
    except Exception:
        print("⚠️ 无法连接到本地知轻服务端，请确保知轻微服务已启动 (127.0.0.1:3000)")

def _parse_query_date(args: str) -> str:
    """支持默认今天，或传入 '昨天' / '前天' / 'YYYY-MM-DD'"""
    today = datetime.date.today()
    t = (args or "").strip().lower()
    if t in ("昨天", "昨日", "yesterday"):
        return (today - datetime.timedelta(days=1)).isoformat()
    if t in ("前天",):
        return (today - datetime.timedelta(days=2)).isoformat()
    m = re.search(r"\b(\d{4}-\d{2}-\d{2})\b", t)
    if m:
        return m.group(1)
    return today.isoformat()

def _format_text_fallback(data: dict) -> str:
    user = data.get("user") or {}
    targets = data.get("targets") or {}
    s = data.get("summary") or {}
    date_str = data.get("date", "")
    lines = [
        f"📊 知轻每日能量账单 ({date_str}) · @{user.get('username', '知轻用户')}",
        f"🍽️ 今日摄入：{s.get('intake', 0)} / {targets.get('calories', 0)} kcal",
        f"🔥 今日消耗：{s.get('totalBurn', 0)} kcal（基础 {s.get('baseBurn', 0)} + 运动 {s.get('exerciseBurn', 0)}）",
        f"⚖️ 热量缺口：{s.get('deficit', 0)} kcal",
        f"🥩 营养素：蛋白 {s.get('protein', 0)}/{targets.get('protein', 0)}g | 碳水 {s.get('carbs', 0)}/{targets.get('carbs', 0)}g | 脂肪 {s.get('fat', 0)}/{targets.get('fat', 0)}g",
        f"✅ 计划打卡：{s.get('doneCount', 0)}/{s.get('taskCount', 0)} 项",
    ]
    return "\n".join(lines)

def handle_daily_summary(qq_id, args=""):
    if not qq_id:
        print("❌ 未获取到当前 QQ 号，无法查询云端记录。")
        return

    target_date = _parse_query_date(args)
    qs = urllib.parse.urlencode({"qqId": qq_id, "date": target_date})
    url = f"{SERVER_BASE}/internal/summary/daily?{qs}"

    try:
        with urllib.request.urlopen(url, timeout=6) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            err = err_body.get("error", {})
            if err.get("code") == "QQ_NOT_BOUND":
                print(
                    f"🔗 当前 QQ ({qq_id}) 尚未绑定知轻账号。\n"
                    "👉 请在知轻 App [设置 -> 云端同步] 点击【绑定 QQ 快捷录入】获取 6 位数字码，并在本窗口发送：/bind <绑定码>"
                )
            else:
                print(f"❌ 查询失败: {err.get('message', str(e))}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
        return
    except Exception as e:
        print(f"⚠️ 无法连接到本地知轻服务端，请确保知轻微服务已启动 (127.0.0.1:3000): {e}")
        return

    try:
        from card_renderer import render_daily_card_png
        png_path = render_daily_card_png(data)
    except Exception:
        png_path = None

    if png_path and os.path.exists(png_path):
        print(f"[CQ:image,file=file://{png_path}]")
    else:
        print(_format_text_fallback(data))

SLOT_CN_NAMES = {
    "breakfast": "早餐",
    "lunch": "午餐",
    "dinner": "晚餐",
    "snack": "加餐",
}

def _extract_date_and_rest(args: str) -> tuple[str, str]:
    """从参数中提取可选日期 (昨天/昨日/前天/YYYY-MM-DD)，并返回 (date_str, remaining_args)"""
    today = datetime.date.today()
    tokens = (args or "").strip().split()
    target_date = today.isoformat()
    rest = []
    date_found = False
    for tok in tokens:
        low = tok.lower()
        if not date_found:
            if low in ("昨天", "昨日", "yesterday"):
                target_date = (today - datetime.timedelta(days=1)).isoformat()
                date_found = True
                continue
            if low in ("前天",):
                target_date = (today - datetime.timedelta(days=2)).isoformat()
                date_found = True
                continue
            if re.fullmatch(r"\d{4}-\d{2}-\d{2}", low):
                target_date = low
                date_found = True
                continue
        rest.append(tok)
    return target_date, " ".join(rest).strip()

def _entry_label(entry: dict) -> str:
    if entry.get("kind") == "exercise":
        return "运动"
    return SLOT_CN_NAMES.get(str(entry.get("slot") or "").lower(), "餐品")

def _format_pending_line(entry: dict) -> str:
    idx = entry.get("index", "?")
    label = _entry_label(entry)
    tm = entry.get("time") or ""
    tm_part = f" {tm}" if tm else ""
    title = entry.get("title") or ("临时运动" if entry.get("kind") == "exercise" else "餐品打卡")
    cal = entry.get("calories", 0)
    cal_str = f"-{cal} kcal" if entry.get("kind") == "exercise" else f"{cal} kcal"
    return f"  {idx}. [{label}]{tm_part} {title} · {cal_str}"

def _format_pending_list(entries: list, target_date: str, consumed_count: int = 0, header: str = "") -> str:
    title = header or f"📋 {target_date} 待同步云端记录（共 {len(entries)} 条）："
    lines = [title]
    for e in entries:
        lines.append(_format_pending_line(e))
    lines.append("")
    lines.append("👉 删除方式：")
    lines.append("  • 删除记录 <序号>（如：删除记录 1）")
    lines.append("  • 删除记录 <餐次/关键词>（如：删除记录 晚餐）")
    lines.append("  • 撤销导入（直接删除最新一条待同步记录）")
    if consumed_count > 0:
        lines.append(f"ℹ️ 另有 {consumed_count} 条记录已同步至 App，如需修改餐次或删除请直接在 App 操作。")
    return "\n".join(lines)

def _match_delete_filter(cmd: str, text: str) -> tuple[str | None, str | None]:
    """解析 cmd 或参数文本中的餐次/类型过滤，返回 (kind_filter, slot_filter)"""
    cmd_slot_map = [
        (("早餐", "早饭"), "breakfast"),
        (("午餐", "午饭", "中饭"), "lunch"),
        (("晚餐", "晚饭"), "dinner"),
        (("加餐", "零食", "下午茶", "夜宵", "宵夜"), "snack"),
    ]
    c = (cmd or "").lower().strip()
    if c.startswith("删除") and ("运动" in c or "消耗" in c):
        return "exercise", None
    for kws, slot_val in cmd_slot_map:
        if any(k in c for k in kws) and c.startswith(("删除", "撤销", "撤回")):
            return "meal", slot_val

    t = (text or "").lower().strip()
    if t in ("运动", "消耗", "运动消耗", "exercise"):
        return "exercise", None
    for kws, slot_val in cmd_slot_map:
        if t in kws:
            return "meal", slot_val
    return None, None

def _delete_pending_by_id(qq_id: str, entry: dict):
    url = f"{SERVER_BASE}/internal/inbox/delete"
    payload = json.dumps({"qqId": qq_id, "id": entry.get("id")}).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("success"):
                deleted = data.get("deleted") or entry
                remaining = int(data.get("remainingCount") or 0)
                is_ex = deleted.get("kind") == "exercise"
                label = _entry_label(deleted)
                title = deleted.get("title") or ("临时运动" if is_ex else "餐品打卡")
                cal = deleted.get("calories", 0)
                cal_str = f"-{cal} kcal" if is_ex else f"{cal} kcal"
                reimport_hint = "【导入运动】" if is_ex else "正确餐次指令（如【导入午餐】或【导入加餐】）"
                lines = [
                    f"🗑️ 已删除待同步记录【{label}】：{title} ({cal_str})",
                    "✅ 该条记录不会再同步至知轻 App。",
                    f"👉 如需重录，请长按引用原估算消息并回复{reimport_hint}。",
                ]
                if remaining > 0:
                    lines.append(f"📋 当日还剩 {remaining} 条待同步记录。")
                print("\n".join(lines))
            else:
                print(f"❌ 删除失败: {data.get('message', '未知错误')}")
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            msg = err_body.get("error", {}).get("message", str(e))
            print(f"❌ {msg}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
    except Exception as e:
        print(f"⚠️ 无法连接到本地知轻服务端，请确保知轻微服务已启动 (127.0.0.1:3000): {e}")

def handle_delete(qq_id, args="", cmd=""):
    if not qq_id:
        print("❌ 未获取到当前 QQ 号，无法删除云端记录。")
        return

    target_date, rest = _extract_date_and_rest(args)
    qs = urllib.parse.urlencode({"qqId": qq_id, "date": target_date})
    url = f"{SERVER_BASE}/internal/inbox/list?{qs}"

    try:
        with urllib.request.urlopen(url, timeout=5) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            err = err_body.get("error", {})
            if err.get("code") == "UNBOUND_QQ":
                print(
                    f"🔗 当前 QQ ({qq_id}) 尚未绑定知轻账号。\n"
                    "👉 请在知轻 App [设置 -> 云端同步] 点击【绑定 QQ 快捷录入】获取 6 位数字码，并在本窗口发送：/bind <绑定码>"
                )
            else:
                print(f"❌ 查询待同步记录失败: {err.get('message', str(e))}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
        return
    except Exception as e:
        print(f"⚠️ 无法连接到本地知轻服务端，请确保知轻微服务已启动 (127.0.0.1:3000): {e}")
        return

    entries = data.get("entries") or []
    consumed_count = int(data.get("consumedCount") or 0)

    if not entries:
        if consumed_count > 0:
            print(
                f"📭 {target_date} 暂无待同步的云端记录可删（已有 {consumed_count} 条记录已同步至 App）。\n"
                "💡 已同步记录请直接在知轻 App 中修改餐次（支持早餐/午餐/晚餐/加餐互转）或删除。"
            )
        else:
            print(f"📭 {target_date} 暂无待同步的云端记录。")
        return

    cmd_norm = (cmd or "").lower().strip()
    is_undo_cmd = cmd_norm in ("undo", "撤销导入", "撤回导入", "撤销记录")
    rest_clean = rest.strip()
    rest_low = rest_clean.lower()

    cmd_kind_filter, cmd_slot_filter = _match_delete_filter(cmd_norm, "")
    arg_kind_filter, arg_slot_filter = _match_delete_filter("", rest_clean)
    kind_filter = cmd_kind_filter or arg_kind_filter
    slot_filter = cmd_slot_filter or arg_slot_filter

    # 1. 撤销最新 / 上一条
    if (is_undo_cmd and not rest_clean) or rest_low in ("上一条", "最新", "最后", "last", "latest"):
        pool = entries
        if kind_filter:
            pool = [e for e in entries if e.get("kind") == kind_filter and (not slot_filter or e.get("slot") == slot_filter)]
        if not pool:
            print(_format_pending_list(entries, target_date, consumed_count, header=f"未找到匹配的待同步记录，{target_date} 当前待同步列表如下："))
            return
        _delete_pending_by_id(qq_id, pool[-1])
        return

    # 2. 按序号删除（支持 "1" 或 "#1"）
    idx_match = re.fullmatch(r"#?(\d+)", rest_clean)
    if idx_match:
        target_idx = int(idx_match.group(1))
        matched = [e for e in entries if int(e.get("index") or 0) == target_idx]
        if not matched:
            print(f"❌ 序号 {target_idx} 超出范围（当前共 {len(entries)} 条）。\n")
            print(_format_pending_list(entries, target_date, consumed_count))
            return
        _delete_pending_by_id(qq_id, matched[0])
        return

    # 3. 无过滤参数：列出当日待同步清单供选择
    if not rest_clean and not kind_filter:
        print(_format_pending_list(entries, target_date, consumed_count))
        return

    # 4. 按餐次/类型/关键词筛选
    if kind_filter:
        matches = [
            e for e in entries
            if e.get("kind") == kind_filter and (not slot_filter or e.get("slot") == slot_filter)
        ]
        filter_label = "运动" if kind_filter == "exercise" else SLOT_CN_NAMES.get(slot_filter or "", "餐食")
    else:
        kw = rest_low
        matches = [
            e for e in entries
            if kw in str(e.get("title") or "").lower() or kw in str(e.get("content") or "").lower()
        ]
        filter_label = rest_clean

    if not matches:
        print(f"未找到匹配「{filter_label}」的待同步记录。\n")
        print(_format_pending_list(entries, target_date, consumed_count))
        return

    if len(matches) == 1:
        _delete_pending_by_id(qq_id, matches[0])
        return

    # 多条匹配时列出编号供确认，严禁误删
    print(_format_pending_list(
        matches,
        target_date,
        consumed_count,
        header=f"📋 找到 {len(matches)} 条匹配「{filter_label}」的待同步记录，请指定序号删除：",
    ))

def handle_sync(qq_id, args, sender_name, cmd=""):
    # 候选文本提取优先级（严禁回退至历史会话或扫描日志，彻底杜绝跨餐/跨会话污染）：
    # 1. 显式引用回复的消息 (QQMATRIX_QUOTED_TEXT)
    # 2. 指令自带的实质描述参数 (剥离前导餐次/运动修饰词后非空)
    # 若两者皆空，直接提示用户长按引用需要导入的对话消息。
    quoted_raw = os.environ.get("QQMATRIX_QUOTED_TEXT", "").strip()
    reply_id = os.environ.get("QQMATRIX_REPLY_ID", "").strip()

    # 剥离 CQ 码以识别是否包含可读文本（若用户引用了纯图片或拉取失败，禁止误导）
    quoted = re.sub(r'\[CQ:[^\]]+\]', '', quoted_raw).strip() if quoted_raw else ""
    if (reply_id or "[CQ:reply" in args) and not quoted:
        print("⚠️ 未能读取到您引用的有效文字内容（可能引用的是纯图片或已过期消息），已取消本次导入。请长按引用包含热量估算结果的文字对话再回复【导入知轻】或【导入运动】，也可直接发送：导入运动 慢跑30分钟。")
        return

    explicit_kind = _detect_explicit_kind(cmd, args)
    clean_args = _strip_leading_qualifier(cmd, args)

    if quoted:
        candidate_text = quoted
    elif clean_args:
        candidate_text = clean_args
    else:
        print("💡 请先长按引用一段包含热量估算或运动消耗结果的对话消息，再回复【导入知轻】或【导入运动】（也可直接发送如：导入运动 慢跑30分钟）。")
        return

    # 1. 套用知轻专业提示词交由 AI 完成高精度结构化转换（仅转换本次引用或显式传入的内容，绝不拼接历史用户输入）
    ai_result = convert_via_ai(candidate_text, explicit_kind=explicit_kind)

    if not ai_result:
        print("❌ AI 结构化解析失败：未能成功将估算内容转换为有效数据，已取消本次导入。请检查大模型网关状态后重试。")
        return

    ai_kind = str(ai_result.get("kind") or "").lower().strip()
    final_kind = explicit_kind or ("exercise" if ai_kind == "exercise" else "meal")
    is_exercise = final_kind == "exercise"

    # 2. 智能判定餐次 slot (仅餐食需要；运动固定为空)
    ai_slot = ai_result.get("slot") if ai_result else None
    resolved_slot = "" if is_exercise else _resolve_meal_slot(cmd, args, ai_slot)

    # 4. 组装发送给知轻云端服务的负载
    url = f"{SERVER_BASE}/internal/hooks/skill-exit"
    item_name = (ai_result.get("name") or "").strip()
    content_text = (ai_result.get("content") or "").strip()
    default_title = "临时运动" if is_exercise else "餐品打卡"
    if item_name and not content_text.startswith(f"【{item_name}】"):
        rich_content = f"【{item_name}】\n{content_text}".strip() if content_text else item_name
    else:
        rich_content = content_text or item_name or default_title

    payload_dict = {
        "event": "skill_exit",
        "skillId": "zhiqing_import_cloud",
        "userId": qq_id,
        "senderName": sender_name,
        "lastUserMessage": "导入运动" if is_exercise else "导入知轻",
        "lastAssistantMessage": candidate_text,
        "kind": final_kind,
        "slot": resolved_slot,
        "content": rich_content,
        "calories": ai_result.get("calories", 0),
        "protein": 0 if is_exercise else ai_result.get("protein", 0),
        "carbs": 0 if is_exercise else ai_result.get("carbs", 0),
        "fat": 0 if is_exercise else ai_result.get("fat", 0),
        "items": ai_result.get("items", []),
    }
    if ai_result.get("detail"):
        payload_dict["detail"] = ai_result.get("detail")

    payload = json.dumps(payload_dict).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers={"Content-Type": "application/json"})

    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("success"):
                entry = data.get("entry") or {}
                entry_kind = entry.get("kind") or final_kind
                content_text = entry.get("content") or payload_dict.get("content") or default_title
                final_slot = entry.get("slot") or resolved_slot
                cal = entry.get("calories") if entry.get("calories") is not None else payload_dict.get("calories", 0)
                p = entry.get("protein") if entry.get("protein") is not None else payload_dict.get("protein", 0)
                f = entry.get("fat") if entry.get("fat") is not None else payload_dict.get("fat", 0)
                c = entry.get("carbs") if entry.get("carbs") is not None else payload_dict.get("carbs", 0)
                items = entry.get("items") or payload_dict.get("items") or []

                first_line = content_text.splitlines()[0] if content_text else default_title
                if entry_kind == "exercise":
                    lines = [
                        "🎉 成功导入知轻【运动消耗 · 临时练】！",
                        f"{first_line}",
                        f"🔥 消耗热量：-{cal} kcal"
                    ]
                    if items:
                        lines.append("🏃 运动项目拆解：")
                        for it in items:
                            p_str = f" ({it.get('portion')})" if it.get('portion') else ""
                            c_str = f" -{it.get('calories')} kcal" if it.get('calories') else ""
                            lines.append(f"  • {it.get('name')}{p_str}{c_str}")
                    lines.append("📝 运动时长与消耗明细已完整保留。")
                    lines.append("📱 打开新版知轻 App 首页（或下拉刷新），即可自动同步计入今日消耗✨")
                else:
                    slot_cn_names = {
                        "breakfast": "早餐",
                        "lunch": "午餐",
                        "dinner": "晚餐",
                        "snack": "加餐"
                    }
                    slot_title = slot_cn_names.get(final_slot, "餐品")
                    lines = [
                        f"🎉 成功导入知轻【{slot_title}】！",
                        f"{first_line}",
                        f"🔥 总热量：{cal} kcal",
                        f"🥩 蛋白质：{p}g | 🧈 脂肪：{f}g | 🍚 碳水：{c}g"
                    ]
                    if items:
                        lines.append("🥗 归档食材清单：")
                        for it in items:
                            p_str = f" ({it.get('portion')})" if it.get('portion') else ""
                            c_str = f" {it.get('calories')} kcal" if it.get('calories') else ""
                            lines.append(f"  • {it.get('name')}{p_str}{c_str}")
                    lines.append("📝 做法与食材明细已完整保留。")
                    lines.append("📱 打开手机知轻 App 首页（或下拉刷新），即可自动同步入账✨")

                active_skill = os.environ.get("QQMATRIX_ACTIVE_SKILL", "").strip()
                should_detach = active_skill in ("meal_calorie_estimator", "exercise_burn_estimator")
                if should_detach:
                    end_label = "运动估算" if active_skill == "exercise_burn_estimator" else "饮食估算"
                    lines.append(f"🍃 已自动为您结束本次{end_label}模式。")
                print("\n".join(lines))
                if should_detach:
                    print(f"__QQMATRIX_ACTION__:detach_skill:{active_skill}")
            else:
                note = data.get("note", "导入失败")
                print(f"{note}\n👉 请在知轻 App [设置 -> 云端同步] 点击【绑定 QQ 快捷录入】获取 6 位数字码，并在本窗口发送：/bind <绑定码>")
    except urllib.error.HTTPError as e:
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            msg = err_body.get("error", {}).get("message", str(e))
            print(f"❌ 导入失败: {msg}")
        except Exception:
            print(f"❌ 服务端响应错误: {e.code}")
    except Exception as e:
        print(f"⚠️ 无法连接到本地知轻服务端，请确保知轻微服务守护进程正常运行 (127.0.0.1:3000): {e}")

def main():
    check_service_status()
    qq_id = os.environ.get("QQMATRIX_USER_ID", "").strip()
    cmd = os.environ.get("QQMATRIX_CMD", "").strip().lower()
    args = os.environ.get("QQMATRIX_ARGS", "").strip()
    sender_name = os.environ.get("QQMATRIX_SENDER_NAME", "QQ用户").strip()

    if not cmd and len(sys.argv) > 1:
        first_arg = sys.argv[1].strip()
        if first_arg.startswith("/"):
            cmd = first_arg[1:].lower()
        else:
            cmd = first_arg.lower()

    bind_commands = ["bind", "绑定"]
    reset_commands = ["resetpwd", "重置密码", "忘记密码", "找回密码"]
    sync_commands = [
        "sync", "导入", "记入", "同步",
        "导入知轻", "同步知轻", "记入知轻", "导入云端", "同步到知轻", "导入知青", "同步知青", "记入知青",
        "导入早餐", "记入早餐", "同步早餐",
        "导入午餐", "记入午餐", "同步午餐", "导入中饭", "记入中饭",
        "导入晚餐", "记入晚餐", "同步晚餐", "导入晚饭", "记入晚饭",
        "导入加餐", "记入加餐", "同步加餐",
        "exercise", "burn",
        "导入运动", "记入运动", "同步运动",
        "导入消耗", "记入消耗", "同步消耗",
        "导入运动消耗", "记入运动消耗", "同步运动消耗"
    ]
    invite_commands = ["invite", "邀请码", "生成邀请码", "创建邀请码"]
    summary_commands = [
        "今日记录", "今日总结", "今日摄入", "今日消耗", "今日热量",
        "热量统计", "能量账单", "日报", "总结", "今日", "today", "stats"
    ]
    delete_commands = [
        "del", "delete", "undo",
        "删除记录", "删除导入", "撤销导入", "撤回导入", "撤销记录", "删除今日",
        "删除早餐", "删除午餐", "删除中饭", "删除晚餐", "删除晚饭", "删除加餐", "删除运动"
    ]

    if cmd in bind_commands:
        handle_bind(qq_id, args)
    elif cmd in reset_commands or any(cmd.startswith(s) for s in reset_commands):
        handle_password_reset(qq_id)
    elif cmd in invite_commands or any(cmd.startswith(s) for s in invite_commands):
        handle_invite(qq_id, args)
    elif cmd in summary_commands or any(cmd.startswith(s) for s in summary_commands):
        handle_daily_summary(qq_id, args)
    elif cmd in delete_commands:
        handle_delete(qq_id, args, cmd=cmd)
    elif cmd in sync_commands or any(cmd.startswith(s) for s in sync_commands):
        handle_sync(qq_id, args, sender_name, cmd=cmd)
    else:
        if args.isdigit() and len(args) == 6:
            handle_bind(qq_id, args)
        else:
            handle_sync(qq_id, args, sender_name, cmd=cmd)

if __name__ == "__main__":
    main()
