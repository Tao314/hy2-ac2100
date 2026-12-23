module("luci.controller.hysteria2", package.seeall)

function index()
	entry({"admin", "services", "hysteria2"}, template("hysteria2/status"), _("Hysteria2"), 60).dependent = true
	entry({"admin", "services", "hysteria2", "status"}, template("hysteria2/status"), _("状态总览"), 10)
	entry({"admin", "services", "hysteria2", "control"}, template("hysteria2/control"), _("服务控制"), 20)
	entry({"admin", "services", "hysteria2", "config"}, cbi("hysteria2/client"), _("参数设置"), 30)
	entry({"admin", "services", "hysteria2", "logs"}, template("hysteria2/logs"), _("日志"), 40)
	entry({"admin", "services", "hysteria2", "config_edit"}, cbi("hysteria2/server")).leaf = true
	entry({"admin", "services", "hysteria2", "api_ping"}, call("api_ping")).leaf = true
	entry({"admin", "services", "hysteria2", "api_status"}, call("api_status")).leaf = true
	entry({"admin", "services", "hysteria2", "api_action"}, call("api_action")).leaf = true
	entry({"admin", "services", "hysteria2", "api_logs"}, call("api_logs")).leaf = true
	entry({"admin", "services", "hysteria2", "api_diag"}, call("api_diag")).leaf = true
end

local sys = require "luci.sys"
local fs = require "nixio.fs"
local http = require "luci.http"

-- one /proc scan for both services (status is polled)
local function get_pids()
	local hy2pid, shimpid
	for name in fs.dir("/proc") do
		if name:match("^%d+$") and not (hy2pid and shimpid) then
			local link = fs.readlink("/proc/" .. name .. "/exe") or ""
			if (link == "/usr/bin/hysteria" or link == "/usr/bin/hysteria-rust") and not hy2pid then
				local cmd = fs.readfile("/proc/" .. name .. "/cmdline") or ""
				if cmd:find("client", 1, true) then hy2pid = name end
			elseif (link == "/usr/bin/hy2shim" or link == "/usr/bin/hy2shim-rust") and not shimpid then
				local cmd = fs.readfile("/proc/" .. name .. "/cmdline") or ""
				if cmd:find("hy2shim", 1, true) then shimpid = name end
			end
		end
	end
	return hy2pid, shimpid
end

local function get_rss(pid)
	if not pid then return nil end
	local c = fs.readfile("/proc/" .. pid .. "/status") or ""
	return c:match("VmRSS:%s*(%d+)")
end

local function svc_info(pid, init)
	return {
		running = pid ~= nil,
		pid = pid,
		rss_kb = get_rss(pid),
		autostart = fs.access("/etc/rc.d/S99" .. init) and true or false
	}
end

function api_status()
	local uci = require "luci.model.uci".cursor()
	local hy2pid, shimpid = get_pids()
	local hy2 = svc_info(hy2pid, "hysteria-client")
	local shim = svc_info(shimpid, "hy2shim")

	local hs = fs.readfile("/tmp/hy2health.state") or ""
	hy2.connected = hs:find("state=ok", 1, true) ~= nil
	hy2.health = hs:gsub("%s+$", "")

	-- All counters/flags from one iptables-save -c dump (was 5x -L + 2x -C);
	-- counter semantics unchanged. ipset -t: header only, no full dump.
	local proxied, direct, udp_pkts = 0, 0, 0
	local acc_up, acc_down = 0, 0
	local udp_running, udp_reject = false, false
	local ps, ds, us = false, false, false
	local dump = sys.exec("iptables-save -c 2>/dev/null") or ""
	local tbl = ""
	for line in dump:gmatch("[^\n]+") do
		local t = line:match("^%*(%w+)")
		if t then
			tbl = t
		else
			local pkts, bytes = line:match("^%[(%d+):(%d+)%] %-A ")
			if pkts then
				pkts, bytes = tonumber(pkts), tonumber(bytes)
				if tbl == "nat" and line:find("-A HY2TCP ", 1, true) then
					if not ps and line:find("REDIRECT", 1, true) then proxied, ps = pkts, true end
					if not ds and line:find("chnroute", 1, true) then direct, ds = pkts, true end
				elseif tbl == "mangle" then
					if not us and line:find("-A HY2UDP ", 1, true)
						and line:find("TPROXY", 1, true) then udp_pkts, us = pkts, true end
					if line:find("-A HY2ACC_UP ", 1, true)
						and line:find("hy2acc", 1, true) then acc_up = acc_up + bytes end
					if line:find("-A HY2ACC_DOWN ", 1, true)
						and line:find("hy2acc", 1, true) then acc_down = acc_down + bytes end
					if line:find("-A PREROUTING ", 1, true)
						and line:find("-i br-lan", 1, true)
						and line:find("-p udp", 1, true)
						and line:find("-j HY2UDP", 1, true) then udp_running = true end
				elseif tbl == "filter" then
					if line:find("-A FORWARD ", 1, true)
						and line:find("-i br-lan", 1, true)
						and line:find("--dport 443", 1, true)
						and line:find("-j HY2NOQUIC", 1, true) then udp_reject = true end
				end
			end
		end
	end

	local n = sys.exec("ipset list chnroute -t 2>/dev/null") or ""
	local entries = n:match("Number of entries:%s*(%d+)")

	-- server.active is the node actually in effect (gen_config writes
	-- /tmp/hy2.effective_node; active may point at a missing section
	-- and fall back). File absent -> report uci active as before.
	local requested = uci:get("hysteria2", "client", "active")
	local eff = fs.readfile("/tmp/hy2.effective_node")
	if eff then eff = eff:match("^%s*([%w_-]+)%s*$") end
	local active = eff or requested
	local sec = (eff == "legacy") and "client" or active
	http.prepare_content("application/json")
	http.write_json({
		server = {
			active = active,
			host = sec and uci:get("hysteria2", sec, "server_host") or nil,
			port = sec and uci:get("hysteria2", sec, "server_port") or nil,
			requested = requested,
			mismatch = (eff ~= nil and eff ~= requested) or false
		},
		hy2 = hy2,
		shim = shim,
		traffic = {
			up_bytes = acc_up,
			down_bytes = acc_down
		},
		watchdog = {
			enabled = (uci:get("hysteria2", "watchdog", "enabled") ~= "0"),
			threshold_mb = tonumber(uci:get("hysteria2", "watchdog", "threshold_mb")) or 50,
			last_ts = tonumber((fs.readfile("/tmp/hy2watchdog.last") or ""):match("%d+"))
		},
		gateway = {
			enabled = (uci:get("hysteria2", "gateway", "enabled") ~= "0"),
			udp = (uci:get("hysteria2", "gateway", "udp") ~= "0"),
			udp_auto = (uci:get("hysteria2", "gateway", "udp") ~= "0"),
			udp_running = udp_running,
			udp_reject = udp_reject,
			udp_pid = shim.pid,
			proxied_pkts = proxied,
			direct_pkts = direct,
			udp_pkts = udp_pkts,
			chnroute_entries = entries and tonumber(entries) or 0
		}
	})
