#!/usr/bin/env bash
# ============================================================================
#  capy2api 一键部署 / 可视化管理脚本
#
#  交互式菜单（可视化）：
#      sudo bash install.sh
#  一键非交互部署：
#      curl -fsSL https://raw.githubusercontent.com/qq1400545582/capy2api-deploy/main/install.sh | sudo bash
#      curl -fsSL .../install.sh | sudo bash -s -- --auto --domain api.example.com
#
#  支持 Ubuntu / Debian / CentOS / Rocky / Alma / Fedora（x86_64，systemd）
# ============================================================================
set -euo pipefail

VERSION="1.0.0"
REPO_OWNER="qq1400545582"
REPO_NAME="capy2api-deploy"
BRANCH="main"
RAW_BASE="${CAPY_RAW_BASE:-https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${BRANCH}}"

APP="capy2api"
APP_USER="capy2api"
PREFIX="${CAPY_PREFIX:-/opt/capy2api}"
SERVICE_NAME="${CAPY_SERVICE:-capy2api}"
DEFAULT_PORT="${CAPY_PORT:-8791}"
DOMAIN="${CAPY_DOMAIN:-}"
LISTEN=""
API_KEY=""
ASSUME_YES=0
COMMAND=""
LOG_LINES=""
PKG=""

UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
BIN=""
CONF=""
AUTHS=""
DATA=""

set_prefix() {
  PREFIX="$1"
  BIN="${PREFIX}/${APP}"
  CONF="${PREFIX}/config.json"
  AUTHS="${PREFIX}/auths"
  DATA="${PREFIX}/data"
}
set_prefix "$PREFIX"

# ---------------------------------------------------------------------------
# 颜色与输出
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  R=$'\033[0m'; B=$'\033[1m'; DIM=$'\033[2m'
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLU=$'\033[34m'
  MAG=$'\033[35m'; CYN=$'\033[36m'
else
  R=""; B=""; DIM=""; RED=""; GRN=""; YEL=""; BLU=""; MAG=""; CYN=""
fi

say()  { printf '\n%s\n' "${CYN}==>${R} ${B}$*${R}"; }
ok()   { printf '  %s✔%s %s\n' "$GRN" "$R" "$*"; }
info() { printf '  %s•%s %s\n' "$BLU" "$R" "$*"; }
warn() { printf '  %s!%s %s\n' "$YEL" "$R" "$*" >&2; }
die()  { printf '%s✘ %s%s\n' "$RED" "$*" "$R" >&2; exit 1; }
hr()   { printf '%s\n' "${DIM}------------------------------------------------------------${R}"; }

banner() {
  printf '\n'
  printf '%s\n' "${CYN}${B}  ╭──────────────────────────────────────────────────────╮${R}"
  printf '%s\n' "${CYN}${B}  │         capy2api 一键部署管理  v${VERSION}                │${R}"
  printf '%s\n' "${CYN}${B}  ╰──────────────────────────────────────────────────────╯${R}"
  printf '%s\n\n' "  ${DIM}OpenAI / Anthropic 兼容网关 · 管理面板 · 用户 Key 配额 · 自动 HTTPS${R}"
}

ask_yn() {
  local ans=""
  printf '  %s？[y/N] ' "$1"
  read -r ans || ans=""
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "需要 root 权限：请用 sudo 运行（例：sudo bash install.sh，或 curl ... | sudo bash）"
  fi
}

# ---------------------------------------------------------------------------
# 系统检测
# ---------------------------------------------------------------------------
detect_os() {
  local id="" like="" name=""
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    id="${ID:-}"; like="${ID_LIKE:-}"; name="${PRETTY_NAME:-$id}"
  fi
  OS_NAME="${name:-unknown}"
  case " ${id} ${like} " in
    *debian*|*ubuntu*) PKG="apt" ;;
    *rhel*|*fedora*|*centos*) PKG="dnf" ;;
    *) PKG="" ;;
  esac
  if [ -z "$PKG" ]; then
    if command -v apt-get >/dev/null 2>&1; then PKG="apt"
    elif command -v dnf >/dev/null 2>&1; then PKG="dnf"
    elif command -v yum >/dev/null 2>&1; then PKG="yum"
    fi
  fi
}

