#!/bin/bash
# SOCKS5 + L2TP/IPsec 集成安装脚本（透明版，内容全可查）
# 用法：
#   改下面 ★★★ 六处，root 执行：
#     bash sk5-l2tp-集成版.sh          # 两个都装
#     bash sk5-l2tp-集成版.sh socks5   # 只装 SOCKS5
#     bash sk5-l2tp-集成版.sh l2tp     # 只装 L2TP
#     bash sk5-l2tp-集成版.sh uninstall
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a UCF_FORCE_CONFFOLD=1

# ================= ★★★ 在这里填写 =================
socks_port="在这里填SK5端口"                    # ★★★ SOCKS5 端口 ★★★
socks_user="在这里填SK5用户名"       # ★★★ SOCKS5 用户名 ★★★
socks_pass="在这里填SK5密码"         # ★★★ SOCKS5 密码 ★★★
l2tp_user="在这里填L2TP用户名"       # ★★★ L2TP 用户名 ★★★
l2tp_pass="在这里填L2TP密码"         # ★★★ L2TP 密码 ★★★
vpn_psk="在这里填预共享密钥"         # ★★★ L2TP 预共享密钥 PSK ★★★
# L2TP 多用户（同一公网 IP，不同用户名连不同出口；留空=只用上面单个账号）
# 两种连法都行：连主IP+不同用户名，或连出口IP本身+对应用户名；入口IP不影响出口，出口只认用户名
# 格式每行一个: "出口公网IP/用户名/密码"  例: "203.25.214.250/ace1/123" "36.111.71.97/ace2/123"
l2tp_users=()
# ==================================================

vpn_net="10.10.10.0/24"
vpn_gw="10.10.10.1"
vpn_range="10.10.10.10-10.10.10.100"
MODE="${1:-all}"

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }

# ---------- 卸载 ----------
if [ "$MODE" = "uninstall" ]; then
  systemctl disable --now xray-socks strongswan xl2tpd 2>/dev/null || true
  rm -f /etc/systemd/system/xray-socks.service /etc/xray/config.json
  systemctl daemon-reload
  echo "已卸载 SOCKS5 与 L2TP 服务（软件包保留）"
  exit 0
fi


# 探测某内网 IP 的公网出口：双源重试，防单源超时漏检
detect_pub() {
  local priv="$1" pub="" src
  for src in "https://api.ip.sb/ip" "https://ipinfo.io/ip" "https://api.ipify.org"; do
    pub=$(curl -s --connect-timeout 3 --max-time 6 --interface "$priv" "$src" 2>/dev/null | tr -d ' \n\r' || true)
    if echo "$pub" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then echo "$pub"; return 0; fi
  done
  return 1
}

# 自定义输入：逐字读取，退格(DEL/BS两种码)、Ctrl+U清空、Ctrl+C退出都认，不依赖终端设置
ask() {
  local prompt="$1" var="$2" input="" ch
  printf '%s' "$prompt"
  local old_stty; old_stty=$(stty -g 2>/dev/null || true)
  stty -echo -icanon min 1 time 0 2>/dev/null || true
  while IFS= read -r -n1 ch; do
    case "$ch" in
      ''|$'\n'|$'\r') printf '\n'; break ;;
      $'\x7f'|$'\x08')
        if [ -n "$input" ]; then input="${input%?}"; printf '\b \b'; fi ;;
      $'\x15')
        while [ -n "$input" ]; do input="${input%?}"; printf '\b \b'; done ;;
      $'\x03') stty "$old_stty" 2>/dev/null || true; printf '\n'; exit 130 ;;
      $'\x1b') read -r -n2 -t 0.05 _esc || true ;;
      *) input+="$ch"; printf '%s' "$ch" ;;
    esac
  done
  stty "$old_stty" 2>/dev/null || true
  printf -v "$var" '%s' "$input"
}

# ---------- 选择安装模式（无参数时菜单选择） ----------
if [ -t 0 ] && [ -z "${1:-}" ]; then
  echo "请选择安装模式："
  echo "  1. 只装 SOCKS5 (SK5)"
  echo "  2. 只装 L2TP"
  echo "  3. 两个都装（默认）"
  ask "输入 1/2/3（直接回车=3）: " _mode_sel
  case "$_mode_sel" in
    1) MODE="socks5" ;;
    2) MODE="l2tp" ;;
    3|"") MODE="all" ;;
    *) echo "输入无效，按两个都装"; MODE="all" ;;
  esac
  echo "已选择: $MODE"
  echo "----------------------------------------"
fi

