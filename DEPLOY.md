# capy2api 部署手册

面向 Linux 服务器（Ubuntu 22.04/24.04、Debian 11/12/13、Rocky/Alma/CentOS Stream、Fedora，x86_64，systemd）的部署、运维与排查说明。
脚本入口只有一个：[`install.sh`](install.sh)。

---

## 1. 部署前准备

| 项目 | 要求 |
|---|---|
| 系统 | 带 systemd 的 Linux，x86_64（脚本会检查） |
| 权限 | root（或 `sudo`） |
| 端口 | 公网放行 `80`、`443`（绑定域名时 Caddy 用）；`8791` 只监听本机，**不要**对公网开放 |
| 域名 | 一个已能改 DNS 的域名，添加 A 记录指向服务器公网 IP（例如 `api.example.com -> 1.2.3.4`） |
| 网络 | 服务器能访问 `raw.githubusercontent.com`、`api.capy.ai`、`wss://device-tunnel-production.cloud.capy.ai`、`wss://realtime-production.cloud.capy.ai` |
| 时区 | 建议服务器系统时区与机房所在国家一致（美国机房用 `America/Chicago`、`America/Los_Angeles` 等），脚本会把 `api.timezone` 设为系统时区 |

> 账号风控提醒：Capy 的 `-ads` 免费模型仅限美/加/英/澳/新/爱六国，且 IP、系统时区、账号注册地要一致。**不要**在中国 IP 上伪造美国时区头，实测会触发 `AccountSuspended`。

---

## 2. 安装

### 2.1 一键命令（推荐）

```bash
# 交互式：有终端时显示彩色菜单
curl -fsSL https://raw.githubusercontent.com/qq1400545582/capy2api-deploy/main/install.sh | sudo bash

# 全自动安装（不绑域名，监听 0.0.0.0:8791）
curl -fsSL https://raw.githubusercontent.com/qq1400545582/capy2api-deploy/main/install.sh | sudo bash -s -- --auto

# 全自动 + 域名 + 自动 HTTPS
curl -fsSL https://raw.githubusercontent.com/qq1400545582/capy2api-deploy/main/install.sh \
  | sudo bash -s -- --auto --domain api.example.com
```

### 2.2 离线部署包（可视化菜单）

```bash
# 上传 capy2api-deploy-linux-amd64.tar.gz 到服务器后：
tar -xzf capy2api-deploy-linux-amd64.tar.gz
cd capy2api-deploy
sudo bash install.sh
```

离线包内自带 `bin/capy2api-linux-amd64`，脚本会优先使用本地二进制，不依赖外网下载。

### 2.3 命令行用法

```text
sudo bash install.sh                        交互式菜单
sudo bash install.sh install [选项]         直接安装（可重复执行，保留账号与配置）
sudo bash install.sh update                 升级到最新版本
sudo bash install.sh domain <域名>          绑定域名并自动 HTTPS
sudo bash install.sh status                 查看运行状态
sudo bash install.sh logs [行数]            查看最近日志（默认 80 行）
sudo bash install.sh restart                重启服务
sudo bash install.sh info                   显示面板地址与 API Key
sudo bash install.sh uninstall              卸载
```

选项：

| 选项 | 说明 |
|---|---|
| `--auto`, `-y` | 非交互一键安装（等价于 `install`） |
| `--domain <域名>` | 安装时同时绑定域名并自动申请 HTTPS 证书 |
| `--listen <地址>` | 监听地址（默认：有域名 `127.0.0.1:8791`，无域名 `0.0.0.0:8791`） |
| `--port <端口>` | 内部端口（默认 `8791`） |
| `--api-key <key>` | 指定主 API Key（默认随机生成 `sk-capy-<32位hex>`） |
| `--prefix <目录>` | 安装目录（默认 `/opt/capy2api`） |
| `--version` / `-h` | 版本 / 帮助 |

环境变量：`CAPY_PREFIX`、`CAPY_PORT`、`CAPY_DOMAIN`、`CAPY_SERVICE`、`CAPY_RAW_BASE`（自建镜像时替换下载源）。

### 2.4 安装脚本做了什么

