'use strict';
'require view';
'require fs';

return view.extend({
	render: function() {
		var msg = E('span', { 'style': 'margin-left:8px' });
		var preHy2 = E('pre', { 'style': 'white-space:pre-wrap;font-size:11px;max-height:400px;overflow:auto' }, '加载中…');
		var preShim = E('pre', { 'style': 'white-space:pre-wrap;font-size:11px;max-height:300px;overflow:auto' }, '加载中…');
		var btn = E('button', { 'class': 'btn', 'click': load }, '刷新日志');
		function load() {
			btn.disabled = true; msg.textContent = '处理中…';
			fs.exec('/usr/bin/hy2api', ['logs']).then(function(res) {
				var d = JSON.parse(res.stdout || '{}');
				preHy2.textContent = d.hy2 || '暂无日志';
				preShim.textContent = d.shim || '暂无日志';
				msg.textContent = '完成';
			}).catch(function(e) {
				msg.textContent = '失败';
				preHy2.textContent = '日志读取失败：' + (e && e.message ? e.message : e);
				preShim.textContent = '暂无日志';
			})
			.finally(function() { btn.disabled = false; });
		}
		load();
		return E('div', {}, [
			E('h2', {}, 'Hysteria2 客户端'),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, '日志'),
				E('div', {}, [btn, msg]),
				E('h4', {}, 'Hy2 日志（最近 30 行）'), preHy2,
				E('h4', {}, '垫片日志（TCP/UDP，最近 30 行）'), preShim
			])
		]);
	},
	handleSaveApply: null, handleSave: null, handleReset: null
});
