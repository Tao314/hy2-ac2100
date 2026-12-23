local dsp = require "luci.dispatcher"
local uci = require "luci.model.uci".cursor()
local sys = require "luci.sys"

local m = Map("hysteria2", translate("Hysteria2 客户端"),
	translate("服务器列表：点「应用」切换到该节点并自动重启 Hy2。添加节点时别名用英文或数字，添加后点「修改」填写地址、密码等参数。删除正在使用的节点后，将自动切到列表第一个。"))

local s = m:section(TypedSection, "server", translate("服务器列表"))
s.template = "cbi/tblsection"
s.addremove = true
s.anonymous = false
s.sectionhead = translate("别名")
s.extedit = dsp.build_url("admin/services/hysteria2/config_edit/%s")

local o

o = s:option(DummyValue, "server_host", translate("地址"))
o.width = "135px"
o.cfgvalue = function(self, section)
	return uci:get("hysteria2", section, "server_host") or "-"
end

o = s:option(DummyValue, "server_port", translate("端口"))
o.width = "50px"
o.cfgvalue = function(self, section)
	return uci:get("hysteria2", section, "server_port") or "-"
end

local ping_script_done = false
o = s:option(DummyValue, "_test", translate("连接测试"))
o.width = "100px"
o.rawhtml = true
o.cfgvalue = function(self, section)
	local html = '<span class="hy2test" data-sec="' .. section .. '">测试中…</span>'
	if not ping_script_done then
		ping_script_done = true
		html = html .. [[<style type="text/css">
/* 整表贴合内容，不撑满整宽（否则操作列被推到最右、中间大片空白） */
.cbi-section-table{width:auto !important;max-width:100%}
.cbi-section-table td,.cbi-section-table th{vertical-align:middle;padding:4px 6px;word-break:break-word}
.cbi-section-table td:first-child,.cbi-section-table th:first-child{width:56px}
.cbi-section-table td:last-child,.cbi-section-table th:last-child{width:1%;white-space:nowrap}
/* 图标按钮靠主题 padding-left:28px 给左侧图标留位，这里只收上下/右，勿用 padding 简写覆盖左侧 */
.cbi-section-table .cbi-button{box-sizing:border-box;min-width:68px;padding-top:2px;padding-bottom:2px;padding-right:8px}
.cbi-section-table .cbi-button-up,.cbi-section-table .cbi-button-down{min-width:28px;padding-left:0;padding-right:0}
@media (max-width:600px){.cbi-section-table td,.cbi-section-table th{padding:3px 4px;font-size:12px}.cbi-section-table .cbi-button{min-width:64px;padding-right:6px}}
</style><script type="text/javascript">
(function(){
	function failAll() {
		var i, els = document.querySelectorAll('.hy2test');
		for (i = 0; i < els.length; i++) {
			els[i].textContent = 'fail';
			els[i].style.color = 'red';
		}
	}
	var x = new XMLHttpRequest();
	x.open('GET', ']] .. dsp.build_url("admin/services/hysteria2/api_ping") .. [[?t=' + Date.now(), true);
	x.timeout = 15000;
	x.onreadystatechange = function(){
		if (x.readyState != 4) return;
		if (x.status != 200) { failAll(); return; }
		var d = {};
		try { d = JSON.parse(x.responseText); } catch (e) { failAll(); return; }
		var i, els = document.querySelectorAll('.hy2test');
		for (i = 0; i < els.length; i++) {
			var r = d[els[i].getAttribute('data-sec')];
			if (r && r.ok) {
				els[i].textContent = r.ms ? (r.ms + ' ms') : 'ok';
				els[i].style.color = 'green';
			} else {
				els[i].textContent = 'fail' + (r && r.ms ? ' · ' + r.ms + ' ms' : '');
				els[i].style.color = 'red';
			}
		}
	};
	x.ontimeout = failAll;
	x.onerror = failAll;
	x.send(null);
})();
</script>]]
	end
	return html
end