check_arch() {
  case "$(uname -m)" in
    x86_64|amd64) ;;
    *) die "当前架构 $(uname -m) 不受支持：仅提供 linux-amd64 预编译二进制，其它架构请用 go build 自行编译" ;;
  esac
}

# 等待 apt/dpkg 锁释放（1 核小机器上 apt 可能很慢，避免直接失败）
wait_dpkg() {
  command -v fuser >/dev/null 2>&1 || return 0
  local n=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
    n=$((n + 1))
    if [ $((n % 10)) -eq 1 ]; then
      info "等待 apt/dpkg 锁释放（可能有其它安装任务在运行）..."
    fi
    sleep 3
  done
}

pkg_install() {
  [ $# -gt 0 ] || return 0
  case "$PKG" in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      wait_dpkg
      apt-get update -qq || warn "apt-get update 失败，继续尝试安装"
      wait_dpkg
      apt-get install -y -qq --no-install-recommends "$@"
      ;;
    dnf) dnf install -y -q "$@" ;;
    yum) yum install -y -q "$@" ;;
    *) die "未识别的包管理器，请手动安装：$*" ;;
  esac
}

ensure_curl() {
  command -v curl >/dev/null 2>&1 && return 0
  say "安装基础依赖 curl / ca-certificates"
  pkg_install curl ca-certificates
  command -v curl >/dev/null 2>&1 || die "curl 安装失败，请手动安装后重试"
}

# ---------------------------------------------------------------------------
# 资源获取
# ---------------------------------------------------------------------------
SELF_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

is_elf() {
  [ -s "$1" ] && [ "$(head -c 4 "$1" | tail -c 3)" = "ELF" ]
}