# ---------- 运行时自定义（直接回车用上面填的默认值） ----------
if [ -t 0 ] && [ "$MODE" != "uninstall" ]; then
  echo "自定义设置（直接回车保持默认，填错按退格删、Ctrl+U 清空整行）："
  if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
    ask "SOCKS5 端口 [$socks_port]: " _in; [ -n "$_in" ] && socks_port="$_in"
    ask "SOCKS5 用户名 [$socks_user]: " _in; [ -n "$_in" ] && socks_user="$_in"
    ask "SOCKS5 密码 [$socks_pass]: " _in; [ -n "$_in" ] && socks_pass="$_in"
  fi
  if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
    ask "L2TP 用户名 [$l2tp_user]: " _in; [ -n "$_in" ] && l2tp_user="$_in"
    ask "L2TP 密码 [$l2tp_pass]: " _in; [ -n "$_in" ] && l2tp_pass="$_in"
    ask "L2TP 预共享密钥 [$vpn_psk]: " _in; [ -n "$_in" ] && vpn_psk="$_in"
    echo "L2TP 多用户（同一公网 IP 不同用户名走不同出口，直接回车结束添加）："
    echo "  格式: 出口公网IP/用户名/密码  例: 203.25.214.250/ace1/123"
    while true; do
      ask "  添加用户（回车结束）: " _u
      [ -z "$_u" ] && break
      l2tp_users+=("$_u")
    done
  fi
  echo "----------------------------------------"
fi

if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
  [ "$socks_user" != "在这里填SK5用户名" ] || { echo "先填 SOCKS5 用户名"; exit 1; }
  [ "$socks_pass" != "在这里填SK5密码" ] || { echo "先填 SOCKS5 密码"; exit 1; }
fi

if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
  [ "$l2tp_user" != "在这里填L2TP用户名" ] || { echo "先填 L2TP 用户名"; exit 1; }
  [ "$l2tp_pass" != "在这里填L2TP密码" ] || { echo "先填 L2TP 密码"; exit 1; }
  [ "$vpn_psk" != "在这里填预共享密钥" ] || { echo "先填预共享密钥 PSK"; exit 1; }
fi