-- 状态/应用合并为一列：使用中显示 ● 使用中，未使用显示「应用」按钮。
o = s:option(DummyValue, "_state", translate("状态"))
o.width = "84px"
o.rawhtml = true
o.cfgvalue = function(self, section)
	if uci:get("hysteria2", "client", "active") == section then
		return '<span style="color:#2e9e44; text-shadow:0 0 4px #2e9e44">●</span> ' .. translate("使用中")
	end
	return '<button type="button" class="cbi-button cbi-button-apply" onclick="hy2ApplyNode(this, \'' .. section .. '\')">'
		.. translate("应用") .. '</button> <span class="hy2apply-msg"></span>'
		.. [[<script type="text/javascript">
if (!window.hy2ApplyNode) {
	window.hy2ApplyNode = function(btn, sec) {
		var msg = btn.parentNode.querySelector('.hy2apply-msg');
		btn.disabled = true;
		if (msg) msg.textContent = '处理中…';
		var x = new XMLHttpRequest();
		x.open('GET', ']] .. dsp.build_url("admin/services/hysteria2/api_action") .. [[?act=apply_node&sec=' + encodeURIComponent(sec), true);
		x.timeout = 30000;
		x.onreadystatechange = function() {
			if (x.readyState != 4) return;
			var d = {};
			try { d = JSON.parse(x.responseText); } catch (e) {}
			if (x.status == 200 && d.ok) {
				if (msg) msg.textContent = '完成';
				setTimeout(function(){ location.reload(); }, 600);
			} else {
				btn.disabled = false;
				if (msg) msg.textContent = d.msg || '失败';
			}
		};
		x.ontimeout = function() {
			btn.disabled = false;
			if (msg) msg.textContent = '失败';
		};
		x.send(null);
	};
}
</script>]]
end

local c = m:section(NamedSection, "client", "client", translate("监听设置"),
	translate("SOCKS5 / HTTP 代理监听（全局一份，不随节点变化）。保存后请到「服务控制」页重启 Hy2 生效。"))

o = c:option(Value, "socks_addr", translate("SOCKS5 监听地址"))
o = c:option(Value, "socks_port", translate("SOCKS5 端口"))
o.datatype = "port"

o = c:option(Value, "http_addr", translate("HTTP 代理监听地址"))
o = c:option(Value, "http_port", translate("HTTP 代理端口"))
o.datatype = "port"

o = c:option(Value, "bw_up", translate("Brutal 带宽上行 (Mbps)"),
	translate("Brutal 拥塞控制声明带宽：填实际带宽的 80%，填 0 关 Brutal 走 BBR（推荐）。填太高会超发自堵、速度塌。服务器上限 50 Mbps。保存后重启 Hy2 生效。"))
o.datatype = "uinteger"
o.placeholder = "0"
o.rmempty = true

o = c:option(Value, "bw_down", translate("Brutal 带宽下行 (Mbps)"),
	translate("同上行：填实际带宽的 80%，填 0 关 Brutal 走 BBR。服务器上限 50 Mbps。"))
o.datatype = "uinteger"
o.placeholder = "0"
o.rmempty = true

local b = m:section(NamedSection, "bypass", "bypass", translate("直连名单"),
	translate("默认自动区分：国内 IP 自动直连、国外 IP 走代理，国内网站不用填。名单只填例外：IP 是国外的但仍要强制直连的域名/IP。保存即生效。Hy2 服务器 IP 自动直连，不用填。"))

o = b:option(DynamicList, "bypass_domain", translate("直连域名"),
	translate("如 example.com，子域名一并直连"))
o.validate = function(self, value, section)
	if type(value) == "table" then
		for _, v in ipairs(value) do
			if v and v ~= "" and not tostring(v):match("^[%w%-]+%.[%w%.%-]+$") then
				return nil, translate("域名格式不对")
			end
		end
	elseif value and value ~= "" and not tostring(value):match("^[%w%-]+%.[%w%.%-]+$") then
		return nil, translate("域名格式不对")
	end
	return value
end

o = b:option(DynamicList, "bypass_ip", translate("直连 IP"),
	translate("单个 IP 或网段，如 1.2.3.4 或 1.2.3.0/24"))
o.validate = function(self, value, section)
	if type(value) == "table" then
		for _, v in ipairs(value) do
			if v and v ~= "" and not tostring(v):match("^%d+%.%d+%.%d+%.%d+/?%d*$") then
				return nil, translate("IP 格式不对")
			end
		end
	elseif value and value ~= "" and not tostring(value):match("^%d+%.%d+%.%d+%.%d+/?%d*$") then
		return nil, translate("IP 格式不对")
	end
	return value
end

o = b:option(Value, "dns", translate("直连 DNS"),
	translate("直连域名解析用的 DNS，留空默认 223.5.5.5"))
o.datatype = "ip4addr"
o.placeholder = "223.5.5.5"
o.rmempty = true

m.on_after_commit = function(self)
	sys.call("/usr/bin/hy2bypass apply >/dev/null 2>&1 &")
end

return m
