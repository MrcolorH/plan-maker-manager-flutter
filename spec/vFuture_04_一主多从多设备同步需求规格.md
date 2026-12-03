# 知轻 · 「一主多从」多设备同步需求规格说明书 (PRD)

- **文档版本**：v1.1.0（已确认需求定稿）
- **所属版本**：vFuture_04
- **归档路径**：`spec/vFuture_04_一主多从多设备同步需求规格.md`
- **编写时间**：2026-12-03
- **状态**：**已定稿（待开发实施）**
- **关联前置文档**：
  - `spec/vFuture_02_云端账号服务与收件箱同步需求规格.md`
  - `spec/vFuture_03_云端同步与多端协同现状与使用指南.md`
- **覆盖范围**：知轻 Flutter 客户端（`lib/`）+ 同步微服务（`server/`）

---

## 1. 背景与核心设计原则

### 1.1 问题背景
当前知轻采用“纯本地记录 + 手动全量快照备份/恢复 + QQ 收件箱单次消费”架构，同一账号在多台设备登录时存在两个痛点：
1. **云端导入无法共享**：`pending_entries` 仅使用全局单一 `is_consumed` 标记，A 设备拉取并 `ack` 后，B 设备无法再拉到同一条 QQ 机器人导入记录。
2. **设备间修改无法互通**：App 内手动录入/打卡只存本地，不自动上传；手动恢复又是整包覆盖，多端同时写极易丢失数据。

### 1.2 核心设计原则（一主多从 · Single-Writer Multi-Reader）
1. **单主设备可写，从设备只读**：同一账号在同一时刻只允许 **1 台主设备（Primary）** 向云端写入快照并正式核销 QQ 收件箱；其他登录同一账号的设备均为 **只读从设备（Replica）**，只能刷新查看。
2. **新设备默认从设备、先拉云端再说**：账号已有主设备时，新设备登录**一律默认成为只读从设备并直接拉取云端最新快照覆盖本地**；用户需在同步页主动点击“切换本机为主设备”才可转正，彻底杜绝空设备或引导模板冲掉老数据。
3. **QQ 收件箱双端可见**：只有主设备有权限 `ack` 消费 `pending_entries`；从设备刷新时可通过“云端最新快照 + 未消费收件箱叠加预览”看到刚在 QQ 导入的新记录。
4. **本地离线优先不变**：未登录状态下的单机使用体验保持 100% 不变；本机主题壁纸与 AI API Key 始终仅存本机，不上云也不被覆盖。

---

## 2. 设备角色与状态流转

### 2.1 三种本地同步状态

| 状态 | 英文标识 | 触发条件 | 读写权限 | 自动同步行为 |
|---|---|---|---|---|
| **单机模式** | `offline` | 未登录云端账号 | 本地全量可写 | 仅执行本地 `AutoBackupService`，不访问云端 |
| **主设备模式** | `primary` | 已登录且 `localDeviceId == server.primaryDeviceId` | 本地全量可写 | 变更防抖 10s / 退后台自动上传快照；启动/切前台/下拉刷新消化并 `ack` QQ 收件箱 |
| **只读从设备模式** | `replica` | 已登录且 `localDeviceId != server.primaryDeviceId` | 仅浏览，拦截数据修改 | 启动/切前台/下拉刷新拉取最新快照覆盖本地，并拉取未消费 QQ 收件箱叠加预览（不 `ack`） |

### 2.2 设备角色状态机

```mermaid
stateDiagram-v2
    [*] --> Offline["未登录 (单机模式)"]
    Offline --> Primary["主设备 (Primary · 可写)"] : 登录/注册且云端无主设备
    Offline --> Replica["只读从设备 (Replica · 只读)"] : 登录且账号已有其他主设备
    Replica --> Primary : 用户主动点击"切换本机为主设备"且对齐成功
    Primary --> Replica : 另一台设备抢占主设备后，本机下次联网收到 409 降级
    Primary --> Offline : 退出登录
    Replica --> Offline : 退出登录
```

---

## 3. 核心交互流程详述

### 3.1 场景一：首次引导直达登录 & 新设备登录初始化