end

function api_action()
	local act = http.formvalue("act") or ""
	local ok, msg = true, ""
	local function run(cmd) return sys.call(cmd .. " >/dev/null 2>&1") == 0 end

	if act == "hy2_restart" then ok = run("/etc/init.d/hysteria-client restart")
	elseif act == "hy2_start" then ok = run("/etc/init.d/hysteria-client start")
	elseif act == "hy2_stop" then ok = run("/etc/init.d/hysteria-client stop")
	elseif act == "hy2_auto_on" then ok = run("/etc/init.d/hysteria-client enable")
	elseif act == "hy2_auto_off" then ok = run("/etc/init.d/hysteria-client disable")
	elseif act == "shim_restart" then ok = run("/etc/init.d/hy2shim restart")
	elseif act == "shim_start" then ok = run("/etc/init.d/hy2shim start")
	elseif act == "shim_stop" then ok = run("/etc/init.d/hy2shim stop")
	elseif act == "shim_auto_on" then ok = run("/etc/init.d/hy2shim enable")
	elseif act == "shim_auto_off" then ok = run("/etc/init.d/hy2shim disable")
	elseif act == "gw_on" then ok = run("/usr/bin/hy2gw on")
	elseif act == "gw_off" then ok = run("/usr/bin/hy2gw off")
	elseif act == "udp_on" then ok = run("/usr/bin/hy2gw udp_on")
	elseif act == "udp_off" then ok = run("/usr/bin/hy2gw udp_off")
	elseif act == "udp_auto_on" then ok = run("/usr/bin/hy2gw udp_auto_on")
	elseif act == "udp_auto_off" then ok = run("/usr/bin/hy2gw udp_auto_off")
	elseif act == "udp_run_on" then ok = run("/usr/bin/hy2gw udp_run_on")
	elseif act == "udp_run_off" then ok = run("/usr/bin/hy2gw udp_run_off")
	elseif act == "udp_restart" then ok = run("/usr/bin/hy2gw udp_restart")
	elseif act == "apply_node" then
		local sec = http.formvalue("sec") or ""
		local uci = require "luci.model.uci".cursor()
		if sec:match("^[%w_%-]+$") and uci:get("hysteria2", sec) == "server" then
			uci:set("hysteria2", "client", "active", sec)
			uci:commit("hysteria2")
			ok = run("/etc/init.d/hysteria-client restart")
		else
			ok, msg = false, "节点不存在"
		end
	elseif act == "watchdog_threshold" then
		local mb = tonumber(http.formvalue("mb") or "")
		if not mb or mb ~= math.floor(mb) or mb < 20 or mb > 90 then
			ok, msg = false, "阈值须为 20–90 的整数 MB"
		else
			local uci = require "luci.model.uci".cursor()
			uci:set("hysteria2", "watchdog", "watchdog")
			uci:set("hysteria2", "watchdog", "threshold_mb", tostring(mb))
			if not uci:get("hysteria2", "watchdog", "enabled") then
				uci:set("hysteria2", "watchdog", "enabled", "1")
			end
			uci:commit("hysteria2")
			msg = "阈值已保存为 " .. mb .. "MB，立即生效"
		end
	elseif act == "watchdog_on" or act == "watchdog_off" then
		local uci = require "luci.model.uci".cursor()
		uci:set("hysteria2", "watchdog", "watchdog")
		uci:set("hysteria2", "watchdog", "enabled", act == "watchdog_on" and "1" or "0")
		if not uci:get("hysteria2", "watchdog", "threshold_mb") then
			uci:set("hysteria2", "watchdog", "threshold_mb", "50")
		end
		uci:commit("hysteria2")
	elseif act == "gw_update" then
		local out = sys.exec("/usr/bin/chnroute-update 2>&1; echo RC=$?") or ""
		ok = out:find("RC=0") ~= nil
		msg = (out:gsub("RC=%d+", ""):gsub("^%s+", ""):gsub("%s+$", ""))
	else
		ok, msg = false, "unknown action"
	end

	http.prepare_content("application/json")
	http.write_json({ ok = ok, msg = msg })
