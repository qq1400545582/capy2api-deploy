#!/usr/bin/env bash
# 检查本机出口 IP 是否为「美国原生 IP」（适合 Capy 的地区要求）
# 用法： bash check-ip.sh
set -u

UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

say() { printf '\n==> %s\n' "$*"; }

say "1) 本机公网 IP"
IP="$(curl -s --max-time 8 https://ipinfo.io/ip || true)"
[ -z "$IP" ] && IP="$(curl -s --max-time 8 https://api.ipify.org || true)"
echo "IP = ${IP:-获取失败}"

say "2) 地理定位（ipinfo.io）"
curl -s --max-time 10 -A "$UA" "https://ipinfo.io/${IP}/json" 2>/dev/null; echo

say "3) 地理定位（ip.sb，含 ASN/ISP）"
curl -s --max-time 10 -A "$UA" "https://api.ip.sb/geoip/${IP}" 2>/dev/null; echo

say "4) WHOIS 注册信息（看 country / netname / org）"
if command -v whois >/dev/null 2>&1; then
  whois "$IP" 2>/dev/null | grep -iE "^(country|netname|orgname|org-name|org|descr|organization|owner)" | head -20
else
  echo "未安装 whois，执行： apt-get install -y whois   然后重跑本脚本"
fi

say "5) 结论提示"
GEO_COUNTRY="$(curl -s --max-time 10 -A "$UA" "https://ipinfo.io/${IP}/json" 2>/dev/null | sed -n 's/.*"country"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
echo "地理定位国家代码 = ${GEO_COUNTRY:-未知}"
if [ "$GEO_COUNTRY" = "US" ]; then
  echo "[OK] 地理定位在美国"
else
  echo "[注意] 地理定位不是 US，这台机器不适合跑 Capy 的 -ads 模型"
fi
echo "若上面 WHOIS 的 country 也是 US（且 org/netname 是美国本地运营商/机房），基本可判定为原生 IP；"
echo "若 WHOIS 的 country 不是 US 而地理定位是 US，则是「广播/借用 IP」，容易被风控。"
echo
echo "也可在浏览器打开 https://ping0.cc/ip/ 查看「原生 IP / 机房 IP」判定。"