1. 检查 systemd、x86_64 架构，缺 `curl` 时自动安装（apt/dnf/yum 自动适配，会等待 dpkg 锁释放）
2. 创建系统用户 `capy2api`（`nologin`，无 home）
3. 建目录 `/opt/capy2api/{auths,data,data/worktrees}`，安装二进制
4. 没有 `config.json` 时生成一份：随机主 Key、`api.timezone` = 系统时区、`device_tunnel.enabled=true`、`max_prompt_chars=800000`、`first_token_timeout=120s`；**已存在则原样保留**
5. 写 `/etc/systemd/system/capy2api.service`（带 `ProtectSystem=strict` 等沙箱，`ReadWritePaths=/opt/capy2api ...`），`enable` + `restart`
6. 最多 30 秒轮询 `http://127.0.0.1:8791/healthz`
7. 指定了 `--domain` 时安装 Caddy 并写 `Caddyfile`，等待 HTTPS 生效；最后打印接入信息

---

## 3. 部署后的目录结构

```
/opt/capy2api/
├── capy2api                 # 二进制（root:root 755）
├── capy2api.bak.<时间戳>    # 升级/重装时自动备份的旧二进制
├── config.json              # 配置（capy2api:capy2api 600，含主 Key）
├── auths/                   # 已登录的 Capy 账号凭据（700，切勿泄露/提交）
├── data/
│   ├── sessions.json        # 会话粘性
│   ├── key_quota.json       # 用户 Key 月度用量（Token/费用）
│   └── worktrees/           # 设备隧道工作目录
/etc/systemd/system/capy2api.service
/etc/caddy/Caddyfile         # 绑定域名后生成
```

常用命令：

```bash
systemctl status capy2api
systemctl restart capy2api
journalctl -u capy2api -f
journalctl -u caddy -f
curl -s http://127.0.0.1:8791/healthz
```

---

## 4. 配置说明（`/opt/capy2api/config.json`）

| 字段 | 说明 |
|---|---|
| `listen` | 监听地址。绑域名时保持 `127.0.0.1:8791`，由 Caddy 对外；裸奔时 `0.0.0.0:8791` |
| `api_key` | **主 API Key**：登录面板、管理接口、`/v1/*` 都可使用。只留给自己，不要分发给用户 |
| `api_keys` | 用户 Key 列表，见第 5 节；面板「用户 API Keys」会自动维护 |
| `pricing` | 模型单价表（USD / 百万 Token），用于估算用户 Key 的月费用；未配置的模型按 $0 计 |
| `api.timezone` | 发给上游的 `x-capy-client-timezone` 头，**必须与服务器系统时区/IP 地区一致** |
| `upstream.max_prompt_chars` | 单次请求体上限（字节），默认 800000，容纳带大量工具/长系统提示的 Agent 请求 |
| `upstream.first_token_timeout` | 首 token 超时，默认 120s |
| `device_tunnel.enabled` | 服务器自己作为在线 Capy 设备，必须为 `true`，否则上游报 `This device is offline` |
| `device_tunnel.worktree_base` | 设备隧道工作目录，脚本设为 `/opt/capy2api/data/worktrees` |
| `device_tunnel.allow_bash` | 保持 `false` |
| `models.ads_only` | 只反代免费广告模型，保持 `true` |
| `api_keys[].expires_at` | RFC3339 或 `YYYY-MM-DD`，空 = 永久 |

修改 `config.json` 后执行 `systemctl restart capy2api`；在面板里改 Key 则立即生效、无需重启。

---

## 5. 用户 API Key（面板底部「用户 API Keys」）

给每个用户单独生成一把 Key，不要分发主 Key。

| 字段 | 说明 |
|---|---|
| 名称 / 备注 | 唯一，例如 `alice` |
| RPM | 每分钟请求数上限，`0` 不限（令牌桶） |
| 最大并发 | 同时进行中的请求数，`0` 不限 |
| 模型白名单 | 逗号分隔，支持通配符：`deepseek/*,zai/*,particle/*`；留空 = 全部 |
| 每月 Token 上限 | 每月（自然月）计费 Token（输入+输出）上限，`0` 不限 |
| 每月费用上限 USD | 按 `pricing` 估算的每月费用上限，`0` 不限 |
| 有效期至 | 到点后自动拒绝，留空 = 永久 |

