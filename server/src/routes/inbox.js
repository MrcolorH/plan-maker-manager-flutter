import { db } from '../db.js';
import { authenticate } from '../auth.js';
import crypto from 'node:crypto';
import { parseMealText, parseExerciseText } from '../utils/textParser.js';

const VALID_MEAL_SLOTS = ['breakfast', 'lunch', 'dinner', 'snack'];
const EXERCISE_SKILL_IDS = new Set([
  'exercise_burn_estimator',
  'exercise',
  'workout',
  'burn_estimator',
  'zhiqing_import_exercise',
]);
const MEAL_SKILL_IDS = new Set([
  'meal_calorie_estimator',
  'food',
  'meal_estimator',
  'calorie',
  'zhiqing_import_cloud',
  'import',
  'sync',
]);

export default async function inboxRoutes(fastify, options) {
  // 1. QQ 机器人写入待录入信箱 (仅限 127.0.0.1 访问)
  fastify.post('/internal/inbox/push', async (request, reply) => {
    const { qqId, date, kind, slot, content, calories, protein, carbs, fat, items, detail } = request.body || {};

    if (!qqId || !date || !content || calories === undefined) {
      return reply.status(400).send({
        error: { code: 'BAD_REQUEST', message: '缺少必要字段 (qqId, date, content, calories)' }
      });
    }

    // 根据 QQ 号查找绑定的知轻用户
    const binding = db.prepare('SELECT user_id FROM user_qq_bindings WHERE qq_id = ?').get(qqId.toString());
    if (!binding) {
      return reply.status(404).send({
        error: {
          code: 'UNBOUND_QQ',
          message: `QQ (${qqId}) 尚未绑定知轻账号，无法同步。请在 App 生成绑定码进行绑定。`
        }
      });
    }

    const finalKind = kind === 'exercise' ? 'exercise' : 'meal';
    const finalSlot = finalKind === 'exercise' ? '' : (slot || 'lunch');
    const entryId = crypto.randomUUID();
    const now = Math.floor(Date.now() / 1000);
    let finalItems = items;
    if ((!finalItems || finalItems.length === 0) && detail) {
      const parsed = finalKind === 'exercise' ? parseExerciseText(detail) : parseMealText(detail);
      if (parsed.items && parsed.items.length > 0) {
        finalItems = parsed.items;
      }
    }
    const itemsJson = finalItems ? JSON.stringify(finalItems) : null;

    db.prepare(`
      INSERT INTO pending_entries (
        id, user_id, date, kind, slot, content, calories, protein, carbs, fat, detail, items_json, source, created_at, is_consumed
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'qq_bot', ?, 0)
    `).run(
      entryId,
      binding.user_id,
      date,
      finalKind,
      finalSlot,
      content,
      calories,
      finalKind === 'exercise' ? 0 : (protein || 0),
      finalKind === 'exercise' ? 0 : (carbs || 0),
      finalKind === 'exercise' ? 0 : (fat || 0),
      detail || null,
      itemsJson,
      now
    );

    return {
      success: true,
      id: entryId,
      kind: finalKind,
      userId: binding.user_id,
      message: '已成功存入知轻待录入信箱'
    };
  });

  // 2. 手机端拉取待录入条目 (受 JWT 保护，仅能拉取自己的)
  fastify.get('/api/v1/inbox/pending', { preHandler: authenticate }, async (request, reply) => {
    const userId = request.user.id;

    const rows = db.prepare(`
      SELECT * FROM pending_entries 
      WHERE user_id = ? AND is_consumed = 0 
      ORDER BY created_at ASC
    `).all(userId);

    const entries = rows.map((row) => ({
      id: row.id,
      date: row.date,
      kind: row.kind === 'exercise' ? 'exercise' : 'meal',
      slot: row.kind === 'exercise' ? '' : row.slot,
      content: row.content,
      calories: row.calories,
      protein: row.protein,
      carbs: row.carbs,
      fat: row.fat,
      detail: row.detail,
      items: row.items_json ? JSON.parse(row.items_json) : null,
      source: row.source,
      createdAt: row.created_at,
    }));

    return { entries };
  });

  // 3. 手机端确认条目已入库消费 (受 JWT 保护，仅允许当前主设备正式消费)
  fastify.post('/api/v1/inbox/ack', { preHandler: authenticate }, async (request, reply) => {
    const userId = request.user.id;
    const { ids, deviceId } = request.body || {};

    const user = db.prepare('SELECT primary_device_id, primary_device_name FROM users WHERE id = ?').get(userId);
    if (user?.primary_device_id && user.primary_device_id !== deviceId) {
      return reply.status(409).send({
        error: {
          code: 'PRIMARY_CHANGED',
          message: `仅主设备【${user.primary_device_name || '主设备'}】可正式确认消费收件箱`,
          primaryDeviceId: user.primary_device_id,
          primaryDeviceName: user.primary_device_name || null,
        }
      });
    }

    if (!Array.isArray(ids) || ids.length === 0) {
      return { success: true, count: 0 };
    }

    const placeholders = ids.map(() => '?').join(',');
    const stmt = db.prepare(`
      UPDATE pending_entries 
      SET is_consumed = 1 
      WHERE user_id = ? AND id IN (${placeholders})
    `);

    const result = stmt.run(userId, ...ids);

    return {
      success: true,
      consumedCount: result.changes
    };
  });

  // 4. 接收来自 QQMatrix 的通用技能后置动作 Webhook (Generic Skill Exit Hook)
  fastify.post('/internal/hooks/skill-exit', async (request, reply) => {
    const { event, skillId, userId, lastAssistantMessage } = request.body || {};

    if (event !== 'skill_exit' || !userId) {
      return reply.status(400).send({ error: { code: 'BAD_REQUEST', message: '非法事件负载' } });
    }

    const normSkillId = skillId ? skillId.toLowerCase() : '';
    const isAllowedSkill = !normSkillId || MEAL_SKILL_IDS.has(normSkillId) || EXERCISE_SKILL_IDS.has(normSkillId);
    if (!isAllowedSkill) {
      return { success: true, ignored: true, note: null };
    }

    // 检查 QQ 是否已与知轻绑定
    const binding = db.prepare('SELECT user_id FROM user_qq_bindings WHERE qq_id = ?').get(userId.toString());
    if (!binding) {
      return reply.status(200).send({
        success: false,
        note: `（⚠️ 您的 QQ 尚未绑定知轻账号，已跳过云端录入）`
      });
    }

    // 从 AI 助手的完整回复长文本中解析或直接使用插件已结构化的数据
    const text = lastAssistantMessage || '';

    const bodyKind = (request.body.kind || '').toString().toLowerCase().trim();
    const finalKind = (bodyKind === 'exercise' || EXERCISE_SKILL_IDS.has(normSkillId)) ? 'exercise' : 'meal';
    const isExercise = finalKind === 'exercise';

    // 优先采用调用方 (如 QQ 插件已通过知轻提示词转换好) 的结构化数据
    const bodyContent = request.body.content;
    const bodyCalories = request.body.calories;
    const bodyProtein = request.body.protein;
    const bodyCarbs = request.body.carbs;
    const bodyFat = request.body.fat;
    const bodyItems = request.body.items;
    const bodySlot = request.body.slot;
    const bodyDetail = request.body.detail;

    let finalContent = bodyContent;
    let finalCalories = bodyCalories;
    let finalProtein = isExercise ? 0 : (bodyProtein !== undefined ? bodyProtein : null);
    let finalCarbs = isExercise ? 0 : (bodyCarbs !== undefined ? bodyCarbs : null);
    let finalFat = isExercise ? 0 : (bodyFat !== undefined ? bodyFat : null);
    let finalItems = bodyItems;
    let finalSlot = isExercise ? '' : ((bodySlot && VALID_MEAL_SLOTS.includes(bodySlot)) ? bodySlot : null);

    let parsed = null;
    // 若缺少核心结构化字段，调用本地文本解析器兜底
    const needParse = isExercise
      ? (!finalContent || finalCalories === undefined || !finalItems || finalItems.length === 0)
      : (!finalSlot || !finalContent || finalCalories === undefined || !finalItems || finalItems.length === 0);

    if (needParse) {
      parsed = isExercise ? parseExerciseText(text) : parseMealText(text);
      if (!isExercise && !finalSlot && parsed && parsed.slot && VALID_MEAL_SLOTS.includes(parsed.slot)) {
        finalSlot = parsed.slot;
      }
      if (!finalContent && parsed) {
        finalContent = parsed.content;
      }
      if (finalCalories === undefined && parsed) {
        finalCalories = parsed.calories;
      }
      if (!isExercise) {
        if ((finalProtein === null || finalProtein === undefined) && parsed) {
          finalProtein = parsed.protein;
        }
        if ((finalCarbs === null || finalCarbs === undefined) && parsed) {
          finalCarbs = parsed.carbs;
        }
        if ((finalFat === null || finalFat === undefined) && parsed) {
          finalFat = parsed.fat;
        }
      }
      if ((!finalItems || finalItems.length === 0) && parsed) {
        finalItems = parsed.items;
      }
    }

    if (!isExercise && !finalSlot) finalSlot = 'lunch';
    if (isExercise) finalSlot = '';
    if (!finalContent) finalContent = isExercise ? '临时运动' : '餐品打卡';
    if (finalCalories === undefined || finalCalories === null) finalCalories = 0;

    // 若 content 中尚未包含明细清单，且具备拆解列表，智能追加明细行，确保详情完整
    const detailLabel = isExercise ? '运动明细' : '食材明细';
    if (finalItems && finalItems.length > 0 && finalContent && !finalContent.includes(detailLabel)) {
      const itemStrings = finalItems.map(it => {
        const p = it.portion ? ` (${it.portion})` : '';
        return `${it.name}${p}`;
      });
      // 避免重复追加
      if (!finalContent.includes(finalItems[0].name)) {
        finalContent = `${finalContent}\n${detailLabel}：${itemStrings.join('、')}`;
      }
    }

    // 本地日期 (避免 UTC 导致的东八区早 8 点前跨天问题)
    const d = new Date();
    const year = d.getFullYear();
    const month = String(d.getMonth() + 1).padStart(2, '0');
    const day = String(d.getDate()).padStart(2, '0');
    const today = `${year}-${month}-${day}`;

    const entryId = crypto.randomUUID();
    const now = Math.floor(Date.now() / 1000);
    const itemsJson = (finalItems && finalItems.length > 0) ? JSON.stringify(finalItems) : null;
    const storedDetail = (typeof bodyDetail === 'string' && bodyDetail.trim()) ? bodyDetail.trim() : text;

    db.prepare(`
      INSERT INTO pending_entries (
        id, user_id, date, kind, slot, content, calories, protein, carbs, fat, detail, items_json, source, created_at, is_consumed
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'qq_bot', ?, 0)
    `).run(
      entryId,
      binding.user_id,
      today,
      finalKind,
      finalSlot,
      finalContent,
      finalCalories,
      finalProtein || 0,
      finalCarbs || 0,
      finalFat || 0,
      storedDetail,
      itemsJson,
      now
    );

    const typePrefix = isExercise ? '（运动消耗）' : '';
    const calLabel = isExercise ? '消耗' : '总热量';
    let summaryNote = `已自动存入知轻待录入信箱${typePrefix}：【${finalContent}】`;
    if (finalItems && finalItems.length > 0) {
      summaryNote += `包含 ${finalItems.length} 项，${calLabel} ${finalCalories} kcal ✨`;
    } else {
      summaryNote += `${calLabel} ${finalCalories} kcal ✨`;
    }

    return {
      success: true,
      note: summaryNote,
      entry: {
        id: entryId,
        kind: finalKind,
        slot: finalSlot,
        content: finalContent,
        calories: finalCalories,
        protein: finalProtein || 0,
        carbs: finalCarbs || 0,
        fat: finalFat || 0,
        detail: storedDetail,
        items: finalItems || []
      }
    };
  });

}
