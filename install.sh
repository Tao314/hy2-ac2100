#!/bin/sh
# Hy2 transparent gateway one-click install (mipsel_24kc / x86_64, bypass router)
set -e
DIR=$(cd "$(dirname "$0")" && pwd)
die() { echo "错误：$1" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "请用 root 运行"
ARCH=$(uname -m)
case $ARCH in
  mips) BIN=hy2shim-mipsle; HYARCH=mipsle ;;
  x86_64) BIN=hy2shim-amd64; HYARCH=amd64 ;;
  *) die "不支持的架构 $ARCH（仅 mipsel/x86_64）" ;;
esac
command -v ipset >/dev/null || die "缺 ipset"
command -v iptables >/dev/null || die "缺 iptables"
AVAIL=$(df /overlay 2>/dev/null | awk 'NR==2{print $4}'); [ -n "$AVAIL" ] && [ "$AVAIL" -lt 30720 ] && die "overlay 剩余不足 30MB"
MEM=$(awk '/MemTotal/{print $2}' /proc/meminfo); echo "架构 $ARCH 内存 ${MEM}KB"
if pgrep -f passwall >/dev/null 2>&1 || [ "$(uci -q get passwall.@global[0].enabled)" = 1 ]; then
  echo "警告：PassWall 正在运行，两套规则会打架，请先停用 PassWall 再开透明网关"
fi
if pgrep -f shadowsocksr >/dev/null 2>&1; then echo "警告：SSR-Plus 正在运行，请先停用"; fi

# hysteria binary: reuse existing or download v2.14.1
if [ -x /usr/bin/hysteria ]; then echo "复用已有 /usr/bin/hysteria: $(/usr/bin/hysteria version 2>/dev/null | grep -i version | head -1)"
else
  URL=https://github.com/apernet/hysteria/releases/download/app%2Fv2.14.1/hysteria-linux-$HYARCH
  echo "下载 hysteria v2.14.1 ($HYARCH)..."
  wget -O /tmp/hysteria.new "$URL" || die "hysteria 下载失败（检查网络/能否直连 GitHub），可手动放 /usr/bin/hysteria 后重跑"
  chmod +x /tmp/hysteria.new
  /tmp/hysteria.new version >/dev/null 2>&1 || die "下载的 hysteria 无法运行，架构可能不对"
  mv /tmp/hysteria.new /usr/bin/hysteria
fi

# backup
BAK=/root/pre-hy2-$(date +%Y%m%d%H%M%S); mkdir -p $BAK
cp -a /etc/config $BAK/ 2>/dev/null || true
cp /etc/firewall.user $BAK/ 2>/dev/null || true
crontab -l > $BAK/crontab.bak 2>/dev/null || true
ls /etc/rc.d > $BAK/rc.d.txt 2>/dev/null || true
echo "$BAK" > /root/.hy2-backup-path
echo "已备份到 $BAK"

# nodes are configured in LuCI after install; nothing is asked here

