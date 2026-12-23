'use strict';
'require view';
'require fs';
'require poll';

function api(args) {
	return fs.exec('/usr/bin/hy2api', args).then(function(res) {
		return JSON.parse(res.stdout || '{}');
	});
}

return view.extend({
	render: function() {
		var state = {};
		var msg = E('span', {});
		var gwMsg = E('span', {});

		function btn(id, text, onclick) {
			return E('button', { 'class': 'btn', 'id': id, 'style': 'width:100%', 'click': onclick }, text);
		}
		function act(a, msgEl, button) {
			if (button) button.disabled = true;
			msgEl.textContent = '处理中…';
			api(['action', a]).then(function(d) {
				msgEl.textContent = d.msg || (d.ok ? '完成' : '失败');
			}).catch(function() { msgEl.textContent = '请求失败，请重试'; })
			.finally(function() { setTimeout(refresh, 800); });
		}
		function fmtSvc(s) {
			if (!s.running) return '未运行';
			var t = '运行中 · PID ' + s.pid;
			if (s.rss_kb) t += '，内存 ' + Math.round(s.rss_kb / 1024 * 10) / 10 + ' MB';
			return t;
		}
		function styleBtn(id, style, text) {
			var b = document.getElementById(id);
			if (!b) return;
			b.className = 'btn cbi-button-' + style;
			b.textContent = text;
			b.disabled = false;
		}
		var refreshing = false, refreshQueued = false;
		function refresh() {
			/* see status.js: avoid double-send on load / overlapping polls */
			if (refreshing) { refreshQueued = true; return Promise.resolve(); }
			refreshing = true;
			return api(['status']).then(function(d) {
				state = d;
				document.getElementById('st-hy2').textContent = fmtSvc(d.hy2);
				document.getElementById('st-shim').textContent = fmtSvc(d.shim);
				styleBtn('btn-hy2-auto', d.hy2.autostart ? 'save' : 'reset', d.hy2.autostart ? '已启用' : '已禁用');
				styleBtn('btn-hy2-toggle', d.hy2.running ? 'remove' : 'apply', d.hy2.running ? '停止' : '开始');
				styleBtn('btn-shim-auto', d.shim.autostart ? 'save' : 'reset', d.shim.autostart ? '已启用' : '已禁用');
				styleBtn('btn-shim-toggle', d.shim.running ? 'remove' : 'apply', d.shim.running ? '停止' : '开始');
				var g = d.gateway;
				styleBtn('btn-udp-auto', g.udp_auto ? 'save' : 'reset', g.udp_auto ? '已启用' : '已禁用');
				styleBtn('btn-udp-toggle', g.udp_running ? 'remove' : 'apply', g.udp_running ? '停止' : '开始');
				document.getElementById('st-udp').textContent = g.udp_running
					? '已开启' + (g.udp_pid ? ' · PID ' + g.udp_pid + '（与 TCP 同进程）' : '') + (g.enabled ? '' : ' · 网关关，未接管') + '，已代理 ' + g.udp_pkts + ' 包 · 443 拒绝回退 TCP'
					: (g.udp_reject ? '已关闭 · 443 已拒绝回退 TCP' : '已关闭');
				document.getElementById('st-gw').textContent = g.enabled ? '开' : '关';
				document.getElementById('st-gwp').textContent = g.proxied_pkts;
				document.getElementById('st-gwu').textContent = g.udp_pkts;
				document.getElementById('st-gwd').textContent = g.direct_pkts;
				document.getElementById('st-gwn').textContent = g.chnroute_entries;
				styleBtn('btn-gw-toggle', g.enabled ? 'save' : 'reset', g.enabled ? '网关：已开启' : '网关：已关闭');
				var wd = d.watchdog || { enabled: true, threshold_mb: 50 };
				styleBtn('btn-wd-toggle', wd.enabled ? 'save' : 'reset', wd.enabled ? '已启用' : '已禁用');
				var wdIn = document.getElementById('wd-thresh');
				if (wdIn && document.activeElement !== wdIn) wdIn.value = wd.threshold_mb;
				var rss = d.hy2.rss_kb ? (Math.round(d.hy2.rss_kb / 1024 * 10) / 10) : '—';
				var last = wd.last_ts ? new Date(wd.last_ts * 1000).toLocaleString() : '无';
				document.getElementById('st-wd').textContent = (wd.enabled ? '已启用' : '已停用')
					+ ' · 当前 RSS ' + rss + 'MB / 阈值 ' + wd.threshold_mb + 'MB'
					+ ' · 最近触发：' + last;
			}).catch(function() { msg.textContent = '状态读取失败，稍后自动重试'; })
			.finally(function() {
				refreshing = false;
				if (refreshQueued) { refreshQueued = false; refresh(); }
			});
		}
		function svcRow(name, key) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, name),
				E('td', { 'class': 'td' }, btn('btn-' + key + '-auto', '…', function(ev) {
					act(key + (state[key].autostart ? '_auto_off' : '_auto_on'), msg, ev.target);
				})),
				E('td', { 'class': 'td' }, btn('btn-' + key + '-toggle', '…', function(ev) {
					act(key + (state[key].running ? '_stop' : '_start'), msg, ev.target);
				})),
				E('td', { 'class': 'td' }, btn('', '重启', function(ev) { act(key + '_restart', msg, ev.target); })),
				E('td', { 'class': 'td', 'id': 'st-' + key }, '')
			]);
		}
		var ctlTable = E('table', { 'class': 'table' }, [
			E('tr', { 'class': 'tr table-titles' }, [
				E('th', { 'class': 'th' }, ''), E('th', { 'class': 'th' }, '开机自启'),
				E('th', { 'class': 'th' }, '运行控制'), E('th', { 'class': 'th' }, '操作'),
				E('th', { 'class': 'th' }, '')
			]),
			svcRow('Hy2：', 'hy2'),
			svcRow('TCP 垫片：', 'shim'),
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, 'UDP 垫片：'),
				E('td', { 'class': 'td' }, btn('btn-udp-auto', '…', function(ev) {
					act(state.gateway.udp_auto ? 'udp_auto_off' : 'udp_auto_on', msg, ev.target);
				})),
				E('td', { 'class': 'td' }, btn('btn-udp-toggle', '…', function(ev) {
					act(state.gateway.udp_running ? 'udp_run_off' : 'udp_run_on', msg, ev.target);
				})),
				E('td', { 'class': 'td' }, btn('', '重启', function(ev) { act('udp_restart', msg, ev.target); })),
				E('td', { 'class': 'td', 'id': 'st-udp' }, '')
			]),
			E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td' }, '内存看门狗：'),
				E('td', { 'class': 'td' }, btn('btn-wd-toggle', '…', function(ev) {
					var en = state.watchdog ? state.watchdog.enabled : true;
					act(en ? 'watchdog_off' : 'watchdog_on', msg, ev.target);
				})),
				E('td', { 'class': 'td' }, [
					E('input', { 'id': 'wd-thresh', 'type': 'number', 'min': '20', 'max': '90', 'step': '1',
						'style': 'width:64px', 'title': '阈值 MB（20–90），保存即生效' }), ' MB'
				]),
				E('td', { 'class': 'td' }, btn('', '保存阈值', function(ev) {
					var v = document.getElementById('wd-thresh').value;
					if (!/^\d+$/.test(v) || +v < 20 || +v > 90) { msg.textContent = '阈值须为 20–90 的整数 MB'; return; }
					ev.target.disabled = true; msg.textContent = '处理中…';
					api(['action', 'watchdog_threshold', v]).then(function(d) {
						msg.textContent = d.msg || (d.ok ? '完成' : '失败');
					}).catch(function() { msg.textContent = '请求失败，请重试'; })
					.finally(function() { setTimeout(refresh, 800); });
				})),
				E('td', { 'class': 'td', 'id': 'st-wd' }, '')
			])
		]);
		var gwRows = [
			['总开关', 'st-gw'], ['已代理包数（TCP REDIRECT）', 'st-gwp'],
			['已代理包数（UDP TPROXY）', 'st-gwu'], ['大陆直连包数', 'st-gwd'],
			['大陆 IP 表条目', 'st-gwn']
		];
		var gwTable = E('table', { 'class': 'table' }, gwRows.map(function(r) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'style': 'width:260px' }, r[0]),
				E('td', { 'class': 'td', 'id': r[1] }, '…')
			]);
		}));

		poll.add(refresh, 5);
		refresh();

		return E('div', {}, [
			E('h2', {}, 'Hysteria2 客户端'),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '服务控制'), ctlTable, E('div', {}, [msg])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '透明网关（非大陆 IP 走 Hy2）'), gwTable,
				E('div', { 'style': 'margin-top:6px' }, [
					E('button', { 'class': 'btn', 'id': 'btn-gw-toggle', 'click': function(ev) {
						act(state.gateway.enabled ? 'gw_off' : 'gw_on', gwMsg, ev.target);
					} }, '…'),
					' ',
					E('button', { 'class': 'btn cbi-button-reload', 'click': function(ev) {
						act('gw_update', gwMsg, ev.target);
					} }, '更新大陆 IP 表'),
					' ', gwMsg
				])
			])
		]);
	},
	handleSaveApply: null, handleSave: null, handleReset: null
});