#### 3.1.1 首次启动引导页直达入口（`OnboardingPage`）
- 在 `lib/pages/onboarding/onboarding_page.dart` 第 1 步欢迎页（`_welcomeStep()`）中增加直达入口按钮：**「已有云端账号？直接登录同步」**。
- 用户点击后直接跳入 `CloudSyncPage` 完成登录与数据对齐；登录并拉取云端数据成功后，自动执行 `OnboardingProvider.finishOnboarding()` 结束引导直接进入首页，无需再填一遍身高体重与计划。

#### 3.1.2 登录后角色初始化与数据对齐规则
为防止新设备（本地为空或仅含引导模板）登录后自动上传冲掉云端数据，登录成功后必须先探测 `GET /api/v1/sync/status` 完成初始化：

1. **分支 A：云端尚无 `primary_device_id`（首次注册新账号，或老用户升级后首台登录）**
   - 自动向服务端登记本机为主设备（`claim-primary`）。
   - **若云端无快照**：若本机已有本地打卡/计划数据（`hasBackupContent == true`），立即自动上传首版快照 `v1`；否则保持空库并标记 `initialAligned = true`。
   - **若云端已有老备份快照（老用户以前手动备份过）**：
     - 弹出二选一模态框：**「发现云端历史备份」**，展示云端快照时间、设备名与本机已有数据摘要；
     - 选项 ①：`以云端备份为准（覆盖本机数据）` -> 拉取快照覆盖本地（保留本机已有 AI Key），标记 `initialAligned = true`。
     - 选项 ②：`以本机当前数据为准（覆盖云端）` -> 立即上传本机快照成为新基准，标记 `initialAligned = true`。
2. **分支 B：云端已有其他主设备（如已有 `Xiaomi 14`）**
   - **默认角色**：直接将本机设为**只读从设备（Replica）**，绝不自动抢占主设备。
   - **数据对齐**：自动从云端拉取最新快照**直接覆盖本机**（同时自动继承保留本机已配置的 AI Key 与本机主题）。
   - **轻量提示**：对齐完成后弹出提示：“已同步主设备【Xiaomi 14】的最新数据，当前为只读从设备；如需在本机记录，可在云端同步页切换为主设备”。

### 3.2 场景二：「切换本机为主设备」完整交互（核心流程）

* **触发入口**：
  1. `设置 -> 云端同步与 QQ 绑定`（`CloudSyncPage`）顶部的「本机设备角色卡片」内按钮 **「切换本机为主设备」**；
  2. 只读模式下，点击顶部只读状态横幅条或只读拦截提示中的 `[去切换]` 跳转至 `CloudSyncPage`。

```mermaid
sequenceDiagram
    actor User as 用户 (从设备 B)
    participant AppB as 客户端 B (只读)
    participant Server as 同步服务端
    participant AppA as 原主设备 A

    User->>AppB: 点击「切换本机为主设备」
    AppB->>Server: GET /api/v1/sync/status
    alt 断网或请求失败
        Server-->>AppB: 网络异常
        AppB-->>User: 阻断切换，提示“请联网对齐最新数据后再切换”
    else 获取成功 (latestVersion=42, primary="Xiaomi 14")
        Server-->>AppB: 返回最新版本号与原主设备信息
        AppB-->>User: 弹出二次确认窗 (展示原主设备名与最新时间)
        User->>AppB: 点击「同步并设为主设备」
        AppB->>Server: GET /api/v1/sync/snapshot (若本地版本 < 42)
        Server-->>AppB: 返回全量快照 v42
        AppB->>AppB: 覆盖写入本地状态 (保留本机 AI Key)
        AppB->>Server: POST /api/v1/sync/claim-primary (deviceId, expectedVersion=42)
        alt 中途版本已被 A 更新 (expectedVersion != 42)
            Server-->>AppB: 409 VERSION_CONFLICT
            AppB-->>User: 提示“原主设备刚产生新同步，请重试”
        else 接管成功
            Server-->>AppB: 200 OK (primary_device_id=B, primary_epoch+1)
            AppB->>AppB: 解锁编辑权限 + 消化待入库 QQ 收件箱
            AppB-->>User: Toast「已同步最新数据，本机已设为主设备」
        end
    end

    Note over AppA,Server: 原主设备 A 下次切前台或自动上传时
    AppA->>Server: PUT /api/v1/sync/snapshot 或 GET /sync/status
    Server-->>AppA: 409 PRIMARY_CHANGED (当前主设备已变更为 B)
    AppA->>Server: GET /api/v1/sync/snapshot
    Server-->>AppA: 静默拉取最新快照覆盖 A 并转为只读
```