pub_ip=$(curl -s --max-time 5 https://api.ip.sb/ip || true)
[ -n "$pub_ip" ] || pub_ip=$(hostname -I | awk '{print $1}')
iface=$(ip route show default | awk '{print $5; exit}')
echo "公网 IP: $pub_ip  默认网卡: $iface  模式: $MODE"

# ============================================================
install_socks5() {
  echo "========== 安装 SOCKS5 =========="
  for cmd in curl systemctl python3; do
    command -v "$cmd" >/dev/null || { echo "需要 $cmd"; exit 1; }
  done
  if ! command -v xray >/dev/null && [ ! -x /usr/local/bin/xray ]; then
    echo "安装 Xray（优先国内镜像直下本体，快）..."
    case "$(uname -m)" in
      x86_64|amd64) _arch="64" ;;
      aarch64|arm64) _arch="arm64-v8a" ;;
      *) _arch="64" ;;
    esac
    _ver="v26.12.22"
    _zip="/tmp/Xray-linux-${_arch}.zip"
    _dl=0
    # 三个源并行竞速，谁先下完用谁，慢源自动淘汰
    rm -f /tmp/xray-dl-*.zip
    _pids=""
    _i=0
    for _src in \
      "https://gh-proxy.com/https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip" \
      "https://ghfast.top/https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip" \
      "https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip"; do
      _i=$((_i+1))
      curl -fsL --connect-timeout 8 --max-time 600 -o "/tmp/xray-dl-${_i}.zip" "$_src" 2>/dev/null &
      _pids="$_pids $!"
    done
    echo "  三源并行下载竞速中..."
    while [ "$_dl" = 0 ]; do
      _alive=0
      for _p in $_pids; do kill -0 "$_p" 2>/dev/null && _alive=1; done
      for _f in /tmp/xray-dl-*.zip; do
        [ -f "$_f" ] || continue
        if python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1])" "$_f" 2>/dev/null; then
          cp "$_f" "$_zip"; _dl=1; break
        fi
      done
      [ "$_dl" = 1 ] && break
      [ "$_alive" = 0 ] && break
      sleep 1
    done
    for _p in $_pids; do kill "$_p" 2>/dev/null || true; done
    rm -f /tmp/xray-dl-*.zip
    if [ "$_dl" = 1 ]; then
      rm -rf /tmp/xray-unzip && mkdir -p /tmp/xray-unzip
      python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$_zip" /tmp/xray-unzip && install -m 755 /tmp/xray-unzip/xray /usr/local/bin/xray
      mkdir -p /usr/local/share/xray
      cp -f /tmp/xray-unzip/*.dat /usr/local/share/xray/ 2>/dev/null || true
      rm -rf /tmp/xray-unzip "$_zip"
    fi
    if ! command -v xray >/dev/null && [ ! -x /usr/local/bin/xray ]; then
      echo "错误: Xray 下载失败（国内网络连不上 GitHub 及镜像）。稍后再试。"
      exit 1
    fi
    echo "Xray 安装完成"
  fi
  XRAY_BIN="$(command -v xray || echo /usr/local/bin/xray)"
  "$XRAY_BIN" version | head -1 || true

  mapfile -t bind_ips < <(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' || true)
  [ ${#bind_ips[@]} -gt 0 ] || { echo "没探测到内网 IP"; exit 1; }
  echo "绑定内网 IP: ${bind_ips[*]}"

  mkdir -p /etc/xray
  [ -f /etc/xray/config.json ] && cp /etc/xray/config.json "/etc/xray/config.json.bak.$(date +%Y%m%d%H%M%S)"
  python3 - "$socks_port" "$socks_user" "$socks_pass" "${bind_ips[@]}" <<'PY' > /etc/xray/config.json.tmp
import json, sys
port, user, pw, ips = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
cfg = {"log": {"loglevel": "warning"}, "inbounds": [], "outbounds": [], "routing": {"rules": []}}
for i, ip in enumerate(ips, 1):
    cfg["inbounds"].append({
        "listen": ip, "port": port, "protocol": "socks", "tag": f"in-{i}",
        "settings": {"auth": "password", "udp": True,
                     "accounts": [{"user": user, "pass": pw}]}
    })
    cfg["outbounds"].append({"protocol": "freedom", "tag": f"out-{i}", "sendThrough": ip})
    cfg["routing"]["rules"].append({"type": "field", "inboundTag": [f"in-{i}"], "outboundTag": f"out-{i}"})
print(json.dumps(cfg, indent=2))
PY
  mv /etc/xray/config.json.tmp /etc/xray/config.json
  chmod 600 /etc/xray/config.json
  "$XRAY_BIN" run -test -c /etc/xray/config.json

  cat > /etc/systemd/system/xray-socks.service <<EOF
[Unit]
Description=Xray SOCKS5 Proxy
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$XRAY_BIN run -c /etc/xray/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable xray-socks >/dev/null
  systemctl restart xray-socks
  sleep 1
  systemctl is-active --quiet xray-socks || { journalctl -u xray-socks -n 30 --no-pager; exit 1; }
  echo "SOCKS5 服务运行中"

  echo "自动检测公网 IP..."
  SOCKS_LIST=""
  for ip in "${bind_ips[@]}"; do
    pub=$(detect_pub "$ip" || true)
    if [ -n "$pub" ]; then
      echo "内网 $ip -> 公网 $pub"
      SOCKS_LIST="${SOCKS_LIST}${pub}:$socks_port:$socks_user:$socks_pass
"
    else
      echo "内网 $ip -> 公网检测失败（查云控制台 EIP 绑定）"
    fi
  done
}

# ============================================================
install_l2tp() {
  echo "========== 安装 L2TP/IPsec =========="
  if command -v ipsec >/dev/null && command -v xl2tpd >/dev/null && command -v pppd >/dev/null; then
    echo "strongSwan/xl2tpd/ppp 已装，跳过装包"
  elif command -v apt-get >/dev/null; then
    apt-get install -y -qq -o Dpkg::Options::="--force-confold" strongswan xl2tpd ppp iptables 2>/dev/null \
      || { apt-get update -qq && apt-get install -y -qq -o Dpkg::Options::="--force-confold" strongswan xl2tpd ppp iptables; }
  elif command -v dnf >/dev/null; then
    dnf install -y -q strongswan xl2tpd ppp iptables 2>/dev/null \
      || { dnf install -y -q epel-release || true; dnf install -y -q strongswan xl2tpd ppp iptables; }
  elif command -v yum >/dev/null; then
    yum install -y -q strongswan xl2tpd ppp iptables 2>/dev/null \
      || { yum install -y -q epel-release || true; yum install -y -q strongswan xl2tpd ppp iptables; }
  else
    echo "不支持的系统（需要 apt/yum/dnf）"; exit 1
  fi

  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  grep -q '^net.ipv4.ip_forward' /etc/sysctl.conf 2>/dev/null \
    && sed -i 's/^net.ipv4.ip_forward.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf \
    || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
  for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f" 2>/dev/null || true; done

  [ -f /etc/ipsec.conf ] && cp /etc/ipsec.conf "/etc/ipsec.conf.bak.$(date +%Y%m%d%H%M%S)"
  # 每个内网 IP 生成一条 conn：left=%any 在多 IP 机器上只绑默认 IP，
  # 连其他 IP 会报 no IKE config found，必须逐 IP 写 left
  mapfile -t _priv_ips < <(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' || true)
  {
    cat <<'HDR'
config setup
    charondebug="ike 1, knl 1, cfg 0"
    uniqueids=no
    virtual_private=%v4:10.0.0.0/8,%v4:192.168.0.0/16,%v4:172.16.0.0/12

conn %default
    ikelifetime=60m
    keylife=20m
    rekeymargin=3m
    keyingtries=1
    keyexchange=ikev1
    authby=secret

HDR
    _n=0
    for _lip in "${_priv_ips[@]}"; do
      _n=$((_n+1))
      cat <<CONN
conn L2TP-PSK-$_n
    keyexchange=ikev1
    authby=secret
    auto=add
    rekey=no
    type=transport
    left=$_lip
    leftid=%any
    leftprotoport=17/1701
    right=%any
    rightid=%any
    rightprotoport=17/%any
    sha2-truncbug=yes
    fragmentation=yes
    mobike=no
    compress=no
    dpddelay=30
    dpdtimeout=120
    dpdaction=clear

CONN
    done
  } > /etc/ipsec.conf
  printf '%%any %%any : PSK "%s"\n' "$vpn_psk" > /etc/ipsec.secrets
  chmod 600 /etc/ipsec.secrets

  mkdir -p /etc/xl2tpd
  [ -f /etc/xl2tpd/xl2tpd.conf ] && cp /etc/xl2tpd/xl2tpd.conf "/etc/xl2tpd/xl2tpd.conf.bak.$(date +%Y%m%d%H%M%S)"
  cat > /etc/xl2tpd/xl2tpd.conf <<EOF
[global]
port = 1701
access control = no

[lns default]
ip range = $vpn_range
local ip = $vpn_gw
require chap = yes
refuse pap = yes
require authentication = yes
name = L2TP-VPN
pppoptfile = /etc/ppp/options.xl2tpd
length bit = yes
EOF

  cat > /etc/ppp/options.xl2tpd <<EOF
ipcp-accept-local
ipcp-accept-remote
ms-dns 223.5.5.5
ms-dns 8.8.8.8
noccp
auth
idle 1800
mtu 1280
mru 1280
nodefaultroute
proxyarp
EOF

  # 账号写入 chap-secrets；多用户每人固定内网 IP，配合 SNAT 走各自出口
  touch /etc/ppp/chap-secrets
  L2TP_USER_LIST=""
  if [ ${#l2tp_users[@]} -gt 0 ]; then
    idx=11
    # 先建 公网IP -> 内网IP 映射表
    declare -A pub2priv=()
    mapfile -t _all_priv < <(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' || true)
    for _priv in "${_all_priv[@]}"; do
      _pub=$(detect_pub "$_priv" || true)
      [ -n "$_pub" ] && pub2priv["$_pub"]="$_priv"
    done
    for entry in "${l2tp_users[@]}"; do
      out_pub="${entry%%/*}"; rest="${entry#*/}"; u="${rest%%/*}"; pw="${rest##*/}"
      out_ip="${pub2priv[$out_pub]:-}"
      if [ -z "$out_ip" ]; then
        echo "警告: 出口公网 IP $out_pub 没找到对应内网 IP，跳过用户 $u（检查该 IP 是否绑在这台机器）"
        continue
      fi
      fixed_ip="10.10.10.$idx"; idx=$((idx+1))
      grep -v "^$u[[:space:]]" /etc/ppp/chap-secrets > /etc/ppp/chap-secrets.tmp || true
      mv /etc/ppp/chap-secrets.tmp /etc/ppp/chap-secrets
      echo "$u L2TP-VPN $pw $fixed_ip" >> /etc/ppp/chap-secrets
      # 该用户流量 SNAT 到指定出口内网 IP（映射到对应公网 IP）
      iptables -t nat -C POSTROUTING -s "$fixed_ip" -o "$iface" -j SNAT --to-source "$out_ip" 2>/dev/null \
        || iptables -t nat -A POSTROUTING -s "$fixed_ip" -o "$iface" -j SNAT --to-source "$out_ip"
      pub_out=$(detect_pub "$out_ip" || echo "$out_ip")
      L2TP_USER_LIST="${L2TP_USER_LIST}$pub_ip/$u/$pw