# install files
install -m755 $DIR/files/bin/$BIN /usr/bin/hy2shim
install -m755 $DIR/files/usr/bin/hy2gw /usr/bin/hy2gw
install -m755 $DIR/files/usr/bin/chnroute-update /usr/bin/chnroute-update
install -m755 $DIR/files/usr/bin/hy2health /usr/bin/hy2health
install -m755 $DIR/files/usr/bin/hy2watchdog /usr/bin/hy2watchdog
install -m755 $DIR/files/usr/bin/hy2bypass /usr/bin/hy2bypass
install -m755 $DIR/files/etc/init.d/hysteria-client /etc/init.d/hysteria-client
install -m755 $DIR/files/etc/init.d/hy2shim /etc/init.d/hy2shim
install -m755 $DIR/files/etc/init.d/hy2dnsfix /etc/init.d/hy2dnsfix
[ -f /etc/chnroute.ipset ] || install -m644 $DIR/files/etc/chnroute.ipset /etc/chnroute.ipset
mkdir -p /usr/lib/lua/luci/controller /usr/lib/lua/luci/model/cbi/hysteria2 /usr/lib/lua/luci/view/hysteria2 /etc/hysteria
install -m644 $DIR/files/usr/lib/lua/luci/controller/hysteria2.lua /usr/lib/lua/luci/controller/
install -m644 $DIR/files/usr/lib/lua/luci/model/cbi/hysteria2/*.lua /usr/lib/lua/luci/model/cbi/hysteria2/
install -m644 $DIR/files/usr/lib/lua/luci/view/hysteria2/*.htm /usr/lib/lua/luci/view/hysteria2/
# LuCI JS views for 24.10+ (ucode LuCI ignores lua; old lua LuCI ignores these)
install -m755 $DIR/files/usr/bin/hy2api /usr/bin/hy2api
mkdir -p /www/luci-static/resources/view/hysteria2 /usr/share/luci/menu.d /usr/share/rpcd/acl.d
install -m644 $DIR/files/www/luci-static/resources/view/hysteria2/*.js /www/luci-static/resources/view/hysteria2/
install -m644 $DIR/files/usr/share/luci/menu.d/luci-app-hysteria2.json /usr/share/luci/menu.d/
install -m644 $DIR/files/usr/share/rpcd/acl.d/luci-app-hysteria2.json /usr/share/rpcd/acl.d/

# UCI (socks/http on loopback only: saves memory path, no LAN exposure)
umask 077
{
  echo "config client 'client'"
  echo "	option socks_addr '127.0.0.1'"
  echo "	option socks_port '1080'"
  echo "	option http_addr '127.0.0.1'"
  echo "	option http_port '1081'"
  echo "	option active ''"
  echo "	option bw_up '40'"
  echo "	option bw_down '40'"
  echo "	option fast_open '1'"
  echo "config watchdog 'watchdog'"
  echo "	option enabled '1'"
  echo "	option threshold_mb '50'"
  echo "config gateway 'gateway'"
  echo "	option enabled '0'"
  echo "config bypass 'bypass'"
} > /etc/config/hysteria2
chmod 600 /etc/config/hysteria2

# firewall.user; server bypass IPs are added by hy2bypass once nodes exist
BYPASS=""
awk -v b="$BYPASS" '{gsub(/__SERVER_BYPASS__/,b);print}' $DIR/templates/firewall.user > /etc/firewall.user

# enable services but do not take over traffic: gateway stays off until
# the user adds a node in LuCI and turns it on there
/etc/init.d/hysteria-client enable
/etc/init.d/hy2shim enable
/etc/init.d/hy2dnsfix enable
# DNS fragment takeover (no UCI dhcp writes; hy2bypass generates
# /tmp/dnsmasq.d/hy2.conf, hy2dnsfix rebuilds it every boot)
uci set dhcp.@dnsmasq[0].filter_aaaa=1
uci commit dhcp
/usr/bin/hy2bypass dnsfix
uci commit dhcp
/etc/init.d/dnsmasq restart

# cron: health every minute, chnroute weekly (Sun 04:30)
( crontab -l 2>/dev/null | grep -v 'hy2health\|hy2watchdog\|chnroute-update\|hy2bypass'
  echo '* * * * * /usr/bin/hy2health'
  echo '* * * * * /usr/bin/hy2watchdog'
  echo '30 4 * * 0 /usr/bin/chnroute-update'
  echo '17 3 * * * /usr/bin/hy2bypass apply'
) | crontab -
/etc/init.d/cron restart 2>/dev/null || true

rm -rf /tmp/luci-indexcache /var/luci-indexcache /tmp/luci-modulecache /var/luci-modulecache
/etc/init.d/rpcd restart 2>/dev/null || true
/etc/init.d/uhttpd restart
echo ""
echo "安装完成。LuCI: 服务 -> Hysteria2（状态总览/服务控制/参数设置/日志）"
echo "下一步: LuCI 参数设置页添加节点，然后在服务控制页开启透明网关"
echo "卸载: ./uninstall.sh（恢复备份 $BAK）"
