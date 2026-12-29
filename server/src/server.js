import 'dotenv/config';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import Fastify from 'fastify';
import cors from '@fastify/cors';
import { initDatabase } from './db.js';
import authRoutes from './routes/auth.js';
import bindingRoutes from './routes/binding.js';
import inboxRoutes from './routes/inbox.js';
import syncRoutes from './routes/sync.js';
import updateRoutes from './routes/update.js';
import summaryRoutes from './routes/summary.js';

/** 创建并配置知轻同步微服务实例 */
export async function createServer({ logger = { level: process.env.LOG_LEVEL || 'info' } } = {}) {
  const fastify = Fastify({ logger });

  // 初始化 SQLite 数据库
  initDatabase();

  // 注册跨域插件
  await fastify.register(cors, {
    origin: true,
    methods: ['GET', 'POST', 'PUT', 'DELETE', 'OPTIONS'],
  });

  // 兼容无请求体/空 JSON 体 POST（例如经 Cloudflare 隧道以 chunked 转发且未带 Content-Type 的请求）
  const defaultJsonParser = fastify.getDefaultJsonParser(
    fastify.initialConfig.onProtoPoisoning,
    fastify.initialConfig.onConstructorPoisoning,
  );

  fastify.addContentTypeParser('application/json', { parseAs: 'string' }, (request, body, done) => {
    if (!body || body.trim() === '') {
      return done(null, {});
    }
    defaultJsonParser(request, body, done);
  });

  fastify.addContentTypeParser('*', { parseAs: 'string' }, (request, body, done) => {
    if (request.is404) {
      return done(null, undefined);
    }
    const contentType = request.headers['content-type'];
    if (!contentType && (!body || body.length === 0)) {
      return done(null, {});
    }
    done(new Fastify.errorCodes.FST_ERR_CTP_INVALID_MEDIA_TYPE(contentType || undefined), undefined);
  });

  // 内部接口安全校验中间件 (严防 /internal/* 内部接口通过公网/Cloudflare/FRP 隧道被直接访问)
  fastify.addHook('onRequest', async (request, reply) => {
    if (request.url.startsWith('/internal/')) {
      // 1. 凡是经由 Cloudflare 或 FRP 代理进来的请求，均携带代理专有头，或 Host 为公网域名，坚决拦截
      const isProxied = Boolean(
        request.headers['x-frp-proxy'] ||
        request.headers['x-forwarded-for'] ||
        request.headers['x-forwarded-proto'] ||
        request.headers['x-real-ip'] ||
        request.headers['cf-connecting-ip'] ||
        request.headers['cf-ray'] ||
        request.headers['cf-visitor']
      );
      const host = (request.headers['host'] || '').toLowerCase();
      const isExternalHost = host.includes('zhiqing.fun') || (!host.includes('127.0.0.1') && !host.includes('localhost'));

      if (isProxied || isExternalHost) {
        return reply.status(403).send({
          error: { code: 'FORBIDDEN', message: '内部敏感接口严禁通过公网访问' },
        });
      }

      // 2. 仅允许本地回环地址发起调用 (127.0.0.1 或 ::1)
      const ip = request.ip;
      const isLocal = ip === '127.0.0.1' || ip === '::1' || ip === 'localhost';
      if (!isLocal) {
        return reply.status(403).send({
          error: { code: 'FORBIDDEN', message: '内部接口仅限本机回环访问' },
        });
      }
    }
  });

  // 健康检查
  fastify.get('/health', async () => {
    return { status: 'ok', service: 'zhiqing-sync-server', timestamp: Math.floor(Date.now() / 1000) };
  });

  // 注册路由
  await fastify.register(authRoutes);
  await fastify.register(bindingRoutes);
  await fastify.register(inboxRoutes);
  await fastify.register(syncRoutes);
  await fastify.register(updateRoutes);
  await fastify.register(summaryRoutes);

  return fastify;
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const fastify = await createServer();
  const PORT = parseInt(process.env.PORT || '3000', 10);
  const HOST = process.env.HOST || '0.0.0.0';

  try {
    await fastify.listen({ port: PORT, host: HOST });
    console.log(`\n=================================================`);
    console.log(`🚀 知轻同步微服务已启动: http://${HOST}:${PORT}`);
    console.log(`📡 健康检查: http://${HOST}:${PORT}/health`);
    console.log(`🔒 内部推送: http://127.0.0.1:${PORT}/internal/inbox/push`);
    console.log(`=================================================\n`);
  } catch (err) {
    fastify.log.error(err);
    process.exit(1);
  }
}