# 获取 capy2api 二进制到 $1：优先离线包，其次 GitHub 下载，最后源码编译
fetch_binary() {
  local dest="$1" cand tmp
  if [ -n "$SELF_DIR" ]; then
    for cand in "${SELF_DIR}/bin/capy2api-linux-amd64" "${SELF_DIR}/capy2api-linux-amd64"; do
      if [ -f "$cand" ]; then
        cp -f "$cand" "$dest"
        info "使用本地二进制：${cand}"
        return 0
      fi
    done
  fi
  info "下载二进制：${RAW_BASE}/bin/capy2api-linux-amd64"
  if curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 -o "$dest" \
      "${RAW_BASE}/bin/capy2api-linux-amd64"; then
    return 0
  fi
  warn "二进制下载失败，尝试从源码编译（需要 Go 1.23+）"
  if command -v go >/dev/null 2>&1; then
    tmp="$(mktemp -d)"
    if curl -fL --retry 3 --connect-timeout 15 -o "$tmp/src.tar.gz" \
        "${RAW_BASE}/archive/refs/heads/${BRANCH}.tar.gz" \
      && tar -xzf "$tmp/src.tar.gz" -C "$tmp" \
      && ( cd "$tmp"/*/ && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
            go build -trimpath -ldflags "-s -w -X main.appVersion=v0.1.0" \
            -o "$dest" ./cmd/server ); then
      rm -rf "$tmp"
      return 0
    fi
    rm -rf "$tmp"
  fi
  return 1
}

# ---------------------------------------------------------------------------
# 配置辅助
# ---------------------------------------------------------------------------
rand_hex() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$1"
  else
    head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

detect_tz() {
  local tz=""
  if command -v timedatectl >/dev/null 2>&1; then
    tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  fi
  if [ -z "$tz" ] && [ -r /etc/timezone ]; then
    tz="$(tr -d ' \n' < /etc/timezone)"
  fi
  if [ -z "$tz" ] && [ -L /etc/localtime ]; then
    tz="$(readlink -f /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##' || true)"
  fi
  printf '%s' "${tz:-UTC}"
}

conf_get() { # $1 = 顶层字符串字段名
  [ -f "$CONF" ] || return 0
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$CONF" | head -1
}

conf_listen_port() {
  local l; l="$(conf_get listen)"
  printf '%s' "${l##*:}"
}

set_listen() { # $1 = 新监听地址
  [ -f "$CONF" ] || return 0
  sed -i "s|\"listen\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"listen\": \"$1\"|" "$CONF"
  chown "$APP_USER:$APP_USER" "$CONF" 2>/dev/null || true
}

write_config() { # $1 listen  $2 api_key  $3 timezone
  cat > "$CONF" <<EOF
{
  "listen": "${1}",
  "api_key": "${2}",
  "auth_dir": "./auths",
  "data_dir": "./data",
  "server": {
    "read_timeout": "5m0s",
    "max_body_mb": 32,
    "heartbeat_interval": "10s",
    "reasoning_as_content": true
  },
  "clerk": {
    "frontend_api": "https://clerk.capy.ai",
    "publishable_key": "pk_live_Y2xlcmsuY2FweS5haSQ",
    "origin": "capy://app"
  },
  "api": {
    "base": "https://api.capy.ai",
    "prefix": "/app",
    "user_agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Capy/0.10.0 Chrome/156.0.8078.80 Electron/45.2.3 Safari/537.36",
    "client_id": "",
    "client_surface": "desktop",
    "client_features": "message-edit,visual,ads-models",
    "timezone": "${3}"
  },
  "pool": {
    "strategy": "weighted_random",
    "max_in_flight": 2,
    "session_sticky": true,
    "sticky_ttl": "30m0s",
    "queue_max": 32,
    "queue_timeout": "20s",
    "session_max": 2000,
    "adaptive": true,
    "default_session": "",
    "force_default_session": false,
    "sticky_wait_timeout": "1.5s",
    "session_persist": true,
    "cache_affinity": true
  },
  "upstream": {
    "timeout": "5m0s",
    "header_timeout": "30s",
    "default_model": "",
    "default_delivery": "queue",
    "max_prompt_chars": 800000,
    "max_rotate": 3,
    "poll_interval": "1.2s",
    "turn_timeout": "10m0s",
    "request_timeout": "3m0s",
    "plain_text_directive": true,
    "first_token_timeout": "120s",
    "poll_stall_limit": 24,
    "send_via": "app",
    "system_change_action": "rebuild",
    "cache_metrics": true,
    "compact_warn_tokens": 300000,
    "usage_fetch_timeout": "4s"
  },
  "models": {
    "ads_only": true,
    "allow": null,
    "hidden": null,
    "allow_unknown": false
  },
  "log": {
    "archive": false,
    "retention_days": 7,
    "max_mb": 64
  },
  "device_tunnel": {
    "enabled": true,
    "allow_bash": false,
    "worktree_base": "${DATA}/worktrees",
    "randomize_name": true,
    "worktree_ttl": "24h0m0s",
    "worktree_max_mb": 1024
  },
  "realtime": {
    "enabled": true,
    "url": "wss://realtime-production.cloud.capy.ai/realtime",
    "persistent": true,
    "terminal_only_models": [
      "deepseek/"
    ]
  }
}
EOF
  chown "$APP_USER:$APP_USER" "$CONF"
  chmod 600 "$CONF"
}

write_unit() {
  cat > "$UNIT" <<EOF
[Unit]
Description=capy2api gateway (Capy free models, OpenAI/Anthropic compatible)
Documentation=https://github.com/zuiyi233/capy2api
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${PREFIX}
ExecStart=${BIN} -config ${CONF}
Restart=on-failure
RestartSec=5s

# --- 安全沙箱 ---
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=true
RemoveIPC=true

# 面板要写 config.json / auths，且 Config.Save 用同目录临时文件 + rename，
# 所以父目录本身也必须可写（否则面板保存报 read-only file system）。
ReadWritePaths=${PREFIX} ${AUTHS} ${DATA}

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$UNIT"
}

health_url() {
  printf 'http://127.0.0.1:%s/healthz' "$(conf_listen_port)"
}

wait_health() { # $1 = 最多等待秒数
  local secs="${1:-30}" i url
  url="$(health_url)"
  for ((i = 1; i <= secs; i++)); do
    if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# 当前 Caddyfile 里绑定的域名（没有则输出空）
configured_domain() {
  local cf="/etc/caddy/Caddyfile" d=""
  [ -f "$cf" ] || return 0
  d="$(awk 'NF && $1 !~ /^#/ {print $1; exit}' "$cf" 2>/dev/null || true)"
  case "$d" in
    *.*) [ "${d#:}" = "$d" ] && printf '%s' "$d" ;;
  esac
}

public_ip() {
  curl -s --max-time 5 https://api.ipify.org 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 信息展示
# ---------------------------------------------------------------------------
print_summary() {
  [ -f "$CONF" ] || return 0
  local port key tz tz_sys ip health dom
  port="$(conf_listen_port)"; port="${port:-$DEFAULT_PORT}"
  key="$(conf_get api_key)"
  tz="$(conf_get timezone)"
  tz_sys="$(detect_tz)"
  ip="$(public_ip)"
  health="$(curl -s --max-time 3 "http://127.0.0.1:${port}/healthz" 2>/dev/null || true)"
  dom="$(configured_domain)"

  printf '\n%s\n' "${GRN}${B}==================== 接入信息 ====================${R}"
  if [ -n "$dom" ]; then
    printf '  %s面板地址%s      : %shttps://%s/panel/%s\n' "$B" "$R" "$CYN" "$dom" "$R"
    printf '  %sOpenAI 接口%s   : %shttps://%s/v1%s\n' "$B" "$R" "$CYN" "$dom" "$R"
    printf '  %sAnthropic 接口%s: %shttps://%s%s\n' "$B" "$R" "$CYN" "$dom" "$R"
  else
    local host="${ip:-<服务器公网IP>}"
    printf '  %s面板地址%s      : %shttp://%s:%s/panel/%s\n' "$B" "$R" "$CYN" "$host" "$port" "$R"
    printf '  %sOpenAI 接口%s   : %shttp://%s:%s/v1%s\n' "$B" "$R" "$CYN" "$host" "$port" "$R"
    printf '  %sAnthropic 接口%s: %shttp://%s:%s%s\n' "$B" "$R" "$CYN" "$host" "$port" "$R"
  fi
  printf '  %s主 API Key%s    : %s%s%s\n' "$B" "$R" "$YEL" "${key:-未设置}" "$R"
  printf '  %s健康检查%s      : %s\n' "$B" "$R" "${health:-无响应}"
  printf '  %s时区%s          : config=%s  系统=%s\n' "$B" "$R" "${tz:-?}" "${tz_sys:-?}"
  printf '  %s配置文件%s      : %s\n' "$B" "$R" "$CONF"
  printf '  %s查看日志%s      : journalctl -u %s -f\n' "$B" "$R" "$SERVICE_NAME"
  printf '%s\n' "${GRN}${B}==================================================${R}"
  printf '\n  %s下一步%s：\n' "$B" "$R"
  printf '   1) 打开面板 → 「账号登录」→ 用 Capy 邮箱 + 验证码登录（新账号）\n'
  printf '   2) 面板确认账号「设备在线」（device_tunnel 自动建隧道）\n'
  printf '   3) 面板底部「用户 API Keys」可为每个用户一键生成独立 Key（RPM/并发/白名单/月额度/有效期）\n'
  printf '   4) 客户端（WorkBuddy 等）接口地址填 对外地址 + /v1，模型填模型 ID（如 particle/particle-1）\n'
  printf '   主 API Key 只用于你自己登录面板，不要发给用户；对外分发请用「用户 API Keys」。\n\n'
}

# ---------------------------------------------------------------------------
# 安装
# ---------------------------------------------------------------------------
do_install() {
  require_root
  check_arch
  detect_os
  banner
  say "1/7 检查系统环境"
  command -v systemctl >/dev/null 2>&1 || die "未找到 systemd（systemctl）：本脚本仅支持使用 systemd 的 Linux 发行版"
  info "系统: ${OS_NAME} | 架构: $(uname -m) | 包管理: ${PKG:-未知}"
  ensure_curl

  say "2/7 创建系统用户 ${APP_USER}"
  if id -u "$APP_USER" >/dev/null 2>&1; then
    ok "用户已存在"
  else
    useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" 2>/dev/null \
      || useradd --system --no-create-home --shell /bin/false "$APP_USER"
    ok "已创建用户 ${APP_USER}"
  fi

  say "3/7 安装目录与二进制"
  install -d -m 755 -o "$APP_USER" -g "$APP_USER" "$PREFIX"
  install -d -m 700 -o "$APP_USER" -g "$APP_USER" "$AUTHS"
  install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$DATA"
  install -d -m 750 -o "$APP_USER" -g "$APP_USER" "$DATA/worktrees"
  local tmpbin
  tmpbin="$(mktemp)"
  if ! fetch_binary "$tmpbin"; then
    rm -f "$tmpbin"
    die "无法获取 capy2api 二进制（网络不通，且本地没有 bin/capy2api-linux-amd64）"
  fi
  if ! is_elf "$tmpbin"; then
    rm -f "$tmpbin"
    die "获取到的文件不是有效的 Linux ELF 二进制"
  fi
  if [ -f "$BIN" ]; then
    cp -a "$BIN" "${BIN}.bak.$(date +%Y%m%d-%H%M%S)"
  fi
  install -m 755 -o root -g root "$tmpbin" "$BIN"
  rm -f "$tmpbin"
  ok "已安装 ${BIN}"

  say "4/7 生成/保留配置文件"
  local tz
  tz="$(detect_tz)"
  if [ -f "$CONF" ]; then
    ok "已存在 config.json，保留原配置与账号（不覆盖）"
  else
    local listen api_key
    api_key="${API_KEY:-sk-capy-$(rand_hex 16)}"
    if [ -n "$DOMAIN" ]; then
      listen="127.0.0.1:${DEFAULT_PORT}"
    else
      listen="${LISTEN:-0.0.0.0:${DEFAULT_PORT}}"
    fi
    write_config "$listen" "$api_key" "$tz"
    ok "已生成 config.json（时区 ${tz}，监听 ${listen}）"
  fi
  chown "$APP_USER:$APP_USER" "$PREFIX"
  chmod 600 "$CONF" 2>/dev/null || true

  say "5/7 写入 systemd 服务"
  write_unit
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  ok "服务已启动"

  say "6/7 等待服务就绪"
  if wait_health 30; then
    ok "健康检查通过"
  else
    warn "30 秒内未就绪，最近日志："
    journalctl -u "$SERVICE_NAME" -n 40 --no-pager || true
    die "服务启动失败，请根据上面的日志排查"
  fi

  say "7/7 输出接入信息"
  if [ -n "$DOMAIN" ]; then
    do_domain "$DOMAIN" || warn "域名/HTTPS 配置未完全成功，可稍后在菜单里选择「绑定域名并自动 HTTPS」重试"
  else
    local d; d="$(configured_domain)"
    if [ -n "$d" ] && systemctl is-active caddy >/dev/null 2>&1; then
      ok "检测到已有域名配置：https://${d}"
    else
      warn "尚未绑定域名：当前通过 http://服务器IP:${DEFAULT_PORT}/panel/ 访问（明文 HTTP，建议尽快绑定域名开启 HTTPS）"
    fi
  fi
  print_summary
  if [ "$(conf_get timezone)" != "$(detect_tz)" ]; then
    warn "config.json 的 api.timezone 与系统时区不一致；IP 地区与时区不一致容易触发 Capy 风控，建议改为系统时区"
  fi
}

# ---------------------------------------------------------------------------
# 域名 + Caddy 自动 HTTPS
# ---------------------------------------------------------------------------
validate_domain() {
  printf '%s' "$1" | grep -Eq '^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
}

install_caddy() {
  command -v caddy >/dev/null 2>&1 && return 0
  say "安装 Caddy（官方源）"
  case "$PKG" in
    apt)
      pkg_install debian-keyring debian-archive-keyring apt-transport-https curl gnupg
      curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
      curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
        > /etc/apt/sources.list.d/caddy-stable.list
      chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
      wait_dpkg
      apt-get update -qq
      wait_dpkg
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq caddy
      ;;
    dnf|yum)
      "$PKG" install -y -q 'dnf-command(copr)' >/dev/null 2>&1 || true
      dnf copr enable -y @caddy/caddy >/dev/null 2>&1 || true
      "$PKG" install -y -q caddy
      ;;
    *)
      die "无法自动安装 Caddy，请手动安装后重试"
      ;;
  esac
  command -v caddy >/dev/null 2>&1 || die "Caddy 安装失败，请检查网络后重试"
  ok "Caddy 已安装：$(caddy version 2>/dev/null | head -1)"
}

do_domain() {
  local domain="${1:-}" port cf i
  require_root
  detect_os
  ensure_curl
  if ! validate_domain "$domain"; then
    die "域名格式不正确：${domain:-<空>}（例：api.example.com）"
  fi
  say "配置域名与 HTTPS：${domain}"
  install_caddy

  port="$(conf_listen_port)"; port="${port:-$DEFAULT_PORT}"
  if [ -f "$CONF" ]; then
    set_listen "127.0.0.1:${port}"
    systemctl restart "$SERVICE_NAME" 2>/dev/null || true
    wait_health 15 || warn "重启后健康检查未通过，请查看日志：journalctl -u ${SERVICE_NAME} -n 30"
  fi

  cf="/etc/caddy/Caddyfile"
  if [ -f "$cf" ]; then
    cp -a "$cf" "${cf}.bak.$(date +%Y%m%d-%H%M%S)"
  fi
  cat > "$cf" <<EOF
${domain} {
	reverse_proxy 127.0.0.1:${port}
}
EOF
  if ! caddy validate --config "$cf" --adapter caddyfile >/dev/null 2>&1; then
    caddy validate --config "$cf" --adapter caddyfile || true
    die "Caddyfile 校验失败"
  fi
  systemctl enable caddy >/dev/null 2>&1 || true
  systemctl reload caddy 2>/dev/null || systemctl restart caddy
  ok "Caddy 已加载：${domain} -> 127.0.0.1:${port}"

  if ! getent hosts "$domain" >/dev/null 2>&1; then
    warn "域名 ${domain} 目前没有解析记录：请到 DNS 服务商添加 A 记录指向本机公网 IP"
    warn "解析生效后 Caddy 会自动重试签发证书（journalctl -u caddy -f 可查看）"
    return 1
  fi
  info "等待 HTTPS 证书自动签发（最多 90 秒）..."
  for ((i = 1; i <= 90; i++)); do
    if curl -fsS --max-time 4 "https://${domain}/healthz" >/dev/null 2>&1; then
      ok "HTTPS 已生效：https://${domain}/healthz"
      return 0
    fi
    sleep 1
  done
  warn "证书尚未签发完成（首次通常 10~60 秒）。可稍后验证：curl -s https://${domain}/healthz"
  warn "排查：journalctl -u caddy -n 30 --no-pager"
  return 1
}

# ---------------------------------------------------------------------------
# 升级 / 状态 / 日志 / 重启 / 卸载
# ---------------------------------------------------------------------------
do_update() {
  require_root
  check_arch
  detect_os
  ensure_curl
  [ -f "$CONF" ] || die "尚未安装（找不到 ${CONF}），请先执行安装"
  say "升级 capy2api"
  local tmp
  tmp="$(mktemp)"
  if ! fetch_binary "$tmp"; then
    rm -f "$tmp"
    die "获取新版本失败（网络不通，且本地没有 bin/capy2api-linux-amd64）"
  fi
  if ! is_elf "$tmp"; then
    rm -f "$tmp"
    die "新二进制无效"
  fi
  if cmp -s "$tmp" "$BIN"; then
    rm -f "$tmp"
    ok "当前已是最新版本，无需升级"
    return 0
  fi
  cp -a "$BIN" "${BIN}.bak.$(date +%Y%m%d-%H%M%S)"
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  install -m 755 -o root -g root "$tmp" "$BIN"
  rm -f "$tmp"
  systemctl start "$SERVICE_NAME"
  if wait_health 30; then
    ok "升级完成，健康检查通过"
    print_summary
  else
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager || true
    die "升级后服务未就绪，旧版已备份为 ${BIN}.bak.*"
  fi
}

do_status() {
  require_root
  [ -f "$CONF" ] || die "尚未安装（找不到 ${CONF}）"
  say "服务状态：${SERVICE_NAME}"
  systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | sed -n '1,12p' || true
  hr
  local port d
  port="$(conf_listen_port)"; port="${port:-$DEFAULT_PORT}"
  info "健康检查：$(curl -s --max-time 3 "http://127.0.0.1:${port}/healthz" 2>/dev/null || echo '无响应')"
  info "监听端口："
  ss -ltnp 2>/dev/null | grep -E ":(${port}|80|443)[[:space:]]" || true
  d="$(configured_domain)"
  if [ -n "$d" ]; then
    info "域名：https://${d}  （Caddy: $(systemctl is-active caddy 2>/dev/null || echo unknown)）"
  fi
  info "账号文件：$(ls -1 "$AUTHS" 2>/dev/null | wc -l | tr -d ' ') 个"
  info "时区：config=$(conf_get timezone)  系统=$(detect_tz)"
}

do_logs() {
  require_root
  journalctl -u "$SERVICE_NAME" -n "${1:-80}" --no-pager || true
}

do_restart() {
  require_root
  say "重启 ${SERVICE_NAME}"
  systemctl restart "$SERVICE_NAME"
  if wait_health 20; then
    ok "已重启，健康检查通过"
  else
    warn "重启后健康检查未通过"
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager || true
  fi
}

do_info() {
  [ -f "$CONF" ] || die "尚未安装（找不到 ${CONF}）"
  print_summary
}

do_uninstall() {
  require_root
  local ans=""
  if [ "$ASSUME_YES" != "1" ]; then
    warn "将停止并删除服务 ${SERVICE_NAME}、systemd unit 以及目录 ${PREFIX}（含账号与配置）"
    printf '  确认卸载请输入 yes：'
    read -r ans || ans=""
    if [ "$ans" != "yes" ]; then
      info "已取消"
      return 0
    fi
  fi
  systemctl disable --now "$SERVICE_NAME" 2>/dev/null || true
  rm -f "$UNIT"
  systemctl daemon-reload || true
  rm -rf "$PREFIX"
  ok "已卸载 ${SERVICE_NAME}（Caddy 与 /etc/caddy/Caddyfile 未改动，如需清理请手动处理）"
}

# ---------------------------------------------------------------------------
# 交互式菜单
# ---------------------------------------------------------------------------
interactive_install() {
  do_install || return 1
  if [ -z "$(configured_domain)" ]; then
    if ask_yn "是否现在绑定域名并自动开启 HTTPS"; then
      local dom=""
      printf '  请输入域名（例：api.example.com）: '
      read -r dom || dom=""
      dom="$(printf '%s' "$dom" | tr -d '[:space:]')"
      if [ -n "$dom" ]; then
        DOMAIN="$dom"
        do_domain "$dom" || true
        print_summary
      else
        info "未输入域名，已跳过"
      fi
    fi
  fi
}

interactive_domain() {
  local dom="" cur
  cur="$(configured_domain)"
  if [ -n "$cur" ]; then
    info "当前已绑定域名：${cur}"
  fi
  printf '  请输入要绑定的域名（例：api.example.com）: '
  read -r dom || dom=""
  dom="$(printf '%s' "$dom" | tr -d '[:space:]')"
  if [ -z "$dom" ]; then
    info "已取消"
    return 0
  fi
  DOMAIN="$dom"
  do_domain "$dom" || true
  print_summary
}

menu() {
  require_root
  detect_os
  local choice="" _
  while true; do
    banner
    printf '  %s1%s) 一键安装 / 修复安装（保留账号与配置）\n' "$CYN$B" "$R"
    printf '  %s2%s) 升级到最新版本\n' "$CYN$B" "$R"
    printf '  %s3%s) 绑定域名并自动开启 HTTPS\n' "$CYN$B" "$R"
    printf '  %s4%s) 查看运行状态\n' "$CYN$B" "$R"
    printf '  %s5%s) 查看最近日志\n' "$CYN$B" "$R"
    printf '  %s6%s) 重启服务\n' "$CYN$B" "$R"
    printf '  %s7%s) 显示面板地址与 API Key\n' "$CYN$B" "$R"
    printf '  %s8%s) 卸载\n' "$CYN$B" "$R"
    printf '  %s0%s) 退出\n' "$CYN$B" "$R"
    printf '\n  请选择 [0-8]: '
    read -r choice || choice="0"
    printf '\n'
    case "$choice" in
      1) interactive_install ;;
      2) do_update ;;
      3) interactive_domain ;;
      4) do_status ;;
      5) do_logs ;;
      6) do_restart ;;
      7) do_info ;;
      8) do_uninstall ;;
      0|q|Q) printf '  再见！\n'; exit 0 ;;
      *) warn "无效选择：${choice}" ;;
    esac
    printf '\n'
    read -r -p "  按回车返回菜单..." _ || true
  done
}

# ---------------------------------------------------------------------------
# 用法与入口
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
capy2api 一键部署管理脚本 v${VERSION}

用法：
  sudo bash install.sh                        交互式菜单（可视化）
  sudo bash install.sh install [选项]         直接安装（可重复执行，保留账号与配置）
  sudo bash install.sh update                 升级到最新版本
  sudo bash install.sh domain <域名>          绑定域名并自动 HTTPS
  sudo bash install.sh status                 查看运行状态
  sudo bash install.sh logs [行数]            查看最近日志（默认 80 行）
  sudo bash install.sh restart                重启服务
  sudo bash install.sh info                   显示面板地址与 API Key
  sudo bash install.sh uninstall              卸载

一键命令（无需先下载）：
  curl -fsSL ${RAW_BASE}/install.sh | sudo bash
  curl -fsSL ${RAW_BASE}/install.sh | sudo bash -s -- --auto --domain api.example.com

选项：
  --auto, -y          非交互一键安装（等价于 install）
  --domain <域名>     安装时同时绑定域名并自动申请 HTTPS 证书
  --listen <地址>     监听地址（默认：有域名 127.0.0.1:8791，无域名 0.0.0.0:8791）
  --port <端口>       内部端口（默认 8791）
  --api-key <key>     指定主 API Key（默认随机生成 sk-capy-...）
  --prefix <目录>     安装目录（默认 /opt/capy2api）
  --version           显示版本
  -h, --help          显示帮助

环境变量：CAPY_PREFIX  CAPY_PORT  CAPY_DOMAIN  CAPY_SERVICE  CAPY_RAW_BASE
EOF
}

# 无参数且从管道运行时，尝试接回终端以显示可视化菜单；接不回则走一键安装
if [ $# -eq 0 ] && [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
  exec </dev/tty
fi

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --version) printf 'capy2api-deploy %s\n' "$VERSION"; exit 0 ;;
    -y|--auto|--yes) ASSUME_YES=1; [ -z "$COMMAND" ] && COMMAND="install"; shift ;;
    --domain)
      DOMAIN="${2:-}"; [ -n "$DOMAIN" ] || die "--domain 需要参数"
      shift 2 ;;
    --domain=*) DOMAIN="${1#*=}"; shift ;;
    --listen)
      LISTEN="${2:-}"; [ -n "$LISTEN" ] || die "--listen 需要参数"
      shift 2 ;;
    --port)
      DEFAULT_PORT="${2:-}"; [ -n "$DEFAULT_PORT" ] || die "--port 需要参数"
      shift 2 ;;
    --api-key)
      API_KEY="${2:-}"; [ -n "$API_KEY" ] || die "--api-key 需要参数"
      shift 2 ;;
    --prefix)
      [ -n "${2:-}" ] || die "--prefix 需要参数"
      set_prefix "$2"; shift 2 ;;
    install|update|domain|status|logs|restart|info|uninstall|menu) COMMAND="$1"; shift ;;
    -*) die "未知选项：$1（--help 查看用法）" ;;
    *)
      if [ "$COMMAND" = "domain" ] && [ -z "$DOMAIN" ]; then
        DOMAIN="$1"; shift
      elif [ "$COMMAND" = "logs" ]; then
        LOG_LINES="$1"; shift
      else
        die "未知参数：$1（--help 查看用法）"
      fi
      ;;
  esac
done

if [ -z "$COMMAND" ]; then
  if [ -t 0 ] && [ -t 1 ]; then
    COMMAND="menu"
  else
    COMMAND="install"
  fi
fi

case "$COMMAND" in
  menu) menu ;;
  install) do_install ;;
  update) do_update ;;
  domain)
    [ -n "$DOMAIN" ] || die "用法：sudo bash install.sh domain <域名>"
    do_domain "$DOMAIN" || true
    print_summary ;;
  status) do_status ;;
  logs) do_logs "${LOG_LINES:-80}" ;;
  restart) do_restart ;;
  info) do_info ;;
  uninstall) do_uninstall ;;
  *) die "未知命令：$COMMAND（--help 查看用法）" ;;
esac
