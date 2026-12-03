import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const serverPath = path.resolve(__dirname, '../src/server.js');
const tmpDb = path.join(os.tmpdir(), `zhiqing_pr_test_${Date.now()}.db`);

const PORT = 3098;
const BASE = `http://127.0.0.1:${PORT}`;

const serverProcess = spawn('node', [serverPath], {
  env: { ...process.env, PORT: String(PORT), DB_PATH: tmpDb, LOG_LEVEL: 'silent' },
  stdio: 'inherit',
});

async function waitForHealth() {
  for (let i = 0; i < 20; i++) {
    try {
      const r = await fetch(`${BASE}/health`);
      if (r.ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error('Server failed to start');
}

async function run() {
  try {
    await waitForHealth();
    process.env.DB_PATH = tmpDb;
    const { db, initDatabase } = await import('../src/db.js');
    initDatabase();

    const invite = `PR_${Date.now()}`;
    db.prepare('INSERT INTO invite_codes (code, created_at) VALUES (?, ?)').run(
      invite,
      Math.floor(Date.now() / 1000)
    );

    // 1. 注册用户
    const reg = await fetch(`${BASE}/api/v1/auth/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: `u_${Date.now()}`, password: 'password123', inviteCode: invite }),
    }).then((r) => r.json());
    assert.ok(reg.token, 'register should return token');
    const authHeaders = {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${reg.token}`,
    };

    // 2. 初始状态：无主设备、无快照
    const st0 = await fetch(`${BASE}/api/v1/sync/status`, { headers: authHeaders }).then((r) => r.json());
    assert.equal(st0.primaryDeviceId, null);
    assert.equal(st0.hasSnapshot, false);
    assert.equal(st0.snapshotVersion, 0);

    // 3. 设备 A 声明为主设备
    const devA = 'dev-a-uuid';
    const devB = 'dev-b-uuid';
    const claimA = await fetch(`${BASE}/api/v1/sync/claim-primary`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ deviceId: devA, deviceName: 'Xiaomi 14' }),
    }).then((r) => r.json());
    assert.equal(claimA.success, true);
    assert.equal(claimA.primaryDeviceId, devA);
    assert.equal(claimA.primaryEpoch, 1);

    // 4. 设备 A 上传快照 v1
    const up1 = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({
        deviceId: devA,
        deviceName: 'Xiaomi 14',
        payload: { data: { dayEntries: { '2026-12-03': [{ id: '1', content: '米饭' }] } } },
      }),
    }).then((r) => r.json());
    assert.equal(up1.version, 1);

    // 5. 设备 B（非主设备）尝试上传快照 -> 409 PRIMARY_CHANGED
    const upB = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({
        deviceId: devB,
        deviceName: 'iPad Air',
        payload: { data: {} },
      }),
    });
    assert.equal(upB.status, 409);
    const upBErr = await upB.json();
    assert.equal(upBErr.error.code, 'PRIMARY_CHANGED');

    // 6. 设备 A 用过期 baseVersion 上传 -> 409 VERSION_CONFLICT
    const upStale = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({
        deviceId: devA,
        deviceName: 'Xiaomi 14',
        baseVersion: 0,
        payload: { data: {} },
      }),
    });
    assert.equal(upStale.status, 409);
    const upStaleErr = await upStale.json();
    assert.equal(upStaleErr.error.code, 'VERSION_CONFLICT');

    // 7. 设备 A 连续两次自动同步上传 -> 30分钟内只归档 1 次历史
    const up2 = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({
        deviceId: devA,
        deviceName: 'Xiaomi 14',
        baseVersion: 1,
        isAutoSync: true,
        payload: { data: { v: 2 } },
      }),
    }).then((r) => r.json());
    assert.equal(up2.version, 2);

    const up3 = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({
        deviceId: devA,
        deviceName: 'Xiaomi 14',
        baseVersion: 2,
        isAutoSync: true,
        payload: { data: { v: 3 } },
      }),
    }).then((r) => r.json());
    assert.equal(up3.version, 3);

    const hist = await fetch(`${BASE}/api/v1/sync/history`, { headers: authHeaders }).then((r) => r.json());
    assert.equal(hist.history.length, 1, 'auto sync within 30min should throttle history archive');

    // 8. QQ 收件箱：从设备 B 尝试 ack -> 409；主设备 A ack -> 200
    const entryId = 'inbox-test-1';
    db.prepare(`
      INSERT INTO pending_entries (id, user_id, date, slot, content, calories, created_at, is_consumed)
      VALUES (?, ?, '2026-12-03', 'lunch', '鸡胸肉', 300, ?, 0)
    `).run(entryId, reg.user.id, Math.floor(Date.now() / 1000));

    const ackB = await fetch(`${BASE}/api/v1/inbox/ack`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ ids: [entryId], deviceId: devB }),
    });
    assert.equal(ackB.status, 409);

    const ackA = await fetch(`${BASE}/api/v1/inbox/ack`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ ids: [entryId], deviceId: devA }),
    }).then((r) => r.json());
    assert.equal(ackA.success, true);
    assert.equal(ackA.consumedCount, 1);

    // 9. 设备 B 抢主：用错误 expectedVersion -> 409；用正确 expectedVersion=3 -> 200
    const claimBWrong = await fetch(`${BASE}/api/v1/sync/claim-primary`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ deviceId: devB, deviceName: 'iPad Air', expectedVersion: 1 }),
    });
    assert.equal(claimBWrong.status, 409);

    const claimBOk = await fetch(`${BASE}/api/v1/sync/claim-primary`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ deviceId: devB, deviceName: 'iPad Air', expectedVersion: 3 }),
    }).then((r) => r.json());
    assert.equal(claimBOk.success, true);
    assert.equal(claimBOk.primaryDeviceId, devB);
    assert.equal(claimBOk.primaryEpoch, 2);

    // 10. 原主设备 A 尝试上传 -> 409 PRIMARY_CHANGED
    const upAAfter = await fetch(`${BASE}/api/v1/sync/snapshot`, {
      method: 'PUT',
      headers: authHeaders,
      body: JSON.stringify({ deviceId: devA, baseVersion: 3, payload: { data: {} } }),
    });
    assert.equal(upAAfter.status, 409);
    const upAAfterErr = await upAAfter.json();
    assert.equal(upAAfterErr.error.code, 'PRIMARY_CHANGED');
    assert.equal(upAAfterErr.error.primaryDeviceName, 'iPad Air');

    console.log('🎉 服务端「一主多从」全部集成测试通过！');
  } finally {
    serverProcess.kill();
    for (const f of [tmpDb, `${tmpDb}-wal`, `${tmpDb}-shm`]) {
      try { fs.unlinkSync(f); } catch {}
    }
  }
}

run().catch((err) => {
  console.error('❌ 测试失败:', err);
  process.exit(1);
});