行为说明：

- 点「生成用户 Key」后自动生成 `sk-capy-u-<36位hex>` 并复制到剪贴板；**完整 Key 只在生成时显示一次**，之后面板只显示掩码（`sk-c…abcd`）。遗失请删除后重新生成。
- 每个用户卡片支持：复制接入信息、启用/禁用、删除，并显示本月 Token/费用进度条、请求数、拒绝数、完成数、成功率、平均耗时。
- 超额或过期时返回 `429`：
  - `key_expired`：已过期
  - `quota_exceeded`：本月配额用尽，`Retry-After` 指向下月 1 日
  - `rate_limit_exceeded` / `concurrency_limit_exceeded`：RPM 或并发超限
- 月度计数器按自然月自动重置（惰性滚动），并每 5 秒/退出时持久化到 `data/key_quota.json`（以 Key 的 SHA-256 为索引，改名不丢用量，轮换密钥则重新计）。
- 面板不返回完整密钥（安全要求），保存时 Key 留空表示保持原值。

也可以手动编辑 `config.json` 的 `api_keys`（格式见 `deploy/config.example.json`）：

```json
{
  "name": "alice",
  "key": "sk-capy-u-xxxxxxxx",
  "rpm": 60,
  "max_concurrent": 4,
  "models": ["deepseek/*", "zai/*", "particle/*"],
  "disabled": false,
  "monthly_tokens": 50000000,
  "monthly_cost_usd": 5,
  "expires_at": "2027-01-01T00:00:00Z"
}
```

---

## 6. 域名与 HTTPS

- 在 DNS 服务商添加 **A 记录**：主机记录 `api`（或 `@` 表示根域），值 = 服务器公网 IP，TTL 默认即可
- 云服务器安全组/防火墙放行 `80`、`443`
- 执行 `sudo bash install.sh domain api.example.com`（或菜单 3）
- 脚本写入 `/etc/caddy/Caddyfile`：

  ```caddyfile
  api.example.com {
      reverse_proxy 127.0.0.1:8791
  }
  ```

- Caddy 会自动申请并续期 Let's Encrypt 证书；解析生效后 10~60 秒可访问 `https://api.example.com/healthz`
- 查看证书日志：`journalctl -u caddy -n 50 --no-pager`；解析未生效时 Caddy 会持续重试
- 已有旧 Caddyfile 会被备份为 `/etc/caddy/Caddyfile.bak.<时间戳>`（脚本只管理一个站点，若同机还有其它站点请手动合并）

验证：

```bash
curl -s https://api.example.com/healthz
curl -s -H "Authorization: Bearer <主Key>" https://api.example.com/panel/api/overview | head -c 300
```

---

## 7. 客户端接入

| 客户端 | Base URL | 模型名 |
|---|---|---|
| OpenAI 兼容（WorkBuddy、Cherry Studio、NextChat…） | `https://api.example.com/v1` | 模型 ID，如 `particle/particle-1`、`deepseek/deepseek-v4.1-flash-1214-ads` |
| Anthropic 兼容（Claude Code、Anthropic SDK） | `https://api.example.com`（不带 `/v1`，实际请求 `/v1/messages`） | 同上 |

- 模型名必须填**模型 ID**，填显示名会被网关以 `model_not_allowed` 拒绝
- 可用模型以 `GET /v1/models` 为准（随账号可用模型变化）
- 美国 IP 下可用 `deepseek/deepseek-v4.1-flash-1214-ads`、`zai/glm-5.3-flash-ads` 等 `-ads` 模型；`particle/particle-1` 不限地区

---

## 8. 备份、恢复与升级

```bash
# 备份（含账号、配置、用户 Key 用量）
tar -czf capy2api-backup-$(date +%Y%m%d).tar.gz -C /opt capy2api

# 恢复
systemctl stop capy2api
rm -rf /opt/capy2api && tar -xzf capy2api-backup-YYYYMMDD.tar.gz -C /opt
chown -R capy2api:capy2api /opt/capy2api
systemctl start capy2api

# 升级（自动备份旧二进制为 capy2api.bak.<时间戳>）
sudo bash install.sh update

# 回滚
systemctl stop capy2api
cp -a /opt/capy2api/capy2api.bak.<时间戳> /opt/capy2api/capy2api
systemctl start capy2api
```