"
      echo "L2TP 用户 $u -> 出口 $out_ip ($pub_out)"
    done
  else
    grep -v "^$l2tp_user[[:space:]]" /etc/ppp/chap-secrets > /etc/ppp/chap-secrets.tmp || true
    mv /etc/ppp/chap-secrets.tmp /etc/ppp/chap-secrets
    echo "$l2tp_user L2TP-VPN $l2tp_pass *" >> /etc/ppp/chap-secrets
  fi
  chmod 600 /etc/ppp/chap-secrets

  add_rule() { iptables -C "$@" 2>/dev/null || iptables -A "$@"; }
  add_rule INPUT -p udp --dport 500 -j ACCEPT
  add_rule INPUT -p udp --dport 4500 -j ACCEPT
  add_rule INPUT -p udp --dport 1701 -j ACCEPT
  add_rule FORWARD -s "$vpn_net" -j ACCEPT
  add_rule FORWARD -d "$vpn_net" -j ACCEPT
  iptables -t nat -C POSTROUTING -s "$vpn_net" -o "$iface" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "$vpn_net" -o "$iface" -j MASQUERADE
  command -v netfilter-persistent >/dev/null && netfilter-persistent save >/dev/null 2>&1 || true
  command -v iptables-save >/dev/null && iptables-save > /etc/iptables.rules 2>/dev/null || true

  # strongSwan 服务名各发行版不同：Debian/Ubuntu 叫 ipsec，CentOS 叫 strongswan
  if systemctl list-unit-files 2>/dev/null | grep -q '^strongswan\.service'; then SWAN_SVC=strongswan
  elif systemctl list-unit-files 2>/dev/null | grep -q '^ipsec\.service'; then SWAN_SVC=ipsec
  else SWAN_SVC=strongswan; fi
  systemctl enable "$SWAN_SVC" xl2tpd >/dev/null 2>&1 || true
  ipsec restart >/dev/null 2>&1 || systemctl restart "$SWAN_SVC"
  systemctl restart xl2tpd
  sleep 1
  ss -ulnp 2>/dev/null | grep -q ':500 ' && echo "strongSwan: 运行中（UDP 500/4500 监听中）" || echo "strongSwan: 未监听，查 grep -i charon /var/log/syslog"
  _conns=$(ipsec statusall 2>/dev/null | grep -c 'L2TP-PSK' || true)
  echo "已加载 L2TP 连接配置: ${_conns} 条（应等于内网 IP 数）"
  systemctl is-active --quiet xl2tpd && echo "xl2tpd: 运行中" || echo "xl2tpd: 未运行，查 journalctl -u xl2tpd"
  echo "自动检测全部公网 IP..."
  L2TP_LIST=""
  mapfile -t all_ips < <(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' || true)
  for ip in "${all_ips[@]}"; do
    pub=$(detect_pub "$ip" || true)
    [ -n "$pub" ] && L2TP_LIST="${L2TP_LIST}${pub}
"
  done
  [ -n "$L2TP_LIST" ] || L2TP_LIST="$pub_ip
"
}

