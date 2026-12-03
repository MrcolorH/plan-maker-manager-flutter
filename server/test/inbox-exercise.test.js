import Fastify from 'fastify';
import assert from 'node:assert';
import { db, initDatabase } from '../src/db.js';
import inboxRoutes from '../src/routes/inbox.js';
import { parseExerciseText } from '../src/utils/textParser.js';

initDatabase();

// 1. 文本解析器测试：运动消耗
const exTextBlock = `主人这次训练强度不错呀，按体重估算消耗如下：

1. 室外慢跑
预估时长：30分钟 | 预估消耗：240 kcal

2. 跳绳
运动量：1000个 | 预估消耗：110 kcal

3. 静态拉伸
时长：10分钟 | 预估消耗：25 kcal

总消耗：约 375 kcal`;

const parsedBlock = parseExerciseText(exTextBlock);
assert.strictEqual(parsedBlock.kind, 'exercise');
assert.strictEqual(parsedBlock.slot, '');
assert.strictEqual(parsedBlock.calories, 375);
assert.strictEqual(parsedBlock.items.length, 3);
assert.strictEqual(parsedBlock.items[0].name, '室外慢跑');
assert.strictEqual(parsedBlock.items[0].portion, '30分钟');
assert.strictEqual(parsedBlock.items[0].calories, 240);

const exTextInline = '慢跑30分钟≈220，静态拉伸10分钟≈30，合计250';
const parsedInline = parseExerciseText(exTextInline);
assert.strictEqual(parsedInline.calories, 250);
assert.strictEqual(parsedInline.items.length, 2);

// 2. 路由闭环测试
const rand = Math.floor(Math.random() * 100000);
const testUsername = `test_ex_user_${rand}`;
const testQqId = `888${rand}`;

const userRes = db.prepare('INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)').run(
  testUsername, 'hash', Math.floor(Date.now() / 1000)
);
const testUserId = userRes.lastInsertRowid;

db.prepare('INSERT INTO user_qq_bindings (qq_id, user_id, bound_at) VALUES (?, ?, ?)').run(
  testQqId, testUserId, Math.floor(Date.now() / 1000)
);

const app = Fastify();
await app.register(inboxRoutes);

try {
  // Case A: skill-exit 携带结构化运动数据
  const res1 = await app.inject({
    method: 'POST',
    url: '/internal/hooks/skill-exit',
    payload: {
      event: 'skill_exit',
      skillId: 'zhiqing_import_cloud',
      userId: testQqId,
      kind: 'exercise',
      slot: '',
      content: '【夜跑与跳绳】\n慢跑 30 分钟，跳绳 10 分钟',
      calories: 350,
      items: [
        { name: '慢跑', portion: '30分钟', calories: 240 },
        { name: '跳绳', portion: '10分钟', calories: 110 }
      ],
      detail: '慢跑30分钟≈240，跳绳10分钟≈110，合计350'
    }
  });
  const body1 = JSON.parse(res1.body);
  assert.strictEqual(body1.success, true);
  assert.strictEqual(body1.entry.kind, 'exercise');
  assert.strictEqual(body1.entry.slot, '');
  assert.strictEqual(body1.entry.calories, 350);
  assert.ok(!body1.entry.content.includes('食材明细'), '运动记录不应拼接食材明细');

  // Case B: skill-exit 未传结构化字段，通过 exercise_burn_estimator 回退文本解析
  const res2 = await app.inject({
    method: 'POST',
    url: '/internal/hooks/skill-exit',
    payload: {
      event: 'skill_exit',
      skillId: 'exercise_burn_estimator',
      userId: testQqId,
      lastAssistantMessage: exTextBlock
    }
  });
  const body2 = JSON.parse(res2.body);
  assert.strictEqual(body2.success, true);
  assert.strictEqual(body2.entry.kind, 'exercise');
  assert.strictEqual(body2.entry.slot, '');
  assert.strictEqual(body2.entry.calories, 375);
  assert.strictEqual(body2.entry.items.length, 3);

  // Case C: /internal/inbox/push 显式推送 exercise
  const res3 = await app.inject({
    method: 'POST',
    url: '/internal/inbox/push',
    payload: {
      qqId: testQqId,
      date: '2026-12-03',
      kind: 'exercise',
      content: '羽毛球双打 1小时',
      calories: 380,
      items: [{ name: '羽毛球双打', portion: '1小时', calories: 380 }]
    }
  });
  const body3 = JSON.parse(res3.body);
  assert.strictEqual(body3.success, true);
  assert.strictEqual(body3.kind, 'exercise');

  // 验证数据库落库值
  const rows = db.prepare('SELECT kind, slot, calories, protein, carbs, fat FROM pending_entries WHERE user_id = ? ORDER BY rowid ASC').all(testUserId);
  assert.strictEqual(rows.length, 3);
  for (const r of rows) {
    assert.strictEqual(r.kind, 'exercise');
    assert.strictEqual(r.slot, '');
    assert.strictEqual(r.protein, 0);
    assert.strictEqual(r.carbs, 0);
    assert.strictEqual(r.fat, 0);
  }
  console.log('🎉 运动消耗后端解析与入箱集成测试全部通过！');
} finally {
  db.prepare('DELETE FROM pending_entries WHERE user_id = ?').run(testUserId);
  db.prepare('DELETE FROM user_qq_bindings WHERE user_id = ?').run(testUserId);
  db.prepare('DELETE FROM users WHERE id = ?').run(testUserId);
}
