#!/bin/bash
# SOCKS5 + L2TP/IPsec 一键脚本（透明版，内容全可查）
# 菜单选择: 1=只装SK5  2=只装L2TP  3=两个都装
# 除端口/用户名/密码/预共享密钥外全程自动化
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a UCF_FORCE_CONFFOLD=1

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }
MODE="${1:-}"

# ---------- 工具函数 ----------
# 逐字输入：退格(DEL/BS)、Ctrl+U清空、Ctrl+C退出都认
ask() {
  local prompt="$1" var="$2" input="" ch
  printf '%s' "$prompt"
  local old_stty; old_stty=$(stty -g 2>/dev/null || true)
  stty -echo -icanon min 1 time 0 2>/dev/null || true
  while IFS= read -r -n1 ch; do
    case "$ch" in
      ''|$'\n'|$'\r') printf '\n'; break ;;
      $'\x7f'|$'\x08') if [ -n "$input" ]; then input="${input%?}"; printf '\b \b'; fi ;;
      $'\x15') while [ -n "$input" ]; do input="${input%?}"; printf '\b \b'; done ;;
      $'\x03') stty "$old_stty" 2>/dev/null || true; printf '\n'; exit 130 ;;
      $'\x1b') read -r -n2 -t 0.05 _esc || true ;;
      *) input+="$ch"; printf '%s' "$ch" ;;
    esac
  done
  stty "$old_stty" 2>/dev/null || true
  printf -v "$var" '%s' "$input"
}

# 探测某内网IP的公网出口：三源重试
detect_pub() {
  local priv="$1" pub="" src
  for src in "https://api.ip.sb/ip" "https://ipinfo.io/ip" "https://api.ipify.org"; do
    pub=$(curl -s --connect-timeout 3 --max-time 6 --interface "$priv" "$src" 2>/dev/null | tr -d ' \n\r' || true)
    if echo "$pub" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then echo "$pub"; return 0; fi
  done
  return 1
}

# 主内网IP：取默认路由源地址，网段前三段自动识别，子网IP固定 .11-.19
IFACE=$(ip route show default | awk '{print $5; exit}')
_main_priv=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')
[ -n "$_main_priv" ] || _main_priv=$(hostname -I | awk '{print $1}')
[ -n "$_main_priv" ] || { echo "没探测到内网IP"; exit 1; }
_prefix="${_main_priv%.*}"
PUB_IP=$(detect_pub "$_main_priv" || echo "$_main_priv")
echo "主内网IP: $_main_priv  网段: ${_prefix}.0/24  子网IP固定: ${_prefix}.11-${_prefix}.19"

# 固定子网 .11-.19 + 主内网IP本身：没下发到网卡的自动补加，逐个探测公网出口
PRIV_IPS=(); declare -A PRIV2PUB=(); _n=0; _added=""
echo "正在获取可联网IP..."
_main_last="${_main_priv##*.}"
_list=""; for _l in $(seq 11 19); do _list="$_list $_l"; done
case " $_list " in *" $_main_last "*) ;; *) _list="$_main_last $_list" ;; esac
for _last in $_list; do
  _cand="${_prefix}.${_last}"
  if ! ip -4 addr show dev "$IFACE" | grep -qw "$_cand"; then
    ip addr add "${_cand}/24" dev "$IFACE" 2>/dev/null || true
    _added="$_added $_cand"
  fi
  _pub=""; for _r in 1 2; do _pub=$(detect_pub "$_cand" || true); [ -n "$_pub" ] && break; sleep 1; done
  if [ -n "$_pub" ] && ! printf '%s\n' "${PRIV2PUB[@]}" | grep -qx "$_pub"; then
    PRIV_IPS+=("$_cand"); PRIV2PUB["$_cand"]="$_pub"; _n=$((_n+1))
    echo "已获取第 $_n 条可联网IP: $_cand -> $_pub"
  else
    echo "内网 $_cand 未探测到公网出口（查云控制台EIP绑定）"
  fi
done
if [ -n "$_added" ]; then
  _cmds=""; for _ip in $_added; do _cmds="${_cmds}/sbin/ip addr add ${_ip}/24 dev $IFACE 2>/dev/null; "; done
  cat > /etc/systemd/system/vip-add.service <<EOF
[Unit]
Description=Add virtual IPs$_added
After=network.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c "$_cmds true"
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload 2>/dev/null || true; systemctl enable vip-add 2>/dev/null || true
fi
echo "共获取 $_n 条IP，若与弹性IP数量不符，请检查虚拟IP是否按要求配置"
[ "$_n" -gt 0 ] || { echo "一条可联网IP都没有，退出"; exit 1; }

