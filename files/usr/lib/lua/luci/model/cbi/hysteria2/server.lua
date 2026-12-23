local dsp = require "luci.dispatcher"

local m = Map("hysteria2", translate("Hysteria2 服务器节点"),
	translate("保存后回到服务器列表，点该节点的「应用」切换生效；正在使用的节点改完参数，也要点一次「应用」（或到「服务控制」页重启 Hy2）。"))
m.redirect = dsp.build_url("admin/services/hysteria2/config")

local s = m:section(TypedSection, "server", translate("节点参数"))
s.addremove = false
s.anonymous = false

local o

o = s:option(Value, "server_host", translate("服务器地址"))
o.rmempty = false

o = s:option(Value, "server_port", translate("服务器端口"))
o.datatype = "port"
o.rmempty = false

o = s:option(Value, "auth", translate("连接密码"))
o.password = true
o.rmempty = false

o = s:option(Flag, "obfs_enabled", translate("启用 Salamander 混淆"))

o = s:option(Value, "obfs_password", translate("混淆密码"))
o.password = true
o:depends("obfs_enabled", "1")

o = s:option(Value, "sni", translate("TLS SNI"))

o = s:option(Flag, "insecure", translate("跳过证书校验（insecure）"))

return m