# ============================================================
case "$MODE" in
  all)    install_socks5; install_l2tp ;;
  socks5) install_socks5 ;;
  l2tp)   install_l2tp ;;
  *) echo "用法: bash $0 [all|socks5|l2tp|uninstall]"; exit 1 ;;
esac

echo "========================================"
echo "安装完成，最终信息如下："
echo "----------------------------------------"
if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
  echo "【SOCKS5 节点】IP:端口:用户名:密码"
  if [ -n "${SOCKS_LIST:-}" ]; then printf "%s" "$SOCKS_LIST"; else echo "（无可用节点，查 EIP 绑定）"; fi
fi
if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
  echo "【L2TP/IPsec】"
  if [ -n "${L2TP_USER_LIST:-}" ]; then
    echo "L2TP 节点（服务器IP/用户名/密码）："
    printf "%s" "$L2TP_USER_LIST"
    echo "预共享密钥: $vpn_psk"
  else
    echo "L2TP 节点（服务器IP/用户名/密码，任选一个 IP 连接）："
    while IFS= read -r _ip; do
      [ -n "$_ip" ] && echo "$_ip/$l2tp_user/$l2tp_pass"
    done <<< "${L2TP_LIST:-$pub_ip}"
    echo "预共享密钥: $vpn_psk"
  fi
fi
echo "========================================"
echo "L2TP 两种连法: 连主IP+不同用户名，或连出口IP本身+对应用户名；入口IP不影响出口，出口只认用户名"
echo "提示: Windows 连不上先改注册表 AssumeUDPEncapsulationContextOnSendRule=2 并重启；云控制台放行 UDP 500/4500/1701"
echo "卸载: bash $0 uninstall"