# ---------- 卸载 ----------
if [ "$MODE" = "uninstall" ]; then
  systemctl disable --now xray-socks ipsec strongswan xl2tpd 2>/dev/null || true
  rm -f /etc/systemd/system/xray-socks.service /etc/xray/config.json
  systemctl daemon-reload
  echo "已卸载 SOCKS5 与 L2TP 服务（软件包保留）"
  exit 0
fi

# ---------- 菜单 ----------
if [ -t 0 ] && [ -z "$MODE" ]; then
  echo "-----------------------------------------------------------------------------"
  echo "1. Socks5 一键脚本"
  echo "-----------------------------------------------------------------------------"
  echo "2. L2TP 一键脚本（自动按出口数创建 user1/user2/... 账号）"
  echo "-----------------------------------------------------------------------------"
  echo "3. 两个都装"
  echo "-----------------------------------------------------------------------------"
  ask "选择你需要搭建的服务(请选择序号，默认:3): " _sel
  case "$_sel" in
    1) MODE="socks5" ;; 2) MODE="l2tp" ;; 3|"") MODE="all" ;;
    *) echo "输入无效，按两个都装"; MODE="all" ;;
  esac
fi
MODE="${MODE:-all}"

# ---------- 自定义设置（唯一需要输入的部分） ----------
socks_port=""; socks_user=""; socks_pass=""
l2tp_pass=""; vpn_psk=""
if [ -t 0 ]; then
  echo "自定义设置（填错按退格删、Ctrl+U清空整行）："
  if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
    ask "SOCKS5 端口: " socks_port
    ask "SOCKS5 用户名: " socks_user
    ask "SOCKS5 密码: " socks_pass
  fi
  if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
    ask "L2TP 密码（user1/user2/... 共用）: " l2tp_pass
    ask "L2TP 预共享密钥: " vpn_psk
  fi
fi
if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
  [ -n "$socks_port" ] && [ -n "$socks_user" ] && [ -n "$socks_pass" ] || { echo "SOCKS5 端口/用户名/密码不能为空"; exit 1; }
fi
if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
  [ -n "$l2tp_pass" ] && [ -n "$vpn_psk" ] || { echo "L2TP 密码/预共享密钥不能为空"; exit 1; }
fi
echo "服务器主IP: ${PRIV_IPS[0]}  公网IP: $PUB_IP  网卡: $IFACE  模式: $MODE"
echo "一键脚本正在执行中，请耐心等待..."

