#!/usr/bin/env bash
# KR-MP (赤羽的王国保卫战 FL 8.2.0 联机 MOD) · Linux 云服务器 1 行傻瓜开服脚本 (生产沙箱加固版)
# 用法: curl -fsSL https://gitee.com/chiyu-studio/chiyu-kr-coop/raw/main/tools/deploy_server.sh | sudo bash
set -euo pipefail

BIN_PATH="/usr/local/bin/kr-mp-server"
SERVICE_NAME="kr-mp-server"
SERVICE_USER="${KR_MP_USER:-kr-mp}"
SERVICE_GROUP="${KR_MP_GROUP:-kr-mp}"
STATE_DIR="/var/lib/kr-mp-server"
REPORT_DIR="${STATE_DIR}/reports"
TCP_PORT="${KR_MP_PORT:-17780}"
HTTP_PORT="${KR_MP_HTTP_PORT:-17781}"
GRACE_SEC="${KR_MP_GRACE:-300}"

echo "============================================================"
echo "  赤羽的王国保卫战 FL 8.2.0 · 公网中继服 1 行全自动部署脚本"
echo "============================================================"

if [ "$(id -u)" -ne 0 ]; then
  echo "[错误] 请使用 root 或 sudo 运行本脚本！"
  exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64)
    echo "  系统架构识别: ${ARCH} (将自动下载官方预编译二进制)"
    ;;
  aarch64|arm64)
    echo ""
    echo "[提示] 检测到当前服务器架构为 ARM64 (${ARCH})。"
    echo "  官方 Release 暂仅提供 x86_64 预编译二进制，ARM64 机请执行以下 3 行命令从源码秒编（零依赖，约 10 秒）："
    echo ""
    echo "    apt-get update && apt-get install -y golang-go git  # 或 yum install -y golang git"
    echo "    git clone --depth 1 https://gitee.com/chiyu-studio/chiyu-kr-coop.git /tmp/kr-mp-src"
    echo "    cd /tmp/kr-mp-src/server && go build -trimpath -ldflags=\"-s -w\" -o ${BIN_PATH} ."
    echo ""
    echo "  也可在电脑端交叉编译后上传: GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags=\"-s -w\" -o kr-mp-server ."
    exit 2
    ;;
  *)
    echo "[错误] 当前系统架构为 ${ARCH}，暂不支持预编译二进制下载；请安装 Go 1.22+ 后进入仓库 server/ 目录执行 go build 编译。"
    exit 1
    ;;
esac

echo "[1/5] 正在获取最新版本信息与 SHA-256 校验值..."
VER_JSON=""
for VURL in \
  "https://gitee.com/chiyu-studio/chiyu-kr-coop/raw/main/version.json" \
  "https://raw.githubusercontent.com/996asd/chiyu-kr-coop/main/version.json"; do
  if VER_JSON="$(curl -fsSL --connect-timeout 10 "$VURL" 2>/dev/null)" && [ -n "$VER_JSON" ]; then
    break
  fi
done

if [ -z "$VER_JSON" ]; then
  echo "[错误] 无法访问 Gitee / GitHub 获取 version.json，请检查服务器网络。"
  exit 1
fi

VERSION="$(printf '%s' "$VER_JSON" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
SERVER_VER="$(printf '%s' "$VER_JSON" | sed -n 's/.*"server_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
EXPECT_SHA="$(printf '%s' "$VER_JSON" | sed -n 's/.*"server_linux_sha256"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 | tr '[:upper:]' '[:lower:]')"
VERSION="${VERSION:-2.5.13}"
SERVER_VER="${SERVER_VER:-$VERSION}"
echo "  目标服务端版本: v${SERVER_VER} (发行标签 v${VERSION})"

if [ -z "$EXPECT_SHA" ] || [ "${#EXPECT_SHA}" -ne 64 ]; then
  echo "[错误] 未能从 version.json 获取有效的 64 位 SHA-256 校验值，已按安全策略中止部署 (fail-closed)。"
  exit 1
fi

echo "[2/5] 正在下载 kr-mp-server-linux-amd64..."
TMP_BIN="$(mktemp /tmp/kr-mp-server.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

DL_URLS=(
  "https://gitee.com/chiyu-studio/chiyu-kr-coop/releases/download/v${SERVER_VER}/kr-mp-server-linux-amd64"
  "https://github.com/996asd/chiyu-kr-coop/releases/download/v${SERVER_VER}/kr-mp-server-linux-amd64"
)
if [ "$VERSION" != "$SERVER_VER" ]; then
  DL_URLS+=(
    "https://gitee.com/chiyu-studio/chiyu-kr-coop/releases/download/v${VERSION}/kr-mp-server-linux-amd64"
    "https://github.com/996asd/chiyu-kr-coop/releases/download/v${VERSION}/kr-mp-server-linux-amd64"
  )
fi

DL_OK=0
for DURL in "${DL_URLS[@]}"; do
  echo "  尝试下载: $DURL"
  if curl -fL --connect-timeout 15 --max-time 120 -o "$TMP_BIN" "$DURL"; then
    DL_OK=1
    break
  fi
done

