export default async function updateRoutes(fastify, options) {
  // 提供最新版本信息查询 (作为私有仓库或国内网络不佳时的更新中继)
  fastify.get('/api/v1/app/latest', async (request, reply) => {
    return {
      version: '1.6.1',
      title: '知轻 v1.6.1 - QQ 机器人运动消耗导入与云端双通道同步',
      notes: '1. QQ 机器人支持运动消耗导入：新增【导入运动 / 记入运动 / 同步运动】等指令，支持「导入运动 慢跑30分钟」直接估算入库或引用历史估算消息同步，通用【导入知轻】也可自动识别饮食与运动\n2. 运动消耗按「临时练」自动入账：App 拉取云端收件箱时按 kind 分流，运动条目一律新增为临时练并自动计入今日消耗与热量缺口\n3. 服务端与客户端协同加固：pending_entries 新增 kind 字段兼容老数据，补充运动文本拆解解析器与解析后幂等去重保护',
      publishedAt: '2026-12-03',
      apkUrl: 'https://github.com/MrcolorH/plan-maker-manager-flutter/releases/download/v1.6.1/app-arm64-v8a-release.apk',
      apkName: 'app-arm64-v8a-release.apk',
      apkSize: 23863304,
      htmlUrl: 'https://github.com/MrcolorH/plan-maker-manager-flutter/releases/tag/v1.6.1'
    };
  });
}
