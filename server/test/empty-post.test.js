import assert from 'node:assert';
import http from 'node:http';
import net from 'node:net';
import { createServer } from '../src/server.js';
import { db } from '../src/db.js';
import { generateToken } from '../src/auth.js';

function sendRawHttp(port, rawRequest) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection({ host: '127.0.0.1', port }, () => {
      socket.write(rawRequest);
    });
    const chunks = [];
    socket.on('data', (d) => chunks.push(d));
    socket.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8');
      const [headerPart, ...bodyParts] = raw.split('\r\n\r\n');
      const statusLine = headerPart.split('\r\n')[0];
      const statusCode = parseInt(statusLine.split(' ')[1], 10);
      resolve({ statusCode, body: bodyParts.join('\r\n\r\n') });
    });
    socket.on('error', reject);
  });
}

function sendHttp(port, { method, path, headers = {}, body = null }) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { host: '127.0.0.1', port, method, path, headers },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          resolve({
            statusCode: res.statusCode,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
      },
    );
    req.on('error', reject);
    if (body !== null) req.write(body);
    req.end();
  });
}

const app = await createServer({ logger: false });
await app.listen({ port: 0, host: '127.0.0.1' });
const port = app.server.address().port;

const rand = Math.floor(Math.random() * 100000);
const testUsername = `test_empty_post_${rand}`;
const userRes = db
  .prepare('INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)')
  .run(testUsername, 'hash', Math.floor(Date.now() / 1000));
const testUserId = userRes.lastInsertRowid;
const token = generateToken({ id: testUserId, username: testUsername });

try {
  // 1. 模拟 Cloudflare 隧道转发：POST 无 Content-Type + Transfer-Encoding: chunked + 空请求体
  const rawChunked =
    `POST /api/v1/account/qq-bind-code HTTP/1.1\r\n` +
    `Host: 127.0.0.1:${port}\r\n` +
    `Authorization: Bearer ${token}\r\n` +
    `Transfer-Encoding: chunked\r\n` +
    `Connection: close\r\n` +
    `\r\n` +
    `0\r\n\r\n`;
  const r1 = await sendRawHttp(port, rawChunked);
  assert.strictEqual(r1.statusCode, 200, `chunked 空体 POST 应返回 200，实际: ${r1.statusCode} ${r1.body}`);
  const j1 = JSON.parse(r1.body);
  assert.match(j1.code, /^\d{6}$/, '应正常生成 6 位配对码');
  console.log('✅ 1. 无 Content-Type + Transfer-Encoding: chunked 空体 POST 通过');

  // 2. Content-Type: application/json + 空请求体
  const r2 = await sendHttp(port, {
    method: 'POST',
    path: '/api/v1/account/qq-bind-code',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': '0',
    },
  });
  assert.strictEqual(r2.statusCode, 200, `application/json 空体应返回 200，实际: ${r2.statusCode} ${r2.body}`);
  console.log('✅ 2. Content-Type: application/json 空体 POST 通过');

  // 3. 常规非空 JSON 请求体仍正常解析
  const r3 = await sendHttp(port, {
    method: 'POST',
    path: '/api/v1/inbox/ack',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ ids: [] }),
  });
  assert.strictEqual(r3.statusCode, 200);
  console.log('✅ 3. 常规 JSON 请求正常解析通过');

  // 4. 非法 JSON 仍返回 400
  const r4 = await sendHttp(port, {
    method: 'POST',
    path: '/api/v1/inbox/ack',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: '{invalid-json',
  });
  assert.strictEqual(r4.statusCode, 400);
  console.log('✅ 4. 非法 JSON 返回 400 通过');

  // 5. 无 Content-Type 且非空请求体，或不支持的 Content-Type 仍返回 415
  const r5 = await sendHttp(port, {
    method: 'POST',
    path: '/api/v1/account/qq-bind-code',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/xml',
    },
    body: '<xml/>',
  });
  assert.strictEqual(r5.statusCode, 415);

  const rawNonEmptyNoCt =
    `POST /api/v1/account/qq-bind-code HTTP/1.1\r\n` +
    `Host: 127.0.0.1:${port}\r\n` +
    `Authorization: Bearer ${token}\r\n` +
    `Transfer-Encoding: chunked\r\n` +
    `Connection: close\r\n` +
    `\r\n` +
    `5\r\nhello\r\n0\r\n\r\n`;
  const r6 = await sendRawHttp(port, rawNonEmptyNoCt);
  assert.strictEqual(r6.statusCode, 415);
  console.log('✅ 5. 不支持的 Content-Type 与无类型非空体仍严格返回 415 通过');

  // 6. 不存在的路由仍返回 404
  const r7 = await sendHttp(port, {
    method: 'POST',
    path: '/api/v1/not-exists',
    headers: { 'Content-Type': 'application/xml' },
    body: '<xml/>',
  });
  assert.strictEqual(r7.statusCode, 404);
  console.log('✅ 6. 不存在路由仍返回 404 通过');

  console.log('🎉 空体 POST 兼容与边界测试全部通过！');
} finally {
  db.prepare('DELETE FROM qq_bind_tokens WHERE user_id = ?').run(testUserId);
  db.prepare('DELETE FROM users WHERE id = ?').run(testUserId);
  await app.close();
}