* **交互细节要求**：
  * **断网禁切**：无网络时禁止切换为主设备，防止离线从设备直接抢权产生脑裂。
  * **先对齐再抢主**：客户端必须先成功拉取云端最新快照落地本地，再调用 `claim-primary`。若拉取快照失败，绝不发起 `claim-primary`。
  * **原主设备名称可读**：首次登录/切换时自动采集设备型号（如 `Xiaomi 14`、`iPad Air`）作为默认 `deviceName`，并在 `CloudSyncPage` 允许用户自定义备注名（如“主力手机”“家里平板”）。

### 3.3 场景三：原主设备被接管后的降级策略

当设备 B 切换为主设备后，原主设备 A 下一次联网（启动、切回前台、拉收件箱或尝试自动上传收到 `409 PRIMARY_CHANGED`）时：

- **统一采用静默降级覆盖策略**（保持极简无弹窗冲突体验）：
  1. 原主设备 A 立即停止自动上传并转为 **只读从设备（`replica`）**；
  2. 自动拉取云端最新快照**静默覆盖本地数据**（离线未传记录直接舍弃，不弹复杂对比冲突窗）；
  3. 顶部弹出温和 Toast 提示：`主设备已切换为【iPad Air】，本机已转为只读并同步最新数据`。

### 3.4 场景四：从设备（只读模式）UI 表现与权限隔离矩阵

从设备进入只读模式时，**保留全部页面结构与展示信息**，仅拦截会改写共享业务数据的人工操作：

1. **全局只读顶部条**
   - 在 `TodayPage`、`PlanPage`、`StatsPage`、`SettingsPage` 的内容区顶部展示紧凑轻横幅（淡橙底 `#FAF1E7` + 柔橙字 `#DB9558`，高度约 40~44dp，不遮挡底部导航）：
     - 文案：`👁 只读浏览 · 同步自 Xiaomi 14 · 刚刚`
     - 右侧轻量操作：`↻ 刷新`（点击立即同步云端） / 点击横幅跳转至 `CloudSyncPage`。

2. **UI 按钮弱化与拦截原则**
   - 保留原有按钮布局不删除控件（避免用户疑惑“按钮去哪了”），将写入类交互置为弱化态并附带 🔒 图标；
   - 用户点击任意被锁定操作时，弹出统一轻提示（SnackBar / 底部轻提示）：**「当前为只读设备，请在主设备操作」**，附带 `[去切换]` 快捷按钮直达 `CloudSyncPage`。
   - **跨天自动投影特例**：`TodayPage` 打开跨天时，允许本地运行 `RecordProvider.syncDayEntries(today, plan)` 根据本地同步下来的计划模板在内存中投影当天餐食骨架以保证正常浏览（不触发云端上传；等主设备上线上传快照后下次刷新自动覆盖对齐）。

3. **逐页权限控制清单**

| 页面 / 模块 | 现有文件 | 只读模式行为 | 拦截交互表现 |
|---|---|---|---|
| **今日页** (`TodayPage`) | `lib/pages/today/today_page.dart` | 打卡勾选、编辑餐食/运动、删除加餐、`+ 今日加餐`、`拍成分表换算`、`+ 今日运动`、`今日校验`写入均禁用 | 按钮弱化并带 🔒 图标；点击弹统一只读提示 + `[去切换]`。**允许**下拉刷新、点开卡片看拆解详情 |
| **计划页** (`PlanPage`) | `lib/pages/plan/plan_page.dart` | 禁用导入计划、编辑计划项、长按多选删除 | 导入/编辑/删除按钮弱化带 🔒，点击弹统一只读提示。**允许**切换餐食/运动分栏与查看明细 |
| **统计页** (`StatsPage`) | `lib/pages/stats/stats_page.dart` | 禁用历史日期补录与体重修改 | 打卡天数、本周缺口图、月历、14 天趋势、周报海报 **100% 正常查看**；补录/改体重入口点击提示只读 |
| **设置页** (`SettingsPage`) | `lib/pages/settings/settings_page.dart` | **禁止共享数据写入**：热量设置(TDEE)、体重记录、导入本地备份覆盖、清空全部数据 | **允许本机独立操作**：主题与壁纸、AI 服务 Key 配置、本地备份导出、云端同步与 QQ 绑定、使用指引、检查更新 |

