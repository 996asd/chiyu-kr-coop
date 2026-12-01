# KR-MP 云端报错收集服务（腾讯云 EdgeOne Makers 零成本免翻墙版）

面向以**樱花直连 / 局域网**为主、没有自建公网中继服的群主与维护者：
- **0 元免费**（EdgeOne Makers 免费版：边缘函数 300 万次/月 + Blob 对象存储 1 GB）
- **无需翻墙、无需买域名、无需备案**（建项目时选择 **全球可用区（不含中国大陆）** 即可获得长期有效的 `*.edgeone.dev` / `*.edgeone.app` 域名）
- **免审批、强一致存储**：优先使用 EdgeOne 官方 `@edgeone/pages-blob`（首次调用自动建库 `kr-mp-reports`，强一致读写，支持在控制台直接浏览 `.json` 文件），并自动兼容 `KR_REPORTS_KV` 兜底
- **严格安全隔离**：客户端只调用 `POST /report` 上传脱敏黑匣子拿 `#R-XXXX`；读取列表/下载/删除报告强制校验 `ADMIN_TOKEN`，未配置时默认拒绝所有读取（503）。

## 1. 部署与更新步骤

1. 打开腾讯云 EdgeOne Makers 控制台：[https://console.cloud.tencent.com/edgeone/makers](https://console.cloud.tencent.com/edgeone/makers)
2. 创建项目 -> 选 **直接上传** -> 加速区域务必选 **「全球可用区（不含中国大陆）」** -> 上传打包好的 `dist/kr-mp-edgeone-report.zip`（内含 `index.html`、`package.json`、`functions/` 与 `node_modules/@edgeone/pages-blob/`）。
3. 在项目 **设置 -> 环境变量** 中新增 `ADMIN_TOKEN`（至少 16 位随机密码，全环境生效，**不要发群里**）后重新部署。
4. 浏览器打开 `https://<你的项目域名>/health`，看到 `"ok": true, "storage": "blob", "auth_configured": true` 即可。

## 2. 接口说明（与 `server/report_store.go` 100% 兼容）

| 路由 | 鉴权 | 说明 |
| :--- | :--- | :--- |
| `GET /health` | 公开 | 返回服务状态、存储类型与当前工单数（不泄露密钥） |
| `POST /report` | 公开（单 IP 每小时限 8 次，上限 512 KB） | 接收 `kr-mp-report-v1` 或 `{ note, report }`，返回 `{ ok: true, code: "R-XXXX", bytes }` |
| `GET /reports?limit=20` | 必须 `Authorization: Bearer <ADMIN_TOKEN>` | 返回最新工单摘要列表 |
| `GET /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>` | 下载指定反馈码的完整脱敏 `.json` 黑匣子 |
| `DELETE /reports/R-XXXX` | 必须 `Authorization: Bearer <ADMIN_TOKEN>` | 删除指定工单 |
