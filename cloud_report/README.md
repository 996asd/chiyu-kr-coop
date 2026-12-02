# KR-MP 云端报错收集与 Web 分诊台（腾讯云 EdgeOne Makers 零成本免翻墙版）

面向以**樱花直连 / 局域网**为主、没有自建公网中继服的群主、作者与玩家：
- **0 元免费**（EdgeOne Makers 免费版：边缘函数 300 万次/月 + Blob 对象存储 1 GB）
- **无需翻墙、无需买域名、无需备案**（建项目时选择 **全球可用区（不含中国大陆）** 即可获得长期有效的 `*.edgeone.dev` / `*.edgeone.app` 域名）
- **零构建单文件 Web 分诊台 + 玩家离线自检页（`index.html`）**：
  - **纯原生零外部 CDN**：不依赖 React/Vite/Tailwind 构建链，不加载任何第三方 CDN 脚本或字体，国内电脑/手机打开即用；
  - **页签 1「玩家本地体检（免密码 · 纯离线）」**：拖入或选择本地 `.json` 报错黑匣子（100% 浏览器本地解析，绝不上传），1 秒给出大白话体检结论（版本是否一致、文件是否改动、网络抖动 vs 本机掉帧、分叉帧与子系统）、7 桶 RTT 分布条形图，以及「一键复制排障摘要发群里」（同时选 2 份还可离线做双端 Diff）；
  - **页签 2「作者分诊台（需管理口令）」**：输入 `ADMIN_TOKEN`（仅存内存或可选当前标签页 `sessionStorage`，**绝不写入 `localStorage` 或 URL**，支持一键退出清空）即可按指纹聚类查看全群报错、一键隐藏环境噪声（`ENV_NOISE` 旧版/改文件）、按版本/类型/架构筛选、原生 `<dialog>` 检视 7 桶 RTT 与堆栈、**同局 1P/2P 自动配对并排 Diff**，以及**一键复制高信息密度 AI 修 Bug 提示词**；
  - **严格零 XSS 防护**：页面启用严格 CSP（含 `require-trusted-types-for 'script'` 与 `connect-src 'self'`），所有玩家上报字段 100% 使用 `textContent` / `createElement` 构造 DOM，严禁 `innerHTML` 拼接。
- **免审批、无锁并发存储**：优先使用 EdgeOne 官方 `@edgeone/pages-blob`（强一致读写，自动兼容 `KR_REPORTS_KV` 兜底），采用无锁倒序时间戳前缀索引 `idx/<revTs>_<code>.json`（兼容旧 `index/list.json` 读取），彻底消除 1P/2P 同时上传覆盖丢单；限流按小时分桶 `rl/<hourBucket>/<ipHash>` 并自动清理旧桶。
- **原生 Gzip 与防压缩炸弹**：`POST /report` 同时支持旧客户端明文 JSON（上限 512 KB）与新客户端 `Content-Encoding: gzip`（传输上限 512 KB，流式解压上限 1.5 MB，超限直接返回 `413`）。
- **严格安全隔离**：管理接口强制校验 `Authorization: Bearer <ADMIN_TOKEN>` 请求头（**禁止 URL `?token=` 传密钥**，传入即返回 `401`），未配置或不足 16 位时默认拒绝（`503`）；移除管理接口通配 CORS，全站启用 `X-Content-Type-Options: nosniff`、`Cache-Control: no-store`、`Referrer-Policy: no-referrer` 等安全响应头，IP 限流哈希加服务端盐值；`/reports` 列表接口严格只读（仅 `GET` / `OPTIONS`），不新增任何无鉴权或额外写接口。

## 1. 部署与更新步骤

1. 打开腾讯云 EdgeOne Makers 控制台：[https://console.cloud.tencent.com/edgeone/makers](https://console.cloud.tencent.com/edgeone/makers)
2. 创建项目 -> 选 **直接上传** -> 加速区域务必选 **「全球可用区（不含中国大陆）」** -> 上传打包好的 `dist/kr-mp-edgeone-report.zip`（内含 `index.html`、`package.json`、`functions/` 与 `node_modules/@edgeone/pages-blob/`）。
3. 在项目 **设置 -> 环境变量** 中新增：
   - `ADMIN_TOKEN`（必填，至少 16 位随机密码，全环境生效，**不要发群里**）
   - `RATE_LIMIT_SALT`（可选，自定义 IP 限流哈希盐值，未设时自动由 `ADMIN_TOKEN` 派生）
   - `ALLOWED_ORIGIN`（可选，若需跨域管理后台时指定单一精确源，默认仅允许同源网页后台或 CLI）
4. 重新部署后：
   - 打开 `https://<你的项目域名>/health`，看到 `"ok": true, "storage": "blob", "auth_configured": true, "index_mode": "prefix", "gzip_ok": true` 即部署成功；
   - 直接在浏览器打开 `https://<你的项目域名>/` 即可使用「玩家本地体检」与「作者分诊台」。

## 2. 接口说明（与 Diagnostics 2.0 摘要契约对齐）

| 路由 | 鉴权 | 说明 |
| :--- | :--- | :--- |
| `GET /` | 公开 | 零构建现代原生 Web 页：玩家离线体检（免密码）+ 作者分诊台（Bearer 口令登录） |
| `GET /health` | 公开 | 返回服务状态、存储类型、前缀索引/Gzip 状态与当前工单数（不泄露密钥） |
| `POST /report` | 公开（单 IP 加盐哈希每小时限 8 次） | 接收明文（≤512 KB）或 `Content-Encoding: gzip`（传输≤512 KB / 解压≤1.5 MB）的 `kr-mp-report-v1` 或 `{ note, report }`，返回 `{ ok: true, code: "R-XXXX", bytes }` |
| `GET /reports?limit=100` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`，仅只读） | 按倒序前缀索引返回最新工单摘要列表，补齐 `crash_loc`、`env_noise`、`match_seed`、`level_idx`、`pid`、`mode`、`desync_tick`、`desync_first_sub`、`fingerprint`、`ver`、`arch`、`note`、`received_at`（老数据缺字段自动回退） |
| `GET /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`） | 下载指定反馈码的完整脱敏 `.json` 黑匣子 |
| `DELETE /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`） | 删除指定工单及其前缀索引键 |
