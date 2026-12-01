# KR-MP 云端报错收集服务（腾讯云 EdgeOne Makers 零成本免翻墙版）

面向以**樱花直连 / 局域网**为主、没有自建公网中继服的群主与维护者：
- **0 元免费**（EdgeOne Makers 免费版：边缘函数 300 万次/月 + Blob 对象存储 1 GB）
- **无需翻墙、无需买域名、无需备案**（建项目时选择 **全球可用区（不含中国大陆）** 即可获得长期有效的 `*.edgeone.dev` / `*.edgeone.app` 域名）
- **免审批、无锁并发存储**：优先使用 EdgeOne 官方 `@edgeone/pages-blob`（强一致读写，自动兼容 `KR_REPORTS_KV` 兜底），采用无锁倒序时间戳前缀索引 `idx/<revTs>_<code>.json`（兼容旧 `index/list.json` 读取），彻底消除 1P/2P 同时上传覆盖丢单；限流按小时分桶 `rl/<hourBucket>/<ipHash>` 并自动清理旧桶。
- **原生 Gzip 与防压缩炸弹**：`POST /report` 同时支持旧客户端明文 JSON（上限 512 KB）与新客户端 `Content-Encoding: gzip`（传输上限 512 KB，流式解压上限 1.5 MB，超限直接返回 `413`）。
- **严格安全隔离**：管理接口强制校验 `Authorization: Bearer <ADMIN_TOKEN>` 请求头（**禁止 URL `?token=` 传密钥**，传入即返回 `401`），未配置或不足 16 位时默认拒绝（`503`）；移除管理接口通配 CORS，全站启用 `X-Content-Type-Options: nosniff`、`Cache-Control: no-store`、`Referrer-Policy: no-referrer` 等安全响应头，IP 限流哈希加服务端盐值。

## 1. 部署与更新步骤

1. 打开腾讯云 EdgeOne Makers 控制台：[https://console.cloud.tencent.com/edgeone/makers](https://console.cloud.tencent.com/edgeone/makers)
2. 创建项目 -> 选 **直接上传** -> 加速区域务必选 **「全球可用区（不含中国大陆）」** -> 上传打包好的 `dist/kr-mp-edgeone-report.zip`（内含 `index.html`、`package.json`、`functions/` 与 `node_modules/@edgeone/pages-blob/`）。
3. 在项目 **设置 -> 环境变量** 中新增：
   - `ADMIN_TOKEN`（必填，至少 16 位随机密码，全环境生效，**不要发群里**）
   - `RATE_LIMIT_SALT`（可选，自定义 IP 限流哈希盐值，未设时自动由 `ADMIN_TOKEN` 派生）
   - `ALLOWED_ORIGIN`（可选，若需跨域管理后台时指定单一精确源，默认仅允许同源或 CLI）
4. 重新部署后浏览器打开 `https://<你的项目域名>/health`，看到 `"ok": true, "storage": "blob", "auth_configured": true, "index_mode": "prefix", "gzip_ok": true` 即可。

## 2. 接口说明（与 `server/report_store.go` 摘要字段完全对齐）

| 路由 | 鉴权 | 说明 |
| :--- | :--- | :--- |
| `GET /health` | 公开 | 返回服务状态、存储类型、前缀索引/Gzip 状态与当前工单数（不泄露密钥） |
| `POST /report` | 公开（单 IP 加盐哈希每小时限 8 次） | 接收明文（≤512 KB）或 `Content-Encoding: gzip`（传输≤512 KB / 解压≤1.5 MB）的 `kr-mp-report-v1` 或 `{ note, report }`，返回 `{ ok: true, code: "R-XXXX", bytes }` |
| `GET /reports?limit=20` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`） | 按倒序前缀索引返回最新工单摘要列表（含 `fingerprint`、`desync_first_sub`、`note`、`ver`、`arch`） |
| `GET /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`） | 下载指定反馈码的完整脱敏 `.json` 黑匣子 |
| `DELETE /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>`（禁用 `?token=`） | 删除指定工单及其前缀索引键 |