end

local function strip_ansi(s)
	return (s:gsub("\27%[[0-9;]*m", ""))
end

function api_logs()
	-- One logread pass, filtered in Lua. The watchdog's stdout/stderr must
	-- not inherit the exec pipe, or sys.exec blocks the full 2s per call
	-- waiting for EOF (that made this endpoint take 4s+ and look empty).
	local raw = sys.exec("logread 2>/dev/null & pid=$!; (sleep 3; kill $pid 2>/dev/null) >/dev/null 2>&1 & wait $pid 2>/dev/null") or ""
	local hy2_lines, shim_lines = {}, {}
	for line in (raw .. "\n"):gmatch("([^\n]*)\n") do
		local low = line:lower()
		if low:find("hysteria", 1, true) then
			hy2_lines[#hy2_lines + 1] = line
		elseif line:find("hy2shim", 1, true) then
			shim_lines[#shim_lines + 1] = line
		end
	end
	local function tail30(lines)
		local out = {}
		for i = math.max(1, #lines - 29), #lines do
			out[#out + 1] = lines[i]
		end
		return strip_ansi(table.concat(out, "\n"))
	end
	http.prepare_content("application/json")
	http.header("Cache-Control", "no-store")
	http.write_json({ hy2 = tail30(hy2_lines), shim = tail30(shim_lines) })
end

function api_diag()
	local proxy = sys.exec("http_proxy=http://127.0.0.1:1081 wget -q -T 12 -O - http://api.ip.sb/ip 2>/dev/null") or ""
	local direct = sys.exec("wget -q -T 12 -O - http://api.ip.sb/ip 2>/dev/null") or ""
	local dns = sys.exec("nslookup www.google.com 127.0.0.1 2>/dev/null | grep -E '^Address( [0-9]+)?:' | tail -1") or ""
	http.prepare_content("application/json")
	http.write_json({
		proxy_exit = (proxy:gsub("%s", "")),
		direct_exit = (direct:gsub("%s", "")),
		dns = (dns:gsub("^Address[^:]*:%s*", ""):gsub("%s+$", ""))
	})
end

function api_ping()
	-- Ping all nodes in parallel: serial ping -c 3 took ~3s per node
	-- (9s for three), long enough for the page to look stuck on "…".
	local uci = require "luci.model.uci".cursor()
	local nodes = {}
	uci:foreach("hysteria2", "server", function(sec)
		local host = sec.server_host or ""
		if host:match("^[%w%.%-]+$") and sec[".name"]:match("^[%w_%-]+$") then
			nodes[#nodes + 1] = { name = sec[".name"], host = host }
		end
	end)
	local cmds = {}
	for _, n in ipairs(nodes) do
		cmds[#cmds + 1] = "ping -c 3 -W 1 " .. n.host ..
			" >/tmp/hy2ping." .. n.name .. " 2>/dev/null &"
	end
	if #cmds > 0 then
		sys.exec(table.concat(cmds, " ") .. " wait")
	end
	local result = {}
	for _, n in ipairs(nodes) do
		local entry = { ok = false }
		local out = fs.readfile("/tmp/hy2ping." .. n.name) or ""
		-- average of the 3 pings; fall back to first reply time
		local ms = out:match("round%-trip [^=]*= [%d%.]+/([%d%.]+)/")
			or out:match("time=([%d%.]+)")
		if ms then
			entry.ok = true
			entry.ms = math.floor(tonumber(ms) + 0.5)
		end
		result[n.name] = entry
		fs.unlink("/tmp/hy2ping." .. n.name)
	end
	http.prepare_content("application/json")
	http.header("Cache-Control", "no-store")
	http.write_json(result)
end
