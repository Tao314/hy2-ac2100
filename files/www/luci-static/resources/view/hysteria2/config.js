'use strict';
'require view';
'require form';
'require fs';
'require uci';
'require ui';

function api(args) {
	return fs.exec('/usr/bin/hy2api', args).then(function(res) {
		return JSON.parse(res.stdout || '{}');
	});
}

return view.extend({
	load: function() {
		/* ping runs after render (below) so the page paints at once
		   instead of waiting ~3s for node latency tests. */
		return uci.load('hysteria2');
	},
	render: function() {
		var ping = {};
		var m, s, o;

		m = new form.Map('hysteria2', 'Hysteria2 客户端',
			'服务器列表：点「应用」切换到该节点并自动重启 Hy2。添加节点时别名用英文或数字，添加后点「修改」填写地址、密码等参数。');

		s = m.section(form.GridSection, 'server', '服务器列表');
		s.addremove = true;
		s.anonymous = false;
		s.addbtntitle = '添加节点';

		o = s.option(form.DummyValue, 'server_host', '地址');
		o = s.option(form.DummyValue, 'server_port', '端口');

		/* GridSection cells render via textvalue(), bypassing rawhtml;
		   return DOM nodes so markup is not escaped as text. */
		o = s.option(form.DummyValue, '_test', '连接测试');
		o.textvalue = function(section_id) {
			return E('span', { 'id': 'hy2test-' + section_id }, '…');
		};

		o = s.option(form.DummyValue, '_state', '状态');
		o.textvalue = function(section_id) {
			if (uci.get('hysteria2', 'client', 'active') == section_id)
				return E('span', {}, [
					E('span', { 'style': 'color:#2e9e44;text-shadow:0 0 4px #2e9e44' }, '●'),
					' 使用中'
				]);
			return E('button', {
				'type': 'button',
				'class': 'btn cbi-button-apply',
				'data-sec': section_id
			}, '应用');
		};

		/* node edit fields (modal) */
		o = s.option(form.Value, 'server_host', '服务器地址');
		o.modalonly = true; o.rmempty = false;
		o = s.option(form.Value, 'server_port', '服务器端口');
		o.modalonly = true; o.datatype = 'port'; o.rmempty = false;
		o = s.option(form.Value, 'auth', '连接密码');
		o.modalonly = true; o.password = true; o.rmempty = false;
		o = s.option(form.Flag, 'obfs_enabled', '启用 Salamander 混淆');
		o.modalonly = true;
		o = s.option(form.Value, 'obfs_password', '混淆密码');
		o.modalonly = true; o.password = true; o.depends('obfs_enabled', '1');
		o = s.option(form.Value, 'sni', 'TLS SNI');
		o.modalonly = true;
		o = s.option(form.Flag, 'insecure', '跳过证书校验（insecure）');
		o.modalonly = true;

		s = m.section(form.NamedSection, 'client', 'client', '监听设置',
			'SOCKS5 / HTTP 代理监听（全局一份，不随节点变化）。保存后请到「服务控制」页重启 Hy2 生效。');
		o = s.option(form.Value, 'socks_addr', 'SOCKS5 监听地址');
		o = s.option(form.Value, 'socks_port', 'SOCKS5 端口'); o.datatype = 'port';
		o = s.option(form.Value, 'http_addr', 'HTTP 代理监听地址');
		o = s.option(form.Value, 'http_port', 'HTTP 代理端口'); o.datatype = 'port';
		o = s.option(form.Value, 'bw_up', 'Brutal 带宽上行 (Mbps)',
			'Brutal 拥塞控制声明带宽：填实际带宽的 80%，填 0 关 Brutal 走 BBR（推荐）。填太高会超发自堵、速度塌。服务器上限 50 Mbps。保存后重启 Hy2 生效。');
		o.datatype = 'uinteger'; o.placeholder = '0'; o.rmempty = true;
		o = s.option(form.Value, 'bw_down', 'Brutal 带宽下行 (Mbps)',
			'同上行：填实际带宽的 80%，填 0 关 Brutal 走 BBR。服务器上限 50 Mbps。');
		o.datatype = 'uinteger'; o.placeholder = '0'; o.rmempty = true;

		s = m.section(form.NamedSection, 'bypass', 'bypass', '直连名单（手动例外）',
			'默认自动区分：国内 IP 自动直连、国外 IP 走代理，国内网站不用填。名单只填例外：IP 是国外的但仍要强制直连的域名，一行一个，子域名一并直连。保存即生效。Hy2 服务器 IP 自动直连，不用填。');
		/* compact batch edit: one textarea, list <-> lines */
		function listOption(name, title, desc, re, errmsg) {
			var opt = s.option(form.TextValue, name, title, desc);
			opt.rows = 8; opt.wrap = 'off';
			opt.cfgvalue = function(section_id) {
				var v = uci.get('hysteria2', section_id, name);
				return (Array.isArray(v) ? v : (v ? [v] : [])).join('\n');
			};
			opt.write = function(section_id, value) {
				var items = (value || '').split(/\s+/).filter(Boolean);
				for (var i = 0; i < items.length; i++)
					if (!re.test(items[i])) throw new Error(errmsg + ': ' + items[i]);
				if (items.length) uci.set('hysteria2', section_id, name, items);
				else uci.unset('hysteria2', section_id, name);
			};
			opt.remove = function(section_id) {
				uci.unset('hysteria2', section_id, name);
			};
			return opt;
		}
		listOption('bypass_domain', '直连域名', '如 example.com，一行一个',
			/^[A-Za-z0-9-]+\.[A-Za-z0-9.-]+$/, '域名格式不对');
		listOption('bypass_ip', '直连 IP', '单个 IP 或网段，一行一个',
			/^\d+\.\d+\.\d+\.\d+\/?\d*$/, 'IP 格式不对');
		o = s.option(form.Value, 'dns', '直连 DNS', '直连域名解析用的 DNS，留空默认 223.5.5.5');
		o.datatype = 'ip4addr'; o.placeholder = '223.5.5.5'; o.rmempty = true;

		var node = m.render();
		api(['ping']).then(function(r) {
			ping = r || {};
			Object.keys(ping).forEach(function(sec) {
				var el = document.getElementById('hy2test-' + sec);
				if (!el) return;
				var v = ping[sec];
				el.style.color = v && v.ok ? 'green' : 'red';
				el.textContent = v && v.ok ? (v.ms ? v.ms + ' ms' : 'ok') : 'fail';
			});
		}).catch(function() {});
		node.then(function(el) {
			el.addEventListener('click', function(ev) {
				var b = ev.target.closest('button[data-sec]');
				if (!b) return;
				b.disabled = true; b.textContent = '处理中…';
				api(['action', 'apply_node', b.getAttribute('data-sec')]).then(function(d) {
					if (d.ok) { b.textContent = '完成'; setTimeout(function() { location.reload(); }, 600); }
					else { b.disabled = false; b.textContent = '应用'; ui.addNotification(null, E('p', d.msg || '失败')); }
				}).catch(function() { b.disabled = false; b.textContent = '应用'; });
			});
		});
		return node;
	},
	handleSaveApply: function(ev, mode) {
		return this.handleSave(ev).then(function() {
			return fs.exec('/usr/bin/hy2api', ['action', 'bypass_apply']);
		}).then(function() {
			ui.addNotification(null, E('p', '已保存，直连名单已生效'));
		});
	}
});
