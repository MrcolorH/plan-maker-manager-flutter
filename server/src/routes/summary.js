import { db } from '../db.js';

const K_LIFE_FACTOR = 1.2;

function formatLocalDate(d = new Date()) {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

function numOrNull(v) {
  return typeof v === 'number' && Number.isFinite(v) ? v : null;
}

function roundOrZero(v) {
  return typeof v === 'number' && Number.isFinite(v) ? Math.round(v) : 0;
}

function timeToMin(t) {
  if (typeof t !== 'string' || !t.includes(':')) return 9999;
  const [h, m] = t.split(':').map(Number);
  if (!Number.isFinite(h) || !Number.isFinite(m)) return 9999;
  return h * 60 + m;
}

function entryCheckKey(e) {
  return e.source === 'plan'
    ? `${e.kind === 'meal' ? 'meal' : 'exercise'}:${e.planItemId || ''}`
    : `temp:${e.id || ''}`;
}

function getEffectiveWeight(weightRecords, dateStr) {
  const records = weightRecords?.records || {};
  const dates = Object.keys(records).filter((d) => d <= dateStr).sort();
  for (let i = dates.length - 1; i >= 0; i--) {
    const w = records[dates[i]]?.weight;
    if (typeof w === 'number' && w > 0) return w;
  }
  return null;
}

function getEffectiveBodyFat(weightRecords, dateStr) {
  const records = weightRecords?.records || {};
  const dates = Object.keys(records).filter((d) => d <= dateStr).sort();
  for (let i = dates.length - 1; i >= 0; i--) {
    const bf = records[dates[i]]?.bodyFat;
    if (typeof bf === 'number' && bf > 0) return bf;
  }
  return null;
}

function baseBurnForDate(settings, weightRecords, dateStr) {
  const records = weightRecords?.records || {};
  let hitDate = null;
  let hit = null;
  for (const [d, entry] of Object.entries(records)) {
    if (d <= dateStr && entry && typeof entry.bmr === 'number' && entry.bmr > 0) {
      if (hitDate === null || d > hitDate) {
        hitDate = d;
        hit = entry;
      }
    }
  }
  if (hit) return Math.round(hit.bmr * K_LIFE_FACTOR);

  const baseline = weightRecords?.baseline;
  if (baseline && baseline.base > 0 && baseline.date && dateStr < baseline.date) {
    return Math.round(baseline.base);
  }

  const bmr = roundOrZero(settings?.bmr);
  if (bmr > 0) return Math.round(bmr * K_LIFE_FACTOR);
  return roundOrZero(settings?.tdee) || 2000;
}

function calculateFatLossMacroTargets({ targetCalories, weight, bodyFat, gender, height }) {
  const target = targetCalories > 0 ? targetCalories : 1800;
  let w;
  if (weight && weight > 0) {
    w = weight;
  } else if (height && height > 0) {
    const raw = (gender === 'female' ? height - 105 : height - 100) * 0.9;
    w = Math.min(120, Math.max(45, raw));
  } else {
    w = gender === 'female' ? 55 : 70;
  }

  const lbm = (bodyFat && bodyFat > 5 && bodyFat < 60)
    ? w * (1 - bodyFat / 100)
    : (gender === 'female' ? w * 0.75 : w * 0.82);

  const minP = gender === 'female' ? 60 : 75;
  const maxP = Math.max(minP, Math.round((target * 0.35) / 4));
  const protein = Math.min(maxP, Math.max(minP, Math.round(lbm * 2.0)));

  const minF = gender === 'female' ? 35 : 45;
  const maxF = Math.max(minF, Math.round((target * 0.28) / 9));
  const fat = Math.min(maxF, Math.max(minF, Math.round(w * 0.75)));

  const remainCal = target - protein * 4 - fat * 9;
  const carbs = Math.max(50, Math.round(remainCal / 4));

  return { protein, carbs, fat };
}

function getTasksForDate(planData, dateStr) {
  const startedAt = planData?.meta?.startedAt || '';
  if (startedAt && dateStr < startedAt) {
    return { meals: [], exercises: [] };
  }
  const [y, m, d] = dateStr.split('-').map(Number);
  const dt = new Date(y, m - 1, d);
  const weekday = dt.getDay() === 0 ? 7 : dt.getDay(); // 1=Mon..7=Sun

  const hit = (it) => {
    const dates = Array.isArray(it.dates) ? it.dates : [];
    if (dates.length > 0) return dates.includes(dateStr);
    const startDate = it.startDate || '';
    const endDate = it.endDate || '';
    const inRange = (!startDate || dateStr >= startDate) && (!endDate || dateStr <= endDate);
    const days = Array.isArray(it.days) ? it.days : [];
    return inRange && (days.length === 0 || days.includes(weekday));
  };

  const meals = (Array.isArray(planData?.meals) ? planData.meals : [])
    .filter(hit)
    .sort((a, b) => timeToMin(a.time) - timeToMin(b.time));
  const exercises = (Array.isArray(planData?.exercises) ? planData.exercises : [])
    .filter(hit)
    .sort((a, b) => timeToMin(a.time) - timeToMin(b.time));

  return { meals, exercises };
}

function firstLineTitle(content, fallback) {
  if (typeof content !== 'string' || !content.trim()) return fallback;
  return content.trim().split(/\r?\n/)[0].replace(/^【|】$/g, '').trim() || fallback;
}

export default async function summaryRoutes(fastify, options) {
  /**
   * 内部接口：根据 QQ 号查询该 QQ 绑定知轻账号的指定日期（默认今日）摄入/消耗/目标汇总
   * 仅限本机 127.0.0.1 回环调用，严禁公网访问
   */
  fastify.get('/internal/summary/daily', async (request, reply) => {
    const { qqId, date } = request.query || {};
    if (!qqId) {
      return reply.status(400).send({
        error: { code: 'BAD_REQUEST', message: '缺少 qqId 参数' },
      });
    }

    const targetDate = /^\d{4}-\d{2}-\d{2}$/.test(String(date || ''))
      ? String(date)
      : formatLocalDate();

    const binding = db.prepare('SELECT user_id FROM user_qq_bindings WHERE qq_id = ?').get(String(qqId));
    if (!binding) {
      return reply.status(404).send({
        error: {
          code: 'QQ_NOT_BOUND',
          message: `QQ (${qqId}) 尚未绑定知轻账号，无法查询云端记录。请先在知轻 App 获取 6 位绑定码并发送 /bind <绑定码>。`,
        },
      });
    }

    const userId = binding.user_id;
    const user = db.prepare('SELECT id, username FROM users WHERE id = ?').get(userId);
    const snapshot = db.prepare('SELECT payload, server_updated_at FROM sync_snapshots WHERE user_id = ?').get(userId);

    let data = {};
    if (snapshot?.payload) {
      try {
        const parsed = JSON.parse(snapshot.payload);
        data = (parsed && typeof parsed === 'object' && parsed.data && typeof parsed.data === 'object')
          ? parsed.data
          : (parsed || {});
      } catch {
        data = {};
      }
    }

    const planData = data.planData || {};
    const settings = data.settings || {};
    const checkRecords = (data.checkRecords && data.checkRecords[targetDate]) || {};
    const dayEntriesMap = data.dayEntries || {};
    const weightRecords = data.weightRecords || {};
    const onboarding = data.onboardingState || {};
    const profile = onboarding.profile || settings.profile || null;

    let plannedIntake = 0;
    let mealIntake = 0;
    let tempIntake = 0;
    let planBurn = 0;
    let tempBurn = 0;
    let intakeProtein = 0;
    let intakeCarbs = 0;
    let intakeFat = 0;
    let taskCount = 0;
    let doneCount = 0;

    const mealsList = [];
    const exercisesList = [];

    const snapshotEntries = Array.isArray(dayEntriesMap[targetDate]) ? dayEntriesMap[targetDate] : null;

    if (snapshotEntries) {
      const isChecked = (e) => Object.prototype.hasOwnProperty.call(checkRecords, entryCheckKey(e));
      const isCheckedEntry = (e) => {
        if (e.source !== 'plan' && e.slot === 'snack') return true;
        return isChecked(e);
      };

      const planMeals = snapshotEntries.filter((e) => e.source === 'plan' && e.kind === 'meal');
      const planExs = snapshotEntries.filter((e) => e.source === 'plan' && e.kind === 'exercise');
      const extraMeals = snapshotEntries.filter((e) => e.source !== 'plan' && e.kind === 'meal');
      const extraExs = snapshotEntries.filter((e) => e.source !== 'plan' && e.kind === 'exercise');

      taskCount = planMeals.length + planExs.length;

      for (const m of planMeals) {
        const cal = roundOrZero(m.calories);
        const done = isChecked(m);
        plannedIntake += cal;
        if (done) {
          doneCount += 1;
          mealIntake += cal;
          intakeProtein += roundOrZero(m.protein);
          intakeCarbs += roundOrZero(m.carbs);
          intakeFat += roundOrZero(m.fat);
        }
        mealsList.push({
          name: firstLineTitle(m.content, '计划餐食'),
          slot: m.slot || 'meal',
          time: m.time || '',
          calories: cal,
          protein: roundOrZero(m.protein),
          carbs: roundOrZero(m.carbs),
          fat: roundOrZero(m.fat),
          checked: done,
          isPlan: true,
          pending: false,
        });
      }

      for (const s of extraMeals) {
        const cal = roundOrZero(s.calories);
        const done = isCheckedEntry(s);
        if (done) {
          tempIntake += cal;
          intakeProtein += roundOrZero(s.protein);
          intakeCarbs += roundOrZero(s.carbs);
          intakeFat += roundOrZero(s.fat);
        }
        mealsList.push({
          name: firstLineTitle(s.content, '加餐/记录'),
          slot: s.slot || 'snack',
          time: s.time || '',
          calories: cal,
          protein: roundOrZero(s.protein),
          carbs: roundOrZero(s.carbs),
          fat: roundOrZero(s.fat),
          checked: done,
          isPlan: false,
          pending: false,
        });
      }

      for (const ex of planExs) {
        const cal = roundOrZero(ex.calories);
        const done = isChecked(ex);
        if (done) {
          doneCount += 1;
          planBurn += cal;
        }
        exercisesList.push({
          name: firstLineTitle(ex.content, '计划运动'),
          time: ex.time || '',
          calories: cal,
          checked: done,
          isPlan: true,
          pending: false,
        });
      }

      for (const ex of extraExs) {
        const cal = roundOrZero(ex.calories);
        tempBurn += cal;
        exercisesList.push({
          name: firstLineTitle(ex.content, '临时运动'),
          time: ex.time || '',
          calories: cal,
          checked: true,
          isPlan: false,
          pending: false,
        });
      }
    } else {
      // Fallback: 按当前计划 + tempTasks + extraFoods + mealAdjust 投影
      const tasks = getTasksForDate(planData, targetDate);
      const mealAdjust = (data.mealAdjust && data.mealAdjust[targetDate]) || {};
      const tempTasks = Array.isArray(data.tempTasks?.[targetDate]) ? data.tempTasks[targetDate] : [];
      const extraFoods = Array.isArray(data.extraFoods?.[targetDate]) ? data.extraFoods[targetDate] : [];

      taskCount = tasks.meals.length + tasks.exercises.length;

      for (const m of tasks.meals) {
        const adj = mealAdjust[`meal:${m.id}`] || mealAdjust[m.id];
        const cal = adj && typeof adj.calories === 'number' ? Math.round(adj.calories) : roundOrZero(m.calories);
        const done = Object.prototype.hasOwnProperty.call(checkRecords, `meal:${m.id}`);
        plannedIntake += roundOrZero(m.calories);
        if (done) {
          doneCount += 1;
          mealIntake += cal;
          intakeProtein += roundOrZero(m.protein);
          intakeCarbs += roundOrZero(m.carbs);
          intakeFat += roundOrZero(m.fat);
        }
        mealsList.push({
          name: m.name || '计划餐食',
          slot: m.type || 'meal',
          time: m.time || '',
          calories: cal,
          protein: roundOrZero(m.protein),
          carbs: roundOrZero(m.carbs),
          fat: roundOrZero(m.fat),
          checked: done,
          isPlan: true,
          pending: false,
        });
      }

      for (const ex of tasks.exercises) {
        const cal = roundOrZero(ex.caloriesBurned);
        const done = Object.prototype.hasOwnProperty.call(checkRecords, `exercise:${ex.id}`);
        if (done) {
          doneCount += 1;
          planBurn += cal;
        }
        exercisesList.push({
          name: ex.name || '计划运动',
          time: ex.time || '',
          calories: cal,
          checked: done,
          isPlan: true,
          pending: false,
        });
      }

      for (const t of tempTasks) {
        const cal = roundOrZero(t.calories);
        if (t.type === 'exercise') {
          tempBurn += cal;
          exercisesList.push({
            name: t.name || '临时运动',
            time: t.time || '',
            calories: cal,
            checked: true,
            isPlan: false,
            pending: false,
          });
        } else {
          tempIntake += cal;
          mealsList.push({
            name: t.name || '临时加餐',
            slot: 'snack',
            time: t.time || '',
            calories: cal,
            protein: 0,
            carbs: 0,
            fat: 0,
            checked: true,
            isPlan: false,
            pending: false,
          });
        }
      }

      for (const f of extraFoods) {
        const cal = roundOrZero(f?.calories);
        tempIntake += cal;
        mealsList.push({
          name: f?.name || '加餐记录',
          slot: 'snack',
          time: '',
          calories: cal,
          protein: 0,
          carbs: 0,
          fat: 0,
          checked: true,
          isPlan: false,
          pending: false,
        });
      }
    }

    // 合并 QQ 机器人推送的 pending_entries：
    // - 若快照中尚未包含当日 dayEntries（例如手机尚未上传今日全量快照），则同时合并 is_consumed=0 与 is_consumed=1 的记录，避免手机端拉取后尚未回传快照导致今日记录漏算；
    // - 若快照中已包含当日 dayEntries，则仅合并尚未消费 (is_consumed=0) 或在快照上传之后新创建 (created_at > snapshot.server_updated_at) 的记录，并做一次内容去重。
    const snapshotUpdatedAt = snapshot?.server_updated_at || 0;
    const pendingRows = snapshotEntries
      ? db.prepare(`
          SELECT id, kind, slot, content, calories, protein, carbs, fat, created_at, is_consumed
          FROM pending_entries
          WHERE user_id = ? AND date = ? AND (is_consumed = 0 OR created_at > ?)
          ORDER BY created_at ASC
        `).all(userId, targetDate, snapshotUpdatedAt)
      : db.prepare(`
          SELECT id, kind, slot, content, calories, protein, carbs, fat, created_at, is_consumed
          FROM pending_entries
          WHERE user_id = ? AND date = ?
          ORDER BY created_at ASC
        `).all(userId, targetDate);

    let unconsumedCount = 0;
    const existingMealKeys = new Set(
      mealsList.filter((m) => m.checked).map((m) => `${m.slot}:${m.calories}:${m.name}`),
    );
    const existingExKeys = new Set(
      exercisesList.filter((e) => e.checked).map((e) => `${e.calories}:${e.name}`),
    );

    for (const row of pendingRows) {
      const cal = roundOrZero(row.calories);
      const isPendingSync = row.is_consumed === 0;
      const dt = new Date((row.created_at || 0) * 1000);
      const hhmm = row.created_at
        ? `${String(dt.getHours()).padStart(2, '0')}:${String(dt.getMinutes()).padStart(2, '0')}`
        : '';

      if (row.kind === 'exercise') {
        const title = firstLineTitle(row.content, '临时运动');
        if (snapshotEntries && existingExKeys.has(`${cal}:${title}`)) continue;
        if (isPendingSync) unconsumedCount += 1;
        tempBurn += cal;
        exercisesList.push({
          name: title,
          time: hhmm,
          calories: cal,
          checked: true,
          isPlan: false,
          pending: isPendingSync,
        });
      } else {
        const title = firstLineTitle(row.content, '餐品打卡');
        const slot = row.slot || 'snack';
        if (snapshotEntries && existingMealKeys.has(`${slot}:${cal}:${title}`)) continue;
        if (isPendingSync) unconsumedCount += 1;

        // 若当日尚无手机端 dayEntries 快照，且存在同餐次未打卡的计划占位项，
        // 则按 App 端消费逻辑覆盖该餐次占位项，避免卡片同时出现「未打卡计划餐」和「实际录入餐」
        if (!snapshotEntries && ['breakfast', 'lunch', 'dinner'].includes(slot)) {
          const planIdx = mealsList.findIndex((m) => m.isPlan && !m.checked && m.slot === slot);
          if (planIdx !== -1) {
            mealsList.splice(planIdx, 1);
            doneCount += 1;
          }
        }

        tempIntake += cal;
        intakeProtein += roundOrZero(row.protein);
        intakeCarbs += roundOrZero(row.carbs);
        intakeFat += roundOrZero(row.fat);
        mealsList.push({
          name: title,
          slot,
          time: hhmm,
          calories: cal,
          protein: roundOrZero(row.protein),
          carbs: roundOrZero(row.carbs),
          fat: roundOrZero(row.fat),
          checked: true,
          isPlan: false,
          pending: isPendingSync,
        });
      }
    }

    const hasSnapshot = Boolean(snapshot);
    const intake = mealIntake + tempIntake;
    const exerciseBurn = planBurn + tempBurn;
    const baseBurn = hasSnapshot ? baseBurnForDate(settings, weightRecords, targetDate) : 0;
    const totalBurn = baseBurn + exerciseBurn;
    const deficit = hasSnapshot ? (totalBurn - intake) : null;

    const meta = planData.meta || {};
    const targetCalories = !hasSnapshot
      ? 0
      : ((numOrNull(meta.dailyCalorieTarget) && meta.dailyCalorieTarget > 0)
          ? Math.round(meta.dailyCalorieTarget)
          : (roundOrZero(settings.dailyCalorieTarget) > 0
              ? roundOrZero(settings.dailyCalorieTarget)
              : (plannedIntake > 0 ? Math.round(plannedIntake) : (roundOrZero(settings.tdee) || baseBurn))));

    const effWeight = getEffectiveWeight(weightRecords, targetDate) ?? numOrNull(profile?.weight) ?? numOrNull(meta.baseWeight);
    const effBodyFat = getEffectiveBodyFat(weightRecords, targetDate) ?? numOrNull(profile?.bodyFat);
    const computedMacros = hasSnapshot
      ? calculateFatLossMacroTargets({
          targetCalories,
          weight: effWeight,
          bodyFat: effBodyFat,
          gender: profile?.gender,
          height: numOrNull(profile?.height),
        })
      : { protein: 0, carbs: 0, fat: 0 };

    const targetProtein = !hasSnapshot ? 0 : (numOrNull(meta.targetProtein) ? Math.round(meta.targetProtein) : computedMacros.protein);
    const targetCarbs = !hasSnapshot ? 0 : (numOrNull(meta.targetCarbs) ? Math.round(meta.targetCarbs) : computedMacros.carbs);
    const targetFat = !hasSnapshot ? 0 : (numOrNull(meta.targetFat) ? Math.round(meta.targetFat) : computedMacros.fat);

    return {
      success: true,
      user: {
        id: userId,
        username: user?.username || '知轻用户',
        qqId: String(qqId),
      },
      date: targetDate,
      hasSnapshot: Boolean(snapshot),
      snapshotUpdatedAt: snapshot?.server_updated_at || null,
      pendingCount: unconsumedCount,
      targets: {
        calories: targetCalories,
        protein: targetProtein,
        carbs: targetCarbs,
        fat: targetFat,
        tdee: baseBurn,
      },
      summary: {
        intake,
        plannedIntake,
        mealIntake,
        tempIntake,
        baseBurn,
        exerciseBurn,
        planBurn,
        tempBurn,
        totalBurn,
        deficit,
        protein: Math.max(0, intakeProtein),
        carbs: Math.max(0, intakeCarbs),
        fat: Math.max(0, intakeFat),
        taskCount,
        doneCount,
      },
      meals: mealsList,
      exercises: exercisesList,
    };
  });
}