# ============================================================
install_socks5() {
  echo "========== 安装 SOCKS5 =========="
  if ! command -v xray >/dev/null && [ ! -x /usr/local/bin/xray ]; then
    echo "安装 Xray（三源并行竞速下载）..."
    case "$(uname -m)" in
      x86_64|amd64) _arch="64" ;;
      aarch64|arm64) _arch="arm64-v8a" ;;
      *) _arch="64" ;;
    esac
    _ver="v26.12.22"; _zip="/tmp/Xray-linux-${_arch}.zip"; _dl=0
    rm -f /tmp/xray-dl-*.zip; _pids=""; _i=0
    for _src in \
      "https://gh-proxy.com/https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip" \
      "https://ghfast.top/https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip" \
      "https://github.com/XTLS/Xray-core/releases/download/${_ver}/Xray-linux-${_arch}.zip"; do
      _i=$((_i+1))
      curl -fsL --connect-timeout 8 --max-time 600 -o "/tmp/xray-dl-${_i}.zip" "$_src" 2>/dev/null &
      _pids="$_pids $!"
    done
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
    [ "$_dl" = 1 ] || { echo "错误: Xray 下载失败，稍后再试"; exit 1; }
    rm -rf /tmp/xray-unzip && mkdir -p /tmp/xray-unzip
    python3 -c "import zipfile,sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$_zip" /tmp/xray-unzip
    install -m 755 /tmp/xray-unzip/xray /usr/local/bin/xray
    mkdir -p /usr/local/share/xray
    cp -f /tmp/xray-unzip/*.dat /usr/local/share/xray/ 2>/dev/null || true
    rm -rf /tmp/xray-unzip "$_zip"
    echo "Xray 安装完成"
  fi
  XRAY_BIN="$(command -v xray || echo /usr/local/bin/xray)"

  mkdir -p /etc/xray
  [ -f /etc/xray/config.json ] && cp /etc/xray/config.json "/etc/xray/config.json.bak.$(date +%Y%m%d%H%M%S)"
  python3 - "$socks_port" "$socks_user" "$socks_pass" "${PRIV_IPS[@]}" <<'PY' > /etc/xray/config.json.tmp
import json, sys
port, user, pw, ips = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
cfg = {"log": {"loglevel": "warning"}, "inbounds": [], "outbounds": [], "routing": {"rules": []}}
for i, ip in enumerate(ips, 1):
    cfg["inbounds"].append({"listen": ip, "port": port, "protocol": "socks", "tag": f"in-{i}",
        "settings": {"auth": "password", "udp": True, "accounts": [{"user": user, "pass": pw}]}})
    cfg["outbounds"].append({"protocol": "freedom", "tag": f"out-{i}", "sendThrough": ip})
    cfg["routing"]["rules"].append({"type": "field", "inboundTag": [f"in-{i}"], "outboundTag": f"out-{i}"})
print(json.dumps(cfg, indent=2))
PY
  mv /etc/xray/config.json.tmp /etc/xray/config.json
  chmod 600 /etc/xray/config.json
  "$XRAY_BIN" run -test -c /etc/xray/config.json >/dev/null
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
  systemctl enable xray-socks >/dev/null 2>&1
  systemctl restart xray-socks
  sleep 1
  systemctl is-active --quiet xray-socks || { journalctl -u xray-socks -n 30 --no-pager; exit 1; }
  echo "SOCKS5 服务运行中"
  SOCKS_LIST=""
  for _priv in "${PRIV_IPS[@]}"; do
    _pub="${PRIV2PUB[$_priv]:-}"
    [ -n "$_pub" ] && SOCKS_LIST="${SOCKS_LIST}${_pub}:${socks_port}:${socks_user}:${socks_pass}
"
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

  # ipsec.conf：与实测能连通的配置对齐——不限制算法、不限制keyexchange
  [ -f /etc/ipsec.conf ] && cp /etc/ipsec.conf "/etc/ipsec.conf.bak.$(date +%Y%m%d%H%M%S)"
  cat > /etc/ipsec.conf <<'EOF'
config setup
    charondebug="ike 1, knl 1, cfg 0"
    uniqueids=no
    virtual_private=%v4:10.0.0.0/8,%v4:192.168.0.0/16,%v4:172.16.0.0/12

conn l2tp-psk
    rightsubnet=vhost:%priv
    also=l2tp-psk-nonat

conn l2tp-psk-nonat
    authby=secret
    pfs=no
    auto=add
    keyingtries=3
    rekey=no
    ikelifetime=8h
    keylife=1h
    type=transport
    left=%any
    leftprotoport=17/1701
    right=%any
    rightprotoport=17/%any
    rightsubnet=vhost:%priv
    sha2-truncbug=yes
    ike=aes256-sha1-modp1024,aes128-sha1-modp1024,3des-sha1-modp1024,aes256-sha256-modp2048,aes128-sha256-modp2048
    esp=aes256-sha1,aes128-sha1,3des-sha1,aes256-sha256,aes128-sha256
    dpddelay=40
    dpdtimeout=130
    dpdaction=clear

# IKEv2：Windows选「自动」时先试IKEv2，加此段才能连；EAP-MSCHAPv2账号与L2TP共用userN
conn ikev2-eap
    keyexchange=ikev2
    authby=secret
    left=%any
    leftsubnet=0.0.0.0/0
    leftid=%any
    right=%any
    rightauth=eap-mschapv2
    rightsourceip=10.10.10.0/24
    rightdns=223.5.5.5,8.8.8.8
    rightsendcert=never
    eap_identity=%any
    ike=aes256-sha256-modp2048,aes128-sha256-modp2048,aes256-sha1-modp1024,aes128-sha1-modp1024,3des-sha1-modp1024
    esp=aes256-sha256,aes128-sha256,aes256-sha1,aes128-sha1,3des-sha1
    dpddelay=40
    dpdtimeout=130
    dpdaction=clear
    auto=add
EOF
  printf '%%any %%any : PSK "%s"\n' "$vpn_psk" > /etc/ipsec.secrets
  chmod 600 /etc/ipsec.secrets

  mkdir -p /etc/xl2tpd
  [ -f /etc/xl2tpd/xl2tpd.conf ] && cp /etc/xl2tpd/xl2tpd.conf "/etc/xl2tpd/xl2tpd.conf.bak.$(date +%Y%m%d%H%M%S)"
  cat > /etc/xl2tpd/xl2tpd.conf <<'EOF'
[global]
port = 1701
access control = no

[lns default]
ip range = 10.10.10.10-10.10.10.100
local ip = 10.10.10.1
require chap = no
refuse pap = yes
require authentication = yes
name = L2TP-VPN
pppoptfile = /etc/ppp/options.xl2tpd
length bit = yes
EOF

  cat > /etc/ppp/options.xl2tpd <<'EOF'
ipcp-accept-local
ipcp-accept-remote
ms-dns 223.5.5.5
ms-dns 8.8.8.8
noccp
auth
refuse-pap
refuse-chap
refuse-mschap
require-mschap-v2
idle 1800
mtu 1280
mru 1280
nodefaultroute
proxyarp
EOF

  # 自动按出口数创建 user1/user2/...，每人固定内网IP+SNAT到对应出口
  touch /etc/ppp/chap-secrets
  # 清掉旧的 userN 账号
  grep -vE '^user[0-9]+[[:space:]]' /etc/ppp/chap-secrets > /etc/ppp/chap-secrets.tmp || true
  mv /etc/ppp/chap-secrets.tmp /etc/ppp/chap-secrets
  L2TP_LIST=""
  _idx=0
  for _priv in "${PRIV_IPS[@]}"; do
    _pub="${PRIV2PUB[$_priv]:-}"
    [ -n "$_pub" ] || continue
    _idx=$((_idx+1))
    _user="user${_idx}"
    _fixed="10.10.10.$((10+_idx))"
    echo "创建第 $_idx 个: $_user -> 出口 $_pub"
    echo "$_user L2TP-VPN $l2tp_pass $_fixed" >> /etc/ppp/chap-secrets
    printf '%s %%any : EAP "%s"\n' "$_user" "$l2tp_pass" >> /etc/ipsec.secrets
    iptables -t nat -C POSTROUTING -s "$_fixed" -o "$IFACE" -j SNAT --to-source "$_priv" 2>/dev/null \
      || iptables -t nat -A POSTROUTING -s "$_fixed" -o "$IFACE" -j SNAT --to-source "$_priv"
    L2TP_LIST="${L2TP_LIST}ip地址  $PUB_IP  用户名 $_user 密码  $l2tp_pass  预共享秘钥  $vpn_psk  对应公网ip  $_pub
"
  done
  chmod 600 /etc/ppp/chap-secrets
  echo "配置文件路径/etc/ppp/chap-secrets，修改后重启服务生效: systemctl restart xl2tpd"

  add_rule() { iptables -C "$@" 2>/dev/null || iptables -A "$@"; }
  add_rule INPUT -p udp --dport 500 -j ACCEPT
  add_rule INPUT -p udp --dport 4500 -j ACCEPT
  add_rule INPUT -p udp --dport 1701 -j ACCEPT
  add_rule FORWARD -s 10.10.10.0/24 -j ACCEPT
  add_rule FORWARD -d 10.10.10.0/24 -j ACCEPT
  iptables -t nat -C POSTROUTING -s 10.10.10.0/24 -o "$IFACE" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s 10.10.10.0/24 -o "$IFACE" -j MASQUERADE
  command -v netfilter-persistent >/dev/null && netfilter-persistent save >/dev/null 2>&1 || true
  command -v iptables-save >/dev/null && iptables-save > /etc/iptables.rules 2>/dev/null || true

  if systemctl list-unit-files 2>/dev/null | grep -q '^strongswan\.service'; then SWAN_SVC=strongswan
  elif systemctl list-unit-files 2>/dev/null | grep -q '^ipsec\.service'; then SWAN_SVC=ipsec
  else SWAN_SVC=strongswan; fi
  systemctl enable "$SWAN_SVC" xl2tpd >/dev/null 2>&1 || true
  ipsec restart >/dev/null 2>&1 || systemctl restart "$SWAN_SVC"
  systemctl restart xl2tpd
  sleep 1
  ss -ulnp 2>/dev/null | grep -q ':500 ' && echo "strongSwan: 运行中" || echo "strongSwan: 未监听，查 grep -i charon /var/log/syslog"
  systemctl is-active --quiet xl2tpd && echo "xl2tpd: 运行中" || echo "xl2tpd: 未运行，查 journalctl -u xl2tpd"
}

case "$MODE" in
  all)    install_socks5; install_l2tp ;;
  socks5) install_socks5 ;;
  l2tp)   install_l2tp ;;
  *) echo "用法: bash $0 [all|socks5|l2tp|uninstall]"; exit 1 ;;
esac

echo "============================================================="
echo "搭建成功，信息如下："
echo "------------------------------------------------------------------------------------"
if [ "$MODE" = "all" ] || [ "$MODE" = "socks5" ]; then
  echo "【SOCKS5 节点】IP:端口:用户名:密码"
  printf "%s" "${SOCKS_LIST:-（无可用节点，查EIP绑定）}"
fi
if [ "$MODE" = "all" ] || [ "$MODE" = "l2tp" ]; then
  echo "【L2TP 节点】连主IP+不同用户名走不同出口，每人单独用户名（同用户名同时连会没网）"
  printf "%s" "${L2TP_LIST:-}"
fi
echo "------------------------------------------------------------------------------------"
echo "提示: Windows连不上先改注册表 AssumeUDPEncapsulationContextOnSendRule=2 并重启；云控制台放行 UDP 500/4500/1701"
echo "卸载: bash $0 uninstall"