if [ "$DL_OK" -ne 1 ]; then
  echo "[错误] 下载 kr-mp-server-linux-amd64 失败。"
  exit 1
fi

if ! command -v sha256sum >/dev/null 2>&1; then
  echo "[错误] 系统缺少 sha256sum 命令，无法完成完整性校验，已中止部署。"
  exit 1
fi

GOT_SHA="$(sha256sum "$TMP_BIN" | awk '{print tolower($1)}')"
if [ "$GOT_SHA" != "$EXPECT_SHA" ]; then
  echo "[错误] SHA-256 校验失败！预期: $EXPECT_SHA，实际: $GOT_SHA"
  exit 1
fi
echo "  SHA-256 完整性校验通过 √"

echo "[3/5] 正在创建非 root 专用系统账号与数据目录..."
NOLOGIN_SHELL="/usr/sbin/nologin"
if [ ! -x "$NOLOGIN_SHELL" ]; then
  if [ -x "/sbin/nologin" ]; then
    NOLOGIN_SHELL="/sbin/nologin"
  else
    NOLOGIN_SHELL="/bin/false"
  fi
fi

if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
  groupadd --system "$SERVICE_GROUP" 2>/dev/null || addgroup --system "$SERVICE_GROUP"
fi
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  useradd --system --gid "$SERVICE_GROUP" --no-create-home --home-dir "$STATE_DIR" --shell "$NOLOGIN_SHELL" "$SERVICE_USER" 2>/dev/null \
    || adduser --system --ingroup "$SERVICE_GROUP" --no-create-home --home "$STATE_DIR" --shell "$NOLOGIN_SHELL" "$SERVICE_USER"
fi

systemctl stop "$SERVICE_NAME" 2>/dev/null || true
install -m 0755 "$TMP_BIN" "$BIN_PATH"
mkdir -p "$REPORT_DIR"
chown -R "${SERVICE_USER}:${SERVICE_GROUP}" "$STATE_DIR"
chmod 0750 "$STATE_DIR" "$REPORT_DIR"

echo "[4/5] 正在配置最小权限 systemd 沙箱守护服务..."
cat >/etc/systemd/system/${SERVICE_NAME}.service <<EOF
[Unit]
Description=KR-MP Public Relay Server (FL 8.2.0 Co-op)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
WorkingDirectory=${STATE_DIR}
Environment=GOMEMLIMIT=400MiB
ExecStart=${BIN_PATH} -addr :${TCP_PORT} -http 127.0.0.1:${HTTP_PORT} -grace ${GRACE_SEC} -report-dir ${REPORT_DIR}
Restart=always
RestartSec=3
TimeoutStopSec=10
LimitNOFILE=65535
MemoryMax=512M

# systemd security sandbox hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictRealtime=true
LockPersonality=true
ReadWritePaths=${STATE_DIR}

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

echo "[5/5] 正在放行防火墙并探活 /health 健康接口..."
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "active"; then
  ufw allow "${TCP_PORT}/tcp" >/dev/null || true
  echo "  已通过 ufw 放行 TCP ${TCP_PORT}"
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-port="${TCP_PORT}/tcp" >/dev/null || true
  firewall-cmd --reload >/dev/null || true
  echo "  已通过 firewalld 放行 TCP ${TCP_PORT}"
else
  echo "  未检测到本机 ufw/firewalld（注意：请务必在云厂商控制台安全组放行 TCP ${TCP_PORT} ！）"
fi

HEALTH_JSON=""
for _ in 1 2 3 4 5; do
  if HEALTH_JSON="$(curl -fsS --connect-timeout 2 "http://127.0.0.1:${HTTP_PORT}/health" 2>/dev/null)" && [ -n "$HEALTH_JSON" ]; then
    break
  fi
  sleep 0.5
done
if [ -n "$HEALTH_JSON" ]; then
  echo "  本机健康检查 /health 通过 √: ${HEALTH_JSON}"
else
  echo "  [警告] 暂未读到 127.0.0.1:${HTTP_PORT}/health，请运行 journalctl -u ${SERVICE_NAME} -n 30 排查。"
fi

PUB_IP="$(curl -fsSL --connect-timeout 4 https://api.ip.sb/ip 2>/dev/null || curl -fsSL --connect-timeout 4 https://ifconfig.me 2>/dev/null || echo "<你的服务器公网IP>")"
PUB_IP="$(printf '%s' "$PUB_IP" | tr -d '[:space:]')"

echo ""
echo "============================================================"
echo "  [部署成功] KR-MP 公网中继服 v${SERVER_VER} 已以非 root 沙箱常驻运行 √"
echo "============================================================"
echo "  游戏内「公网服务器」页直接填写地址: ${PUB_IP}:${TCP_PORT}"
echo "  运行身份: ${SERVICE_USER}:${SERVICE_GROUP} (systemd 严格沙箱保护)"
echo "  重要提醒: 请确保阿里云/腾讯云等控制台安全组已放行 TCP ${TCP_PORT}"
echo "  查看运行状态: systemctl status ${SERVICE_NAME}"
echo "  查看实时日志: journalctl -u ${SERVICE_NAME} -f"
echo "  查看健康指标: curl -s http://127.0.0.1:${HTTP_PORT}/health"
echo "============================================================"