### 3.5 场景五：QQ 机器人云端导入与多端刷新协同

解决“QQ 端导入一条记录，主从设备都能刷出来，且主设备接管后不重复不丢失”：

1. **QQ 机器人推送**：保持不变，写入服务端 `pending_entries`（`is_consumed = 0`）。
2. **主设备刷新 / 唤醒**：
   - 调用 `GET /api/v1/inbox/pending` 拉取未消费条目；
   - 执行 `RecordProvider.importExternalMealEntry()` 正式入库并与当日计划核销；
   - 调用 `POST /api/v1/inbox/ack` 标记为 `is_consumed = 1`；
   - 紧接着（防抖 2~3 秒）触发一次自动快照上传，把刚核销入库的结果同步进云端全量快照。
3. **从设备刷新 / 唤醒**：
   - 第一步：若云端 `snapshotVersion > localSyncedVersion`，先执行 `fetchSnapshot()` 覆盖本地基准数据；
   - 第二步：调用 `GET /api/v1/inbox/pending` 拉取主设备尚未 `ack` 的最新 QQ 条目，调用本地 `importExternalMealEntry()` 做**本地临时叠加渲染**（卡片旁可打标 `QQ新到 · 待主设备同步`）；
   - **关键约束**：从设备**绝不调用 `/api/v1/inbox/ack`**！
   - 效果：哪怕主设备一整天没打开 App，从设备只要下拉刷新，也能立刻刷出刚刚在 QQ 机器人发的午餐记录；等主设备后来上线拉取并上传新快照后，从设备下次再拉新快照覆盖，数据无缝衔接、绝不重复。

### 3.6 场景六：退出登录交互与本地数据处理

在 `CloudSyncPage` 点击「退出登录」时，区分当前设备角色：
1. **主设备退出登录**：
   - 若本机有尚未上传的脏数据（`dirty == true`），先尝试静默上传一次最新快照到云端（断网也不阻塞退出）；
   - 清空本机登录态与同步角色标记，**保留本地全部业务数据**，无缝退回单机离线模式继续使用。
2. **从设备退出登录**：
   - 弹出二选一确认窗：**「退出后如何处理本机同步的数据？」**
   - 选项 ①：`保留数据并转为单机模式` -> 保留当前查看的所有记录并解除只读锁定，可离线继续使用；
   - 选项 ②：`清空云端同步数据` -> 重置本地计划与打卡记录（**保留本机主题壁纸与 AI API Key**），方便安全换号登录。

---

## 4. 服务端改造设计 (`server/`)

### 4.1 数据库表结构调整 (`server/src/db.js`)

1. **`users` 表扩展主设备字段**：
   ```sql
   ALTER TABLE users ADD COLUMN primary_device_id TEXT;
   ALTER TABLE users ADD COLUMN primary_device_name TEXT;
   ALTER TABLE users ADD COLUMN primary_epoch INTEGER DEFAULT 0;
   ALTER TABLE users ADD COLUMN primary_claimed_at INTEGER;
   ```
   *(注：迁移脚本需幂等检查列是否存在；对存量老用户首次上线为 `NULL`，在首次设备同步或 `claim-primary` 时初始化。)*

2. **`sync_snapshots` 表扩展版本字段**：
   ```sql
   ALTER TABLE sync_snapshots ADD COLUMN device_id TEXT;
   ALTER TABLE sync_snapshots ADD COLUMN version INTEGER NOT NULL DEFAULT 1;
   ```

### 4.2 新增与改造接口 (`server/src/routes/sync.js` & `inbox.js`)

