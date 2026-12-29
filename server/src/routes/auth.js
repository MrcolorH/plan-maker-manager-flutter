import crypto from 'node:crypto';
import { db } from '../db.js';
import { hashPassword, comparePassword, generateToken, authenticate } from '../auth.js';

const RESET_CODE_TTL_SEC = 300;
const RESET_MAX_ATTEMPTS = 5;
const RESET_RATE_WINDOW_MS = 5 * 60 * 1000;
const RESET_RATE_MAX_REQ = 10;
const resetAttemptsByUser = new Map();

function hashResetCode(code) {
  return crypto.createHash('sha256').update(String(code)).digest('hex');
}

function checkResetRateLimit(key) {
  const now = Date.now();
  const list = (resetAttemptsByUser.get(key) || []).filter((ts) => now - ts < RESET_RATE_WINDOW_MS);
  if (list.length >= RESET_RATE_MAX_REQ) {
    resetAttemptsByUser.set(key, list);
    return false;
  }
  list.push(now);
  resetAttemptsByUser.set(key, list);
  return true;
}

export default async function authRoutes(fastify, options) {
  // 注册接口 (需有效邀请码)
  fastify.post('/api/v1/auth/register', async (request, reply) => {
    const { username, password, inviteCode } = request.body || {};

    if (!username || !password || !inviteCode) {
      return reply.status(400).send({ error: { code: 'BAD_REQUEST', message: '账号、密码和邀请码均不能为空' } });
    }

    if (username.length < 3 || username.length > 20) {
      return reply.status(400).send({ error: { code: 'INVALID_USERNAME', message: '用户名长度需在 3~20 个字符' } });
    }

    if (password.length < 6) {
      return reply.status(400).send({ error: { code: 'WEAK_PASSWORD', message: '密码长度至少需 6 位' } });
    }

    // 校验邀请码
    const invite = db.prepare('SELECT * FROM invite_codes WHERE code = ? AND is_used = 0').get(inviteCode);
    if (!invite) {
      return reply.status(400).send({ error: { code: 'INVALID_INVITE_CODE', message: '邀请码无效或已被使用' } });
    }

    // 检查用户名冲突
    const existing = db.prepare('SELECT id FROM users WHERE username = ?').get(username);
    if (existing) {
      return reply.status(409).send({ error: { code: 'USER_EXISTS', message: '该用户名已存在' } });
    }

    const passwordHash = await hashPassword(password);
    const now = Math.floor(Date.now() / 1000);

    const transaction = db.transaction(() => {
      const userRes = db.prepare(
        'INSERT INTO users (username, password_hash, created_at) VALUES (?, ?, ?)'
      ).run(username, passwordHash, now);

      const userId = userRes.lastInsertRowid;
      db.prepare('UPDATE invite_codes SET is_used = 1, used_by = ? WHERE code = ?').run(userId, inviteCode);
      return userId;
    });

    const userId = transaction();
    const token = generateToken({ id: userId, username });

    return {
      token,
      user: { id: userId, username }
    };
  });

  // 登录接口
  fastify.post('/api/v1/auth/login', async (request, reply) => {
    const { username, password } = request.body || {};

    if (!username || !password) {
      return reply.status(400).send({ error: { code: 'BAD_REQUEST', message: '用户名和密码不能为空' } });
    }

    const user = db.prepare('SELECT * FROM users WHERE username = ?').get(username);
    if (!user) {
      return reply.status(401).send({ error: { code: 'AUTH_FAILED', message: '用户名或密码错误' } });
    }

    const isMatch = await comparePassword(password, user.password_hash);
    if (!isMatch) {
      return reply.status(401).send({ error: { code: 'AUTH_FAILED', message: '用户名或密码错误' } });
    }

    const token = generateToken(user);
    return {
      token,
      user: { id: user.id, username: user.username }
    };
  });

  // 当前用户信息接口
  fastify.get('/api/v1/auth/me', { preHandler: authenticate }, async (request, reply) => {
    const userId = request.user.id;
    const user = db.prepare('SELECT id, username, created_at FROM users WHERE id = ?').get(userId);
    const qqBinding = db.prepare('SELECT qq_id, bound_at FROM user_qq_bindings WHERE user_id = ?').get(userId);

    return {
      user: {
        ...user,
        boundQq: qqBinding ? qqBinding.qq_id : null,
        boundAt: qqBinding ? qqBinding.bound_at : null
      }
    };
  });

  // 内部接口：创建邀请码 (仅限内网回环调用)
  fastify.post('/internal/invite/create', async (request, reply) => {
    let { code } = request.body || {};
    const now = Math.floor(Date.now() / 1000);

    if (code && typeof code === 'string') {
      code = code.trim().toUpperCase();
      if (code.length < 3 || code.length > 32) {
        return reply.status(400).send({ error: { code: 'INVALID_FORMAT', message: '邀请码长度需在 3~32 个字符之间' } });
      }
    } else {
      const randomSuffix = Math.floor(1000 + Math.random() * 9000);
      code = `ZQ${randomSuffix}`;
    }

    try {
      db.prepare('INSERT INTO invite_codes (code, is_used, created_at) VALUES (?, 0, ?)').run(code, now);
      return {
        success: true,
        code,
        createdAt: now
      };
    } catch (err) {
      if (err.message.includes('UNIQUE constraint failed')) {
        return reply.status(409).send({ error: { code: 'CODE_EXISTS', message: `邀请码 [${code}] 已存在` } });
      }
      return reply.status(500).send({ error: { code: 'SERVER_ERROR', message: err.message } });
    }
  });

  // 内部接口：获取未使用的有效邀请码列表 (仅限内网回环调用)
  fastify.get('/internal/invite/list', async (request, reply) => {
    const available = db.prepare("SELECT code, datetime(created_at, 'unixepoch', 'localtime') as created_time FROM invite_codes WHERE is_used = 0 ORDER BY created_at DESC").all();
    return {
      success: true,
      count: available.length,
      invites: available
    };
  });

  // 内部接口：通过已绑定 QQ 申请密码重置验证码 (仅限内网回环调用)
  fastify.post('/internal/account/password-reset-code', async (request, reply) => {
    const { qqId } = request.body || {};
    const cleanQq = (qqId ?? '').toString().trim();

    if (!cleanQq) {
      return reply.status(400).send({
        error: { code: 'BAD_REQUEST', message: 'QQ 号不能为空' },
      });
    }

    const bound = db.prepare(`
      SELECT u.id, u.username
      FROM user_qq_bindings b
      JOIN users u ON u.id = b.user_id
      WHERE b.qq_id = ?
    `).get(cleanQq);

    if (!bound) {
      return reply.status(404).send({
        error: {
          code: 'QQ_NOT_BOUND',
          message: `当前 QQ (${cleanQq}) 尚未绑定知轻账号，无法通过萌萌重置密码。`,
        },
      });
    }

    const code = crypto.randomInt(100000, 1000000).toString();
    const codeHash = hashResetCode(code);
    const now = Math.floor(Date.now() / 1000);
    const expiresAt = now + RESET_CODE_TTL_SEC;

    db.prepare(`
      INSERT INTO password_reset_tokens (user_id, code_hash, expires_at, attempts, created_at)
      VALUES (?, ?, ?, 0, ?)
      ON CONFLICT(user_id) DO UPDATE SET
        code_hash = excluded.code_hash,
        expires_at = excluded.expires_at,
        attempts = 0,
        created_at = excluded.created_at
    `).run(bound.id, codeHash, expiresAt, now);

    return {
      success: true,
      userId: bound.id,
      username: bound.username,
      code,
      expiresIn: RESET_CODE_TTL_SEC,
    };
  });

  // 忘记密码 / 重置密码接口 (校验萌萌下发的一次性 6 位验证码)
  fastify.post('/api/v1/auth/reset-password', async (request, reply) => {
    const username = (request.body?.username ?? '').toString().trim();
    const code = (request.body?.code ?? '').toString().trim();
    const newPassword = (request.body?.newPassword ?? '').toString();

    if (!username || !code || !newPassword) {
      return reply.status(400).send({
        error: { code: 'BAD_REQUEST', message: '用户名、验证码和新密码均不能为空' },
      });
    }

    if (!/^\d{6}$/.test(code)) {
      return reply.status(400).send({
        error: { code: 'INVALID_RESET_CODE', message: '验证码必须为 6 位数字' },
      });
    }

    if (newPassword.length < 6) {
      return reply.status(400).send({
        error: { code: 'WEAK_PASSWORD', message: '新密码长度至少需 6 位' },
      });
    }

    if (!checkResetRateLimit(username.toLowerCase())) {
      return reply.status(429).send({
        error: { code: 'RATE_LIMITED', message: '操作过于频繁，请 5 分钟后再试' },
      });
    }

    const user = db.prepare('SELECT id, username FROM users WHERE username = ?').get(username);
    if (!user) {
      return reply.status(400).send({
        error: { code: 'INVALID_RESET_CODE', message: '用户名或验证码无效或已过期' },
      });
    }

    const now = Math.floor(Date.now() / 1000);
    const tokenRow = db.prepare('SELECT * FROM password_reset_tokens WHERE user_id = ?').get(user.id);
    if (!tokenRow || tokenRow.expires_at <= now) {
      if (tokenRow) {
        db.prepare('DELETE FROM password_reset_tokens WHERE user_id = ?').run(user.id);
      }
      return reply.status(400).send({
        error: { code: 'INVALID_RESET_CODE', message: '用户名或验证码无效或已过期' },
      });
    }

    const actualBuf = Buffer.from(hashResetCode(code), 'hex');
    const expectedBuf = Buffer.from(tokenRow.code_hash, 'hex');
    const isMatch = actualBuf.length === expectedBuf.length && crypto.timingSafeEqual(actualBuf, expectedBuf);

    if (!isMatch) {
      const nextAttempts = (tokenRow.attempts || 0) + 1;
      if (nextAttempts >= RESET_MAX_ATTEMPTS) {
        db.prepare('DELETE FROM password_reset_tokens WHERE user_id = ?').run(user.id);
        return reply.status(400).send({
          error: { code: 'INVALID_RESET_CODE', message: '验证码错误次数过多已失效，请重新向萌萌获取' },
        });
      }
      db.prepare('UPDATE password_reset_tokens SET attempts = ? WHERE user_id = ?').run(nextAttempts, user.id);
      return reply.status(400).send({
        error: { code: 'INVALID_RESET_CODE', message: '用户名或验证码无效或已过期' },
      });
    }

    const newHash = await hashPassword(newPassword);
    db.transaction(() => {
      db.prepare('UPDATE users SET password_hash = ?, token_version = COALESCE(token_version, 0) + 1 WHERE id = ?').run(
        newHash,
        user.id,
      );
      db.prepare('DELETE FROM password_reset_tokens WHERE user_id = ?').run(user.id);
    })();

    resetAttemptsByUser.delete(username.toLowerCase());

    return {
      success: true,
      username: user.username,
      message: '密码重置成功，请使用新密码登录',
    };
  });
}
