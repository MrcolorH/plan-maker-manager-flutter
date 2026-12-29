import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'zhiqing-reset-test-'));
process.env.DB_PATH = path.join(tmpDir, 'test.db');
process.env.JWT_SECRET = 'test-secret-reset-2026';

const { createServer } = await import('../src/server.js');
const { db } = await import('../src/db.js');

const app = await createServer({ logger: false });
await app.listen({ port: 0, host: '127.0.0.1' });
const { port } = app.server.address();
const BASE = `http://127.0.0.1:${port}`;

try {
  // 1. 注册测试账号并绑定 QQ
  const invite = 'TESTRESET1';
  db.prepare('INSERT INTO invite_codes (code, is_used, created_at) VALUES (?, 0, ?)').run(
    invite,
    Math.floor(Date.now() / 1000),
  );

  const regRes = await fetch(`${BASE}/api/v1/auth/register`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', password: 'oldPassword1', inviteCode: invite }),
  });
  assert.equal(regRes.status, 200);
  const regData = await regRes.json();
  const oldToken = regData.token;
  assert.ok(oldToken);

  // 未绑定 QQ 时申请重置码应返回 404
  const unboundRes = await fetch(`${BASE}/internal/account/password-reset-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ qqId: '888888888' }),
  });
  assert.equal(unboundRes.status, 404);
  const unboundData = await unboundRes.json();
  assert.equal(unboundData.error?.code, 'QQ_NOT_BOUND');

  // 绑定 QQ
  const bindCodeRes = await fetch(`${BASE}/api/v1/account/qq-bind-code`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${oldToken}` },
  });
  assert.equal(bindCodeRes.status, 200);
  const bindCodeData = await bindCodeRes.json();

  const bindConfirmRes = await fetch(`${BASE}/internal/account/qq-bind-confirm`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ qqId: '888888888', code: bindCodeData.code }),
  });
  assert.equal(bindConfirmRes.status, 200);

  // 2. 通过已绑定 QQ 申请重置码
  const codeRes = await fetch(`${BASE}/internal/account/password-reset-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ qqId: '888888888' }),
  });
  assert.equal(codeRes.status, 200);
  const codeData = await codeRes.json();
  assert.equal(codeData.success, true);
  assert.equal(codeData.username, 'reset_user');
  assert.match(codeData.code, /^\d{6}$/);

  // DB 中不应以明文存储验证码
  const tokenRow = db.prepare('SELECT code_hash FROM password_reset_tokens WHERE user_id = ?').get(regData.user.id);
  assert.ok(tokenRow);
  assert.notEqual(tokenRow.code_hash, codeData.code);
  assert.equal(tokenRow.code_hash.length, 64);

  // 3. 公网代理头访问内部重置码接口应被拒绝 (403)
  const blockedRes = await fetch(`${BASE}/internal/account/password-reset-code`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'x-forwarded-for': '1.2.3.4',
    },
    body: JSON.stringify({ qqId: '888888888' }),
  });
  assert.equal(blockedRes.status, 403);

  // 4. 错码 5 次后应自动失效
  const wrongCode = codeData.code === '000000' ? '111111' : '000000';
  for (let i = 0; i < 5; i++) {
    const badRes = await fetch(`${BASE}/api/v1/auth/reset-password`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'reset_user', code: wrongCode, newPassword: 'newPassword2' }),
    });
    assert.equal(badRes.status, 400);
  }
  const lockedRow = db.prepare('SELECT * FROM password_reset_tokens WHERE user_id = ?').get(regData.user.id);
  assert.equal(lockedRow, undefined);

  // 5. 重新申请并成功重置
  const codeRes2 = await fetch(`${BASE}/internal/account/password-reset-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ qqId: '888888888' }),
  });
  const codeData2 = await codeRes2.json();

  // 过期测试
  db.prepare('UPDATE password_reset_tokens SET expires_at = ? WHERE user_id = ?').run(
    Math.floor(Date.now() / 1000) - 10,
    regData.user.id,
  );
  const expiredRes = await fetch(`${BASE}/api/v1/auth/reset-password`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', code: codeData2.code, newPassword: 'newPassword2' }),
  });
  assert.equal(expiredRes.status, 400);

  // 再次申请并正常重置
  const codeRes3 = await fetch(`${BASE}/internal/account/password-reset-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ qqId: '888888888' }),
  });
  const codeData3 = await codeRes3.json();

  const resetOkRes = await fetch(`${BASE}/api/v1/auth/reset-password`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', code: codeData3.code, newPassword: 'newPassword2' }),
  });
  assert.equal(resetOkRes.status, 200);
  const resetOkData = await resetOkRes.json();
  assert.equal(resetOkData.success, true);

  // 6. 旧 JWT 应被立即吊销 (401)
  const oldMeRes = await fetch(`${BASE}/api/v1/auth/me`, {
    headers: { Authorization: `Bearer ${oldToken}` },
  });
  assert.equal(oldMeRes.status, 401);

  // 7. 旧密码无法登录，新密码可以登录
  const oldLogin = await fetch(`${BASE}/api/v1/auth/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', password: 'oldPassword1' }),
  });
  assert.equal(oldLogin.status, 401);

  const newLogin = await fetch(`${BASE}/api/v1/auth/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', password: 'newPassword2' }),
  });
  assert.equal(newLogin.status, 200);
  const newLoginData = await newLogin.json();
  const newMeRes = await fetch(`${BASE}/api/v1/auth/me`, {
    headers: { Authorization: `Bearer ${newLoginData.token}` },
  });
  assert.equal(newMeRes.status, 200);

  // 8. 已消费验证码不可重用
  const reuseRes = await fetch(`${BASE}/api/v1/auth/reset-password`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'reset_user', code: codeData3.code, newPassword: 'newPassword3' }),
  });
  assert.equal(reuseRes.status, 400);

  console.log('✅ password-reset.test.js 全部断言通过');
} finally {
  await app.close();
  db.close();
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
