import Fastify from 'fastify';
import assert from 'node:assert';
import { db, initDatabase } from '../src/db.js';
import inboxRoutes from '../src/routes/inbox.js';

initDatabase();

const rand = Math.floor(Math.random() * 1000000);
const testUsername = `test_del_user_${rand}`;
const otherUsername = `test_del_other_${rand}`;
const testQqId = `777${rand}`;
const otherQqId = `666${rand}`;
const unboundQqId = `555${rand}`;
const now = Math.floor(Date.now() / 1000);
const d = new Date();
const today = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;

const userRes = db.prepare('INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)').run(
  testUsername, 'hash', now
);
const testUserId = userRes.lastInsertRowid;

const otherUserRes = db.prepare('INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)').run(
  otherUsername, 'hash', now
);
const otherUserId = otherUserRes.lastInsertRowid;

db.prepare('INSERT INTO user_qq_bindings (qq_id, user_id, bound_at) VALUES (?, ?, ?)').run(testQqId, testUserId, now);
db.prepare('INSERT INTO user_qq_bindings (qq_id, user_id, bound_at) VALUES (?, ?, ?)').run(otherQqId, otherUserId, now);

const app = Fastify();
await app.register(inboxRoutes);

async function pushMeal(qqId, slot, content, calories, date = today) {
  const res = await app.inject({
    method: 'POST',
    url: '/internal/inbox/push',
    payload: { qqId, date, kind: 'meal', slot, content, calories },
  });
  const body = JSON.parse(res.body);
  assert.strictEqual(res.statusCode, 200);
  assert.strictEqual(body.success, true);
  return body.id;
}

try {
  // 1. 未绑定 QQ 返回 404 UNBOUND_QQ
  const unboundList = await app.inject({ method: 'GET', url: `/internal/inbox/list?qqId=${unboundQqId}` });
  assert.strictEqual(unboundList.statusCode, 404);
  assert.strictEqual(JSON.parse(unboundList.body).error.code, 'UNBOUND_QQ');

  // 2. 写入 3 条待同步记录 + 1 条已消费记录 + 1 条其他用户的记录
  const id1 = await pushMeal(testQqId, 'breakfast', '【燕麦牛奶】\n燕麦50g', 320);
  const id2 = await pushMeal(testQqId, 'dinner', '【鸡胸肉沙拉】\n误录到晚餐', 450);
  const id3 = await pushMeal(testQqId, 'snack', '【拿铁】\n无糖冰拿铁', 120);
  const idConsumed = await pushMeal(testQqId, 'lunch', '【已同步午餐】\n牛肉面', 580);
  db.prepare('UPDATE pending_entries SET is_consumed = 1 WHERE id = ?').run(idConsumed);
  const otherId = await pushMeal(otherQqId, 'dinner', '【别人晚餐】\n不应该被删除', 600);

  // 3. list 只返回本人未消费记录，并返回 consumedCount=1
  const listRes1 = await app.inject({ method: 'GET', url: `/internal/inbox/list?qqId=${testQqId}&date=${today}` });
  assert.strictEqual(listRes1.statusCode, 200);
  const listBody1 = JSON.parse(listRes1.body);
  assert.strictEqual(listBody1.success, true);
  assert.strictEqual(listBody1.consumedCount, 1);
  assert.strictEqual(listBody1.entries.length, 3);
  assert.deepStrictEqual(listBody1.entries.map((e) => e.id), [id1, id2, id3]);
  assert.deepStrictEqual(listBody1.entries.map((e) => e.index), [1, 2, 3]);
  assert.strictEqual(listBody1.entries[1].title, '鸡胸肉沙拉');

  // 4. 越权删除其他用户记录返回 404
  const crossDel = await app.inject({
    method: 'POST',
    url: '/internal/inbox/delete',
    payload: { qqId: testQqId, id: otherId },
  });
  assert.strictEqual(crossDel.statusCode, 404);

  // 5. 删除已消费记录返回 409 ALREADY_CONSUMED
  const consumedDel = await app.inject({
    method: 'POST',
    url: '/internal/inbox/delete',
    payload: { qqId: testQqId, id: idConsumed },
  });
  assert.strictEqual(consumedDel.statusCode, 409);
  assert.strictEqual(JSON.parse(consumedDel.body).error.code, 'ALREADY_CONSUMED');

  // 6. 按 id 删除误录到晚餐的条目
  const delById = await app.inject({
    method: 'POST',
    url: '/internal/inbox/delete',
    payload: { qqId: testQqId, id: id2 },
  });
  assert.strictEqual(delById.statusCode, 200);
  const delByIdBody = JSON.parse(delById.body);
  assert.strictEqual(delByIdBody.success, true);
  assert.strictEqual(delByIdBody.deleted.id, id2);
  assert.strictEqual(delByIdBody.deleted.slot, 'dinner');
  assert.strictEqual(delByIdBody.remainingCount, 2);

  // 7. 按 latest 删除最新一条（id3）
  const delLatest = await app.inject({
    method: 'POST',
    url: '/internal/inbox/delete',
    payload: { qqId: testQqId, date: today, latest: true },
  });
  assert.strictEqual(delLatest.statusCode, 200);
  const delLatestBody = JSON.parse(delLatest.body);
  assert.strictEqual(delLatestBody.deleted.id, id3);
  assert.strictEqual(delLatestBody.remainingCount, 1);

  // 8. 按 index=1 删除最后剩余的一条（id1）
  const delIndex = await app.inject({
    method: 'POST',
    url: '/internal/inbox/delete',
    payload: { qqId: testQqId, date: today, index: 1 },
  });
  assert.strictEqual(delIndex.statusCode, 200);
  const delIndexBody = JSON.parse(delIndex.body);
  assert.strictEqual(delIndexBody.deleted.id, id1);
  assert.strictEqual(delIndexBody.remainingCount, 0);

  // 9. 再查 list 应为空但 consumedCount 仍为 1，他人记录不受影响
  const listRes2 = await app.inject({ method: 'GET', url: `/internal/inbox/list?qqId=${testQqId}&date=${today}` });
  const listBody2 = JSON.parse(listRes2.body);
  assert.strictEqual(listBody2.entries.length, 0);
  assert.strictEqual(listBody2.consumedCount, 1);

  const otherStillExists = db.prepare('SELECT id FROM pending_entries WHERE id = ?').get(otherId);
  assert.ok(otherStillExists, '其他用户的记录不应被影响');

  console.log('🎉 云端收件箱列表与删除接口集成测试全部通过！');
} finally {
  db.prepare('DELETE FROM pending_entries WHERE user_id IN (?, ?)').run(testUserId, otherUserId);
  db.prepare('DELETE FROM user_qq_bindings WHERE user_id IN (?, ?)').run(testUserId, otherUserId);
  db.prepare('DELETE FROM users WHERE id IN (?, ?)').run(testUserId, otherUserId);
}