| 接口 | 方法 | 说明 | 请求 / 响应关键字段 |
|---|---|---|---|
| `/api/v1/sync/status` | `GET` | **新增**：轻量级同步元信息探测（不传大 payload） | 返回：`primaryDeviceId`, `primaryDeviceName`, `primaryEpoch`, `snapshotVersion`, `serverUpdatedAt`, `hasSnapshot`, `pendingInboxCount` |
| `/api/v1/sync/claim-primary` | `POST` | **新增**：抢占/切换为主设备 | 入参：`deviceId`, `deviceName`, `expectedVersion`（可选，有快照时必传校验）<br/>校验：若 `expectedVersion != currentVersion` 返回 `409 VERSION_CONFLICT`；否则更新 `primary_device_id`、`primary_epoch = primary_epoch + 1`，返回最新状态 |
| `/api/v1/sync/snapshot` | `PUT` | **改造**：主设备写入校验与乐观锁 | 入参新增：`deviceId`, `baseVersion`, `isAutoSync`。<br/>校验：<br/>1. 若 `users.primary_device_id != deviceId` -> 返回 `409 PRIMARY_CHANGED`（附带当前 `primaryDeviceName`）；<br/>2. 若存在快照且 `baseVersion != currentVersion` -> 返回 `409 VERSION_CONFLICT`；<br/>3. 写入成功 `version = currentVersion + 1` 并返回 `newVersion`；<br/>4. 归档优化：若 `isAutoSync == true` 且距离上一次 `sync_snapshot_history` 归档不足 30 分钟，不新增归档（避免频繁自动上传把 10 个防误删回滚位冲掉），手动备份或跨 30 分钟仍正常归档 |
| `/api/v1/sync/snapshot` | `GET` | **改造**：返回体补充版本与主设备信息 | 补充返回：`version`, `primaryDeviceId`, `primaryDeviceName`, `primaryEpoch` |
| `/api/v1/inbox/ack` | `POST` | **改造**：仅允许主设备正式消费 | 入参新增：`deviceId`。若 `users.primary_device_id` 已设置且 `!= deviceId`，服务端拒绝修改 `is_consumed` 并返回 `403/409`（从设备本身也不应调用该接口） |

---

## 5. Flutter 客户端改造设计 (`lib/`)

### 5.1 新增本机同步状态与持久化字段 (`SyncService`)
在 `lib/services/sync_service.dart` 中新增持久化键值：
- `cloud_sync_device_id`：首次初始化生成 UUIDv4，卸载重装才重置。
- `cloud_sync_device_name`：默认读取设备型号，支持在同步页修改。
- `cloud_sync_is_primary`（`bool`）：本机当前认知的角色（与云端 `primaryDeviceId` 实时校验）。
- `cloud_sync_local_version`（`int`）：本机最近一次与云端对齐的快照版本号。
- `cloud_sync_initial_aligned`（`bool`）：本次登录会话是否已完成首次云端对齐（未对齐前禁止自动上传）。
- `cloud_sync_dirty`（`bool`）：主设备本地自上次上传后是否发生过未同步改动。

暴露 `ChangeNotifier`（或 `ValueNotifier<SyncRoleState>`）供 UI（`TodayPage`、`PlanPage`、`SettingsPage`、`CloudSyncPage`）响应式监听角色变化，一旦降级为只读，UI 立即响应刷新。

### 5.2 主设备自动云同步器（CloudAutoSync）
参考 `lib/services/auto_backup_service.dart` 的监听模式，新增或扩展云端自动上传调度逻辑：
1. **监听数据源**：`PlanProvider`、`RecordProvider`、`OnboardingProvider`、`SettingsProvider`（排除纯外观/主题和仅本地 AI Key 变化）。
2. **门禁检查**：仅当 `isLoggedIn && isPrimary && initialAligned && hasBackupContent(data)` 全部满足时才进入防抖队列。
3. **触发时机**：
   - 数据改动后防抖 **10 秒**，且内容哈希/JSON 与上次成功上传相比确有变化；
   - App 退后台（`AppLifecycleState.paused`）时若有未上传脏数据立即触发一次；
   - 主设备消化 QQ 收件箱并 `ack` 后主动触发一次。
4. **错误处理**：
   - 断网/530 隧道离线：静默保留 `dirty = true`，不弹窗打扰打卡，下次变更或恢复前台继续重试；
   - 收到 `409 PRIMARY_CHANGED`：触发 [3.3 降级策略]。

