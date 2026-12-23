#!/bin/sh
# Uninstall and restore pre-install backup (keeps /usr/bin/hysteria).
BAK=$(cat /root/.hy2-backup-path 2>/dev/null)
/usr/bin/hy2gw off 2>/dev/null
/etc/init.d/hysteria-client stop 2>/dev/null; /etc/init.d/hysteria-client disable 2>/dev/null
/etc/init.d/hy2shim stop 2>/dev/null; /etc/init.d/hy2shim disable 2>/dev/null
/etc/init.d/hy2memwatch stop 2>/dev/null; /etc/init.d/hy2memwatch disable 2>/dev/null
iptables -t nat -F HY2TCP 2>/dev/null; iptables -t nat -X HY2TCP 2>/dev/null
if [ -n "$BAK" ] && [ -d "$BAK" ]; then
  cp $BAK/firewall.user /etc/firewall.user 2>/dev/null
  cp -a $BAK/config/dhcp /etc/config/dhcp 2>/dev/null
  crontab $BAK/crontab.bak 2>/dev/null
fi
rm -f /usr/bin/hy2shim /usr/bin/hy2gw /usr/bin/chnroute-update /usr/bin/hy2health /usr/bin/hy2watchdog /usr/bin/hy2memwatch /etc/hy2memwatch.thresh_kb \
  /etc/init.d/hysteria-client /etc/init.d/hy2shim /etc/init.d/hy2memwatch /etc/config/hysteria2 \
  /usr/lib/lua/luci/controller/hysteria2.lua
rm -rf /usr/lib/lua/luci/model/cbi/hysteria2 /usr/lib/lua/luci/view/hysteria2 /etc/hysteria
/etc/init.d/firewall restart >/dev/null 2>&1; /etc/init.d/dnsmasq restart
rm -rf /tmp/luci-indexcache /var/luci-indexcache /tmp/luci-modulecache /var/luci-modulecache
/etc/init.d/uhttpd restart
echo "已卸载并恢复备份（hysteria 二进制保留，如需删除: rm /usr/bin/hysteria）"