`auths/`、`config.json`、`data/` 含账号凭据与密钥，**不要**提交到任何 Git 仓库或公开分享。

---

## 9. 故障排查

| 现象 | 排查 / 处理 |
|---|---|
| `curl ... \| sudo bash` 卡住或菜单不显示 | 无终端环境会走非交互安装；要菜单请先下载：`curl -fsSL <raw>/install.sh -o install.sh && sudo bash install.sh` |
| 1 核机器安装 Caddy 很慢 / `Could not get lock /var/lib/dpkg/lock-frontend` | 脚本会自动等待锁释放；若被中断的 apt 残留，等它结束或 `ps aux \| grep apt` 确认无进程后重试 |
| `https://域名/healthz` 打不开 | 确认 DNS 已解析（`getent hosts 域名`）、安全组放行 80/443、`systemctl status caddy`、`journalctl -u caddy -n 50` |
| 面板/接口 502 | `systemctl status capy2api`；`curl -s http://127.0.0.1:8791/healthz`；看 `journalctl -u capy2api -n 50` |
| 面板登录提示"密码不正确" | 那是 Capy 账号密码错误（Clerk 拒绝），改用「发送验证码」登录 |
| 调用报 `This device is offline` | `config.json` 中 `device_tunnel.enabled` 必须为 `true`，并重启；面板确认账号「设备在线」 |
| `-ads` 模型一直无响应直到超时 | 出口 IP 不在美/加/英/澳/新/爱六国；用 `bash deploy/check-ip.sh` 检查出口 IP 归属 |
| 上游 `401` / `403 capy/AccountSuspended` | 账号被风控停用（常见原因：IP 国家与时区不一致、频繁切换地区）。换新账号重新登录，保持 IP/时区/账号一致 |
| 请求体过大 `exceed upstream.max_prompt_chars` | 调大 `upstream.max_prompt_chars`（默认 800000）后重启 |
| 返回 `model_not_allowed` | 客户端填了模型显示名，改成模型 ID |
| 用户 Key 返回 `quota_exceeded` / `key_expired` | 面板里调高月额度/延长有效期，或重新生成 Key |
| 保存 Key 报 `read-only file system` | `/opt/capy2api` 父目录必须对 `capy2api` 可写（`chown capy2api:capy2api /opt/capy2api`）；脚本已处理 |
| 面板里「接入地址」显示的不是你的域名 | 地址按浏览器当前访问的 `origin` 生成，用域名访问面板即可正确显示 |

自查出口 IP 是否原生：

```bash
bash deploy/check-ip.sh
```

---

## 10. 卸载

```bash
sudo bash install.sh uninstall      # 交互确认；非交互加 --yes
```

会停止并删除 `capy2api` 服务、systemd unit 与 `/opt/capy2api`。Caddy 与 `/etc/caddy/Caddyfile` 不会自动删除，需要时手动清理：

```bash
rm -f /etc/caddy/Caddyfile.bak.*    # 可选
systemctl disable --now caddy       # 可选
```

---

## 11. 从源码编译

需要 Go 1.23+（本仓库用 go1.25.5 构建）：

```bash
# Linux amd64 静态二进制（用于服务器）
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
  -ldflags "-s -w -X main.appVersion=v0.1.0" -o bin/capy2api-linux-amd64 ./cmd/server

# Windows 本地版
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath \
  -ldflags "-s -w -X main.appVersion=v0.1.0" -o capy2api.exe ./cmd/server

# 单元测试
go test ./...
```

---

## 12. 安全建议

- 主 Key 曾出现在聊天/截图里就应更换：改 `config.json` 的 `api_key` 后重启，并同步更新面板登录与自己的客户端配置
- 对外只分发「用户 API Keys」，按需设 RPM/并发/额度/有效期，可随时禁用或删除
- 服务器使用 SSH 密钥登录、关闭密码登录，修改默认 root 密码
- 8791 不要对公网开放；绑域名后由 Caddy 提供 HTTPS
- 定期备份 `/opt/capy2api`，但不要把备份或 `auths/` 上传到公开仓库
