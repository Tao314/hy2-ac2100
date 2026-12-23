'use strict';
'require view';
'require fs';
'require poll';
'require ui';

function api(args) {
	return fs.exec('/usr/bin/hy2api', args).then(function(res) {
		return JSON.parse(res.stdout || '{}');
	});
}
function fmtBytes(n) {
	if (n == null || isNaN(n)) return '—';
	var u = ['B', 'KB', 'MB', 'GB', 'TB'], i = 0;
	while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
	return (i ? Math.round(n * 100) / 100 : Math.round(n)) + ' ' + u[i];
}
function fmtSpeed(n) { return fmtBytes(n) + '/s（' + (Math.round(n * 8 / 100000) / 10) + ' Mbps）'; }
function fmtSvc(s) {
	if (!s || !s.running) return '未运行';
	var t = '运行中（PID ' + s.pid;
	if (s.rss_kb) t += '，内存 ' + Math.round(s.rss_kb / 1024 * 10) / 10 + ' MB';
	t += '，自启 ' + (s.autostart ? '开' : '关') + '）';
	return t;
}

return view.extend({
	render: function() {
		var rows = [
			['Hy2 服务', 'st-hy2'], ['当前服务器', 'st-server'], ['服务器连接', 'st-conn'],
			['垫片 hy2shim（TCP/UDP）', 'st-shim'], ['代理速度', 'st-speed'],
			['累计代理流量', 'st-traffic'], ['代理出口 IP', 'st-pexit'],
			['直连出口 IP', 'st-dexit'], ['DNS 解析（google.com）', 'st-dns']
		];
		var table = E('table', { 'class': 'table' }, rows.map(function(r) {
			return E('tr', { 'class': 'tr' }, [
				E('td', { 'class': 'td', 'style': 'width:220px' }, r[0]),
				E('td', { 'class': 'td', 'id': r[1] }, r[1] == 'st-pexit' ? '（点下方诊断获取）' : '…')
			]);
		}));
		var msg = E('span', { 'id': 'diag-msg', 'style': 'margin-left:8px' });
		var btn = E('button', { 'class': 'btn cbi-button-action', 'click': function() {
			btn.disabled = true; msg.textContent = '诊断中（约 10 秒）…';
			api(['diag']).then(function(d) {
				document.getElementById('st-pexit').textContent = d.proxy_exit || '获取失败';
				document.getElementById('st-dexit').textContent = d.direct_exit || '获取失败';
				document.getElementById('st-dns').textContent = d.dns || '获取失败';
				msg.textContent = '诊断完成';
			}).catch(function() { msg.textContent = '诊断失败，请重试'; })
			.finally(function() { btn.disabled = false; });
		} }, '一键诊断');

		var prevTraffic = null;
		var refreshing = false, refreshQueued = false;
		function refresh() {
			/* poll.add may fire immediately; without this guard the
			   explicit refresh() below double-sends, and a slow
			   response would stack overlapping polls. */
			if (refreshing) { refreshQueued = true; return Promise.resolve(); }
			refreshing = true;
			return api(['status']).then(function(d) {
				document.getElementById('st-hy2').textContent = fmtSvc(d.hy2);
				if (d.traffic) {
					var now = Date.now();
					if (prevTraffic && d.traffic.up_bytes >= prevTraffic.up &&
					    d.traffic.down_bytes >= prevTraffic.down) {
						var dt = (now - prevTraffic.t) / 1000;
						document.getElementById('st-speed').textContent =
							'↓ ' + fmtSpeed((d.traffic.down_bytes - prevTraffic.down) / dt) +
							'　↑ ' + fmtSpeed((d.traffic.up_bytes - prevTraffic.up) / dt);
					}
					prevTraffic = { up: d.traffic.up_bytes, down: d.traffic.down_bytes, t: now };
					document.getElementById('st-traffic').textContent =
						'↓ ' + fmtBytes(d.traffic.down_bytes) + '　↑ ' + fmtBytes(d.traffic.up_bytes) +
						'（网关运行以来）';
				}
				var srv = d.server && d.server.active ? d.server.active + '（' + (d.server.host || '') + ':' + (d.server.port || '') + '）' : '—';
				if (d.server && d.server.mismatch)
					srv += ' ⚠ 配置指向 ' + (d.server.requested || '（未设置）') + ' 不存在，实际回退';
				document.getElementById('st-server').textContent = srv;
				document.getElementById('st-conn').textContent =
					d.connected ? '已连接' : (d.hy2.running ? '未连接（看日志）' : '—');
				document.getElementById('st-shim').textContent = fmtSvc(d.shim);
			}).catch(function() {}).finally(function() {
				refreshing = false;
				if (refreshQueued) { refreshQueued = false; refresh(); }
			});
		}
		poll.add(refresh, 2);
		refresh();

		return E('div', {}, [
			E('h2', {}, 'Hysteria2 客户端'),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '状态总览'), table,
				E('div', { 'style': 'margin-top:6px' }, [btn, msg])
			])
		]);
	},
	handleSaveApply: null, handleSave: null, handleReset: null
});