### 5.3 从设备自动拉取与写拦截
1. **自动拉取时机**：
   - App 启动首帧后（`main.dart`）；
   - App 切回前台（`AppLifecycleState.resumed`）；
   - `TodayPage` 下拉刷新；
   - `CloudSyncPage` 点击“刷新云端数据”。
2. **拉取逻辑（`syncAsReplica()`）**：
   - 先调 `GET /api/v1/sync/status`；
   - 若服务端 `primaryDeviceId == localDeviceId`，自动切回主设备模式；
   - 若 `server.snapshotVersion > localVersion`（或本地从未对齐），调用 `fetchSnapshot()` 全量替换各 Provider（注：复用 `cloud_sync_page.dart` 中的 `replacePlan` / `replaceRecords` / `replaceSettings` 等方法，`SettingsProvider.replaceSettings` 已内置保留本机 API Key 的保护）；
   - 最后拉取 `GET /api/v1/inbox/pending` 叠加展示 QQ 未确认新记录（不调 `ack`）。
3. **写拦截统一助手**：
   - 提供通用方法 `bool guardWritable(BuildContext context, {String? actionName})`，在从设备模式下弹出统一轻提示（带跳转 `CloudSyncPage` 入口），在各个可写 UI 入口前置调用，同时在 `RecordProvider` / `PlanProvider` / `SettingsProvider` 层增加只读防御兜底。

---

## 6. 边界情况与验收测试清单

| 编号 | 测试场景 | 预期结果 |
|---|---|---|
| T1 | 单设备未登录正常使用 | 所有打卡、计划、本地备份功能 100% 与改造前一致，无任何网络报错或只读限制 |
| T2 | 账号首次注册登录 | 自动成为主设备；有本地记录时自动上传首版快照 `v1` |
| T3 | 老用户已有云端备份，新手机登录 | 弹出“发现云端已有备份”，选择覆盖本机后进入主设备；不会空覆盖云端 |
| T4 | 主设备 A 已登录，设备 B 登录同一账号 | B 直接默认成为只读从设备并拉取 A 的最新快照覆盖本地（轻量提示已同步自 A），无法打卡/改计划 |
| T5 | 主设备 A 新增 1 条餐食记录 | 10 秒内（或切后台时）自动上传至云端（版本 `v+1`）；B 下拉刷新后可见该记录 |
| T6 | QQ 机器人导入 1 条午餐，此时 A 未打开，B 先刷新 | B 拉取快照 + 未消费收件箱，立即看到该条午餐（带 `QQ新到` 标记），且服务端 `is_consumed` 仍为 `0` |
| T7 | 接 T6，主设备 A 随后打开 App | A 正式消化该收件箱并 `ack` 为 `1`，随后自动上传新快照；B 下次刷新后平滑对齐，无重复条目 |
| T8 | 在从设备 B 点击「切换本机为主设备」 | 必须先探测并拉取云端最新快照对齐 B，再抢主；断网时提示不可切换 |
| T9 | 接 T8，原主设备 A 在无离线改动时切回前台 | A 收到变更状态，静默降级为只读模式并对齐最新快照，提示已切换 |
| T10 | 原主设备 A 离线记了 1 顿饭，期间 B 抢占了主设备，A 恢复联网 | A 收到 `409 PRIMARY_CHANGED`，静默降级为只读并拉取最新快照覆盖本地（舍弃离线未传记录），轻量 Toast 提示已切换为 B |
| T11 | 从设备更换主题壁纸或配置本机 AI Key | 允许本机正常设置并保存，不会触发上传，也不会被主设备快照把本机 API Key 抹掉 |
| T12 | 主设备连续高频打卡 15 次 | 由于防抖 10s + 30 分钟归档节流，历史回滚池（`sync_snapshot_history`）不会被无意义刷爆 |
| T13 | 新手机首次打开引导页点「已有云端账号？直接登录同步」 | 登录后默认成为只读从设备并覆盖本地数据，自动结束引导页直达首页 |
| T14 | 从设备点击「退出登录」 | 弹窗询问「保留数据转单机」或「清空云端同步数据」（清空时保留主题与 AI Key） |
