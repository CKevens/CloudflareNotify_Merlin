<!DOCTYPE html>
<html>
<head>
<meta http-equiv="Content-Type" content="text/html; charset=utf-8">
<link rel="stylesheet" type="text/css" href="/index_style.css">
<link rel="stylesheet" type="text/css" href="/form_style.css">
<link rel="stylesheet" type="text/css" href="/res/softcenter.css">
<script src="/js/jquery.js"></script>
<script src="/state.js"></script>
<script src="/general.js"></script>
<script src="/popup.js"></script>
<script src="/res/softcenter.js"></script>
<script>
/* Cloudflare Notify - ASUSGO softcenter Web UI（官方 /_api/ 形态） */
var dbus = {};
var _mod = 'cfnotify';

if (typeof E === 'undefined') { E = function(id){ return document.getElementById(id); }; }
function setVal(id, v){ var e = E(id); if (e && e.value !== v) e.value = v; }
function setChk(id, on){ var e = E(id); if (e) e.checked = !!on; }

function reload_Soft_Center(){
    try {
        if (window.history.length > 1) { window.history.back(); return; }
    } catch (e) {}
    location.href = "/Main_Soft_center.asp";
}

function init(){
    show_menu(menu_hook);
    get_dbus();
    get_log();
    get_history();
}
function menu_hook(){
    tabtitle[tabtitle.length-1] = new Array("", "Cloudflare Notify");
    tablink[tablink.length-1]  = new Array("", "Module_cfnotify.asp");
}

// 固件 httpdb 生成 /_api/ 响应时，若某个 dbus 值含真实换行/制表/控制字符会生成非法 JSON，
// 导致 V8 报 "Bad control character in string literal"。先剔除字面控制字符再解析。
function parse_api_json(txt){
    try {
        var clean = String(txt == null ? '' : txt).replace(/[\x00-\x1f\x7f]/g, ' ');
        return JSON.parse(clean);
    } catch (e) { return null; }
}

function get_dbus(){
    $.ajax({
        type: "GET", url: "/_api/" + _mod, dataType: "text", async: false, cache: false,
        success: function(txt){
            var d = parse_api_json(txt);
            if (!d || !d.result || !d.result[0]) { return; }
            dbus = d.result[0];
            E(_mod + '_enable').checked      = (dbus[_mod + '_enable'] == '1');
            E(_mod + '_wan_event').checked   = (dbus[_mod + '_wan_event'] == '1');
            E(_mod + '_ip_event').checked    = (dbus[_mod + '_ip_event'] == '1');
            E(_mod + '_boot_event').checked  = (dbus[_mod + '_boot_event'] == '1');
            E(_mod + '_token').value    = dbus[_mod + '_token'] || '';
            E(_mod + '_server').value   = dbus[_mod + '_server'] || 'https://ntfy.588816.xyz/send';
            E(_mod + '_source').value   = dbus[_mod + '_source'] || 'merlin-router';
            E('cf_version').textContent  = '当前版本：' + (dbus[_mod + '_version'] || '');
            E('cf_last_act').textContent = dbus[_mod + '_last_act'] || '暂无记录';
            E('cf_last_send').textContent= dbus[_mod + '_last_send'] || '暂无发送记录';
            E('cf_send_ok').textContent  = dbus[_mod + '_send_ok'] || '0';
            E('cf_send_fail').textContent= dbus[_mod + '_send_fail'] || '0';
            E('cf_stat_drop').textContent= dbus[_mod + '_stat_drop'] || '0';
            E('cf_status_cache').textContent = dbus[_mod + '_status_cache'] || '点“刷新状态”采集';
            // v1.1 新增配置回填
            setVal('cfnotify_level_min', dbus[_mod + '_level_min'] || 'P4');
            setVal('cfnotify_level_map', dbus[_mod + '_level_map'] || '');
            setVal('cfnotify_strike_n', dbus[_mod + '_strike_n'] || '3');
            setVal('cfnotify_quiet_from1', dbus[_mod + '_quiet_from1'] || '23:00');
            setVal('cfnotify_quiet_to1', dbus[_mod + '_quiet_to1'] || '07:00');
            setVal('cfnotify_quiet_levels', dbus[_mod + '_quiet_levels'] || 'P3,P4');
            setVal('cfnotify_dedup_win', dbus[_mod + '_dedup_win'] || '300');
            setVal('cfnotify_storm_max', dbus[_mod + '_storm_max'] || '10');
            setVal('cfnotify_hist_lines', dbus[_mod + '_hist_lines'] || '200');
            setChk('cfnotify_level_prefix', dbus[_mod + '_level_prefix'] === '1');
            setChk('cfnotify_quiet_enable', dbus[_mod + '_quiet_enable'] === '1');
            setChk('cfnotify_recovery', dbus[_mod + '_recovery'] === '1');
            setChk('cfnotify_collect_load', dbus[_mod + '_collect_load'] === '1');
            setChk('cfnotify_collect_mem', dbus[_mod + '_collect_mem'] === '1');
            setChk('cfnotify_collect_disk', dbus[_mod + '_collect_disk'] === '1');
            setChk('cfnotify_collect_clients', dbus[_mod + '_collect_clients'] === '1');
            setChk('cfnotify_collect_traffic', dbus[_mod + '_collect_traffic'] === '1');
            render_state(dbus[_mod + '_status']);
        },
        error: function(){ alert('配置读取失败，请刷新页面重试'); }
    });
}

function render_state(status){
    var badge = E('cf_status_badge');
    var map = {
        'RUNNING': ['服务运行中', 'cf-ok'],
        'STOPPED': ['已停止', 'cf-warn']
    };
    var m = map[status] || ['检测中', 'cf-warn'];
    badge.textContent = m[0];
    badge.className = 'cf-badge ' + m[1];
}

// POST /_api/ -> {id, method, params:[flag], fields:{...}}
function api(flag, fields, done){
    var id = parseInt(Math.random() * 100000000);
    $.ajax({
        url: '/_api/', type: 'POST', dataType: 'text', async: false, cache: false,
        data: JSON.stringify({
            id: id,
            method: _mod + '_config.sh',
            params: [flag],
            fields: fields || {}
        }),
        success: function(txt){
            var r = parse_api_json(txt);
            if (r && r.result == id) {
                setTimeout(function(){ get_dbus(); get_log(); get_history(); }, 800);
                if (done) done();
            }
        },
        error: function(){ alert('操作提交失败，请重试'); }
    });
}

function clean_token(s){
    return String(s == null ? '' : s).replace(/[\x00-\x1f\x7f]/g, '').replace(/^\s+|\s+$/g, '');
}

function collect_fields(){
    var f = {};
    f[_mod + '_enable']     = E(_mod + '_enable').checked ? '1' : '0';
    f[_mod + '_wan_event']  = E(_mod + '_wan_event').checked ? '1' : '0';
    f[_mod + '_ip_event']   = E(_mod + '_ip_event').checked ? '1' : '0';
    f[_mod + '_boot_event'] = E(_mod + '_boot_event').checked ? '1' : '0';
    f[_mod + '_token']      = clean_token(E(_mod + '_token').value);
    f[_mod + '_server']     = clean_token(E(_mod + '_server').value) || 'https://ntfy.588816.xyz/send';
    f[_mod + '_source']     = clean_token(E(_mod + '_source').value) || 'merlin-router';
    // v1.1 告警分级 / 静默 / 去重 / 采集配置
    f[_mod + '_level_min']    = E('cfnotify_level_min').value || 'P4';
    f[_mod + '_level_prefix'] = E('cfnotify_level_prefix').checked ? '1' : '0';
    f[_mod + '_level_map']    = clean_token(E('cfnotify_level_map').value);
    f[_mod + '_strike_n']     = clean_token(E('cfnotify_strike_n').value) || '3';
    f[_mod + '_quiet_enable'] = E('cfnotify_quiet_enable').checked ? '1' : '0';
    f[_mod + '_quiet_from1']  = clean_token(E('cfnotify_quiet_from1').value) || '23:00';
    f[_mod + '_quiet_to1']    = clean_token(E('cfnotify_quiet_to1').value) || '07:00';
    f[_mod + '_quiet_levels'] = clean_token(E('cfnotify_quiet_levels').value) || 'P3,P4';
    f[_mod + '_dedup_win']    = clean_token(E('cfnotify_dedup_win').value) || '300';
    f[_mod + '_storm_max']    = clean_token(E('cfnotify_storm_max').value) || '10';
    f[_mod + '_hist_lines']   = clean_token(E('cfnotify_hist_lines').value) || '200';
    f[_mod + '_recovery']     = E('cfnotify_recovery').checked ? '1' : '0';
    f[_mod + '_collect_load']    = E('cfnotify_collect_load').checked ? '1' : '0';
    f[_mod + '_collect_mem']     = E('cfnotify_collect_mem').checked ? '1' : '0';
    f[_mod + '_collect_disk']    = E('cfnotify_collect_disk').checked ? '1' : '0';
    f[_mod + '_collect_clients'] = E('cfnotify_collect_clients').checked ? '1' : '0';
    f[_mod + '_collect_traffic'] = E('cfnotify_collect_traffic').checked ? '1' : '0';
    return f;
}

function save(){ api(1, collect_fields()); }
function start_it(){ api(3, {}); }
function stop_it(){ api(4, {}); }
function restart_it(){ api(5, {}); }
function refresh(){ api(6, {}); }
function clear_log(){ api(2, {}); }
function set_silence(){
    var m = parseInt(E('cf_silence_min').value, 10);
    if (isNaN(m) || m < 0) { alert('请输入有效的分钟数'); return; }
    api(9, { [_mod + '_silence_min']: String(m) });
}
function clear_history(){ api(10, {}); }
function set_silence0(){ api(9, { [_mod + '_silence_min']: '0' }); }

function get_history(){
    $.ajax({
        url: '/_temp/' + _mod + '_history.log', type: 'GET', dataType: 'html', cache: false,
        success: function(s){
            var box = E('cf_history');
            if (!box) return;
            if (!s || !s.replace(/[\s]/g, '')) { box.value = '暂无历史记录'; return; }
            var lines = String(s).split('\n').filter(function(x){ return x.trim(); });
            lines.reverse();
            box.value = lines.slice(0, 100).join('\n');
        },
        error: function(){ var b = E('cf_history'); if (b) b.value = '历史读取失败'; }
    });
}

// 测试通知：只提交 token/server/source 三项，避免 collect_fields 的开关值未回填而误改配置
function test_notify(){
    var f = {
        [_mod + '_token']:  clean_token(E(_mod + '_token').value),
        [_mod + '_server']: clean_token(E(_mod + '_server').value) || 'https://ntfy.588816.xyz/send',
        [_mod + '_source']: clean_token(E(_mod + '_source').value) || 'merlin-router'
    };
    api(7, f);
}

// 自定义发送：把标题/内容/类型经 fields 写入临时 dbus，flag=8 消费后清除
function send_custom(){
    var ti = clean_token(E('cf_send_title').value);
    var co = String(E('cf_send_content').value || '').replace(/[\x00-\x1f\x7f]/g, ' ');
    if (!ti) { alert('请填写发送标题'); return; }
    var f = {
        [_mod + '_send_title']:   ti,
        [_mod + '_send_content']: co,
        [_mod + '_send_type']:    E('cf_send_type').value || 'manuINFO',
        [_mod + '_send_source']:  clean_token(E(_mod + '_source').value) || 'merlin-router'
    };
    api(8, f, function(){ E('cf_send_title').value = ''; E('cf_send_content').value = ''; });
}

function get_log(){
    $.ajax({
        url: '/_temp/' + _mod + '_log.txt', type: 'GET', dataType: 'html', cache: false,
        success: function(s){
            E('cf_log').value = s || '';
            E('cf_log').scrollTop = E('cf_log').scrollHeight;
        }
    });
}
</script>
<style>
.cf-badge{display:inline-block;padding:2px 10px;border-radius:10px;font-size:12px;margin-left:8px;}
.cf-ok{background:#e6f4ea;color:#137333;}
.cf-warn{background:#fef7e0;color:#b06000;}
.cf-hint{color:#888;font-size:12px;}
.cf-logbox{font-family:'Lucida Console',monospace;font-size:11px;width:100%;}
</style>
</head>
<body onload="init();">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>
<table class="content" align="center" cellpadding="0" cellspacing="0"><tr>
<td width="17">&nbsp;</td>
<td valign="top" width="202"><div id="mainMenu"></div><div id="subMenu"></div></td>
<td valign="top"><div id="tabMenu" class="submenuBlock"></div>
<table width="98%" border="0" align="left" cellpadding="0" cellspacing="0">
<tr><td align="left" valign="top">
<table width="760px" border="0" cellpadding="5" cellspacing="0" class="FormTitle" id="FormTitle">
<tr><td bgcolor="#4D595D" valign="top">
    <div style="float:left;" class="formfonttitle">Cloudflare Notify <span id="cf_version" class="cf-hint"></span></div>
    <div style="float:right; width:15px; height:25px;margin-top:10px">
        <img id="return_btn" onclick="reload_Soft_Center();" align="right" style="cursor:pointer;position:absolute;margin-left:-30px;margin-top:-25px;" title="返回软件中心" src="/images/backprev.png" onMouseOver="this.src='/images/backprevclick.png'" onMouseOut="this.src='/images/backprev.png'"></img>
    </div>
    <div style="margin:10px 5px; clear:both;" class="splitLine"></div>

    <table width="100%" border="1" cellpadding="4" cellspacing="0" class="FormTable">
        <tr>
            <th>启用插件</th>
            <td><input id="cfnotify_enable" class="switch" type="checkbox"> 开机自启 + 事件看门狗</td>
        </tr>
        <tr>
            <th>SEND_TOKEN</th>
            <td>
                <input id="cfnotify_token" class="input_ss_table" style="width:420px" type="password" autocomplete="off" placeholder="通知服务的 SEND_TOKEN">
                <div class="cf-hint">对接自建 Cloudflare Notify 服务；留空则不推送。Token 不明文回显。</div>
            </td>
        </tr>
        <tr>
            <th>发送端点</th>
            <td>
                <input id="cfnotify_server" class="input_ss_table" style="width:420px" value="https://ntfy.588816.xyz/send">
                <div class="cf-hint">默认官方线上端点；自建服务请改为 https://你的域名/send</div>
            </td>
        </tr>
        <tr>
            <th>默认来源标识</th>
            <td>
                <input id="cfnotify_source" class="input_ss_table" style="width:420px" value="merlin-router">
                <div class="cf-hint">推送消息中的 source 字段默认值，便于收件箱区分设备。</div>
            </td>
        </tr>
        <tr>
            <th>事件触发</th>
            <td>
                <label><input id="cfnotify_wan_event" type="checkbox"> WAN 上线 / 掉线推送</label>　
                <label><input id="cfnotify_ip_event" type="checkbox"> WAN IP 变化推送</label>　
                <label><input id="cfnotify_boot_event" type="checkbox"> 开机通知</label>
                <div class="cf-hint">由看门狗每分钟轮询，状态翻转才推送一次，不刷屏。首次启用只记录基线不推送。</div>
            </td>
        </tr>
    </table>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0; font-weight:bold;">告警分级与降噪（v1.1）</div>
    <table width="100%" border="1" cellpadding="4" cellspacing="0" class="FormTable">
        <tr>
            <th>最低推送级别</th>
            <td>
                <select id="cfnotify_level_min" class="input_ss_table">
                    <option value="P4">P4 调试（全部推送）</option>
                    <option value="P3">P3 提示及以上</option>
                    <option value="P2">P2 警告及以上</option>
                    <option value="P1">P1 仅严重</option>
                </select>
                <label style="margin-left:16px;"><input id="cfnotify_level_prefix" type="checkbox"> 标题加 [级别] 前缀</label>
                <div class="cf-hint">低于门槛的消息在发送前直接丢弃（记入历史，不消耗网络）。P1 最严重。</div>
            </td>
        </tr>
        <tr>
            <th>连续异常阈值</th>
            <td>
                <input id="cfnotify_strike_n" class="input_ss_table" style="width:60px" value="3"> 次
                <div class="cf-hint">WAN 掉线连续达到该次数才告警，过滤单次抖动；恢复即清零。填 1 为立即告警。</div>
            </td>
        </tr>
        <tr>
            <th>静默时段</th>
            <td>
                <label><input id="cfnotify_quiet_enable" type="checkbox"> 启用</label>　
                从 <input id="cfnotify_quiet_from1" class="input_ss_table" style="width:64px" value="23:00">
                到 <input id="cfnotify_quiet_to1" class="input_ss_table" style="width:64px" value="07:00">
                （支持跨午夜）　压制级别
                <input id="cfnotify_quiet_levels" class="input_ss_table" style="width:100px" value="P3,P4">
                <div class="cf-hint">静默期内仅压制列出的级别，P1 严重告警始终送达。被压制消息记入历史 DROP_QUIET。</div>
            </td>
        </tr>
        <tr>
            <th>去重窗口</th>
            <td>
                <input id="cfnotify_dedup_win" class="input_ss_table" style="width:70px" value="300"> 秒　
                每分钟上限 <input id="cfnotify_storm_max" class="input_ss_table" style="width:50px" value="10"> 条
                <div class="cf-hint">同一事件在窗口内只推一次；风暴限流防止异常时刷屏。0 表示不限。</div>
            </td>
        </tr>
        <tr>
            <th>自定义级别映射</th>
            <td>
                <input id="cfnotify_level_map" class="input_ss_table" style="width:420px" placeholder="例如 backupOK:P1,sysINFO:P2">
                <div class="cf-hint">可选。格式 类型:级别，逗号分隔；留空用内置映射。例：backupOK:P1,sysINFO:P2</div>
            </td>
        </tr>
        <tr>
            <th>恢复通告</th>
            <td>
                <label><input id="cfnotify_recovery" type="checkbox"> 故障时恢复后发送 [恢复] 消息</label>
            </td>
        </tr>
        <tr>
            <th>历史保留行数</th>
            <td>
                <input id="cfnotify_hist_lines" class="input_ss_table" style="width:70px" value="200"> 行（1-1000）
                <div class="cf-hint">历史与统计保存在内存临时目录，重启后清空；不占用闪存。</div>
            </td>
        </tr>
    </table>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0; font-weight:bold;">本机状态采集（轻量，默认仅负载/内存）</div>
    <table width="100%" border="1" cellpadding="4" cellspacing="0" class="FormTable">
        <tr>
            <th>采集项</th>
            <td>
                <label><input id="cfnotify_collect_load" type="checkbox"> 负载</label>　
                <label><input id="cfnotify_collect_mem" type="checkbox"> 内存</label>　
                <label><input id="cfnotify_collect_disk" type="checkbox"> 存储</label>　
                <label><input id="cfnotify_collect_clients" type="checkbox"> 在线设备数</label>　
                <label><input id="cfnotify_collect_traffic" type="checkbox"> 接口流量</label>
                <div class="cf-hint">仅读取本机 /proc 与 nvram，无网络开销；存储/设备/流量默认关闭以省资源。</div>
            </td>
        </tr>
    </table>

    <div class="apply_gen">
        <input class="button_gen" type="button" onclick="save()" value="提交">
        <input class="button_gen" type="button" onclick="start_it()" value="启动">
        <input class="button_gen" type="button" onclick="stop_it()" value="停止">
        <input class="button_gen" type="button" onclick="restart_it()" value="重启">
        <input class="button_gen" type="button" onclick="refresh()" value="刷新状态">
        <input class="button_gen" type="button" onclick="test_notify()" value="测试通知">
        <input class="button_gen" type="button" onclick="clear_log()" value="清除日志">
    </div>
    <div class="apply_gen" style="margin-top:6px;">
        临时免打扰 <input id="cf_silence_min" class="input_ss_table" style="width:56px" value="30"> 分钟
        <input class="button_gen" type="button" onclick="set_silence()" value="开启免打扰">
        <input class="button_gen" type="button" onclick="set_silence0()" value="取消免打扰">
        <span class="cf-hint">（0=取消；免打扰期内 P1 严重告警仍送达）</span>
    </div>
    <div class="cf-hint" style="margin:6px 0;">更改配置后先“提交”，再按需“重启”。测试通知只保存上方 token/server/source 并发送，日志显示 <code>成功</code> 才算送达。<br>卸载：软件中心要求插件处于“关闭”状态，请先点“停止”（会同时关闭开关）再卸载。</div>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0;">服务状态：<span id="cf_status_badge" class="cf-badge cf-warn">检测中...</span>　
        成功 <span id="cf_send_ok">0</span> · 失败 <span id="cf_send_fail">0</span> · 过滤丢弃 <span id="cf_stat_drop">0</span></div>
    <div class="cf-hint">最近活动：<span id="cf_last_act"></span></div>
    <div class="cf-hint">最近发送：<span id="cf_last_send"></span></div>
    <div class="cf-hint">本机状态：<span id="cf_status_cache">点“刷新状态”采集</span></div>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0; font-weight:bold;">手动发送一条消息</div>
    <table width="100%" border="1" cellpadding="4" cellspacing="0" class="FormTable">
        <tr><th>标题</th><td><input id="cf_send_title" class="input_ss_table" style="width:420px" placeholder="消息标题"></td></tr>
        <tr><th>内容</th><td><textarea id="cf_send_content" class="input_ss_table" style="width:420px;height:60px" placeholder="消息正文"></textarea></td></tr>
        <tr><th>类型</th><td>
            <select id="cf_send_type" class="input_ss_table">
                <option value="manuINFO">manuINFO（手动）</option>
                <option value="sysINFO">sysINFO（系统）</option>
                <option value="alertWARN">alertWARN（告警）</option>
                <option value="backupOK">backupOK（备份）</option>
            </select>
        </td></tr>
    </table>
    <div class="apply_gen" style="margin-top:8px;">
        <input class="button_gen" type="button" onclick="send_custom()" value="发送">
    </div>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0; font-weight:bold;">推送历史（最新在前，含 DROP_* 丢弃原因）</div>
    <textarea id="cf_history" class="cf-logbox" rows="10" readonly style="margin-top:4px;">加载中...</textarea>
    <div class="apply_gen" style="margin-top:6px;">
        <input class="button_gen" type="button" onclick="get_history()" value="刷新历史">
        <input class="button_gen" type="button" onclick="clear_history()" value="清除历史">
    </div>
    <div class="cf-hint">格式：时间|级别|类型|来源|标题|状态|渠道|诊断。OK=已送达，FAIL=发送失败，DROP_*=按规则过滤。</div>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0; font-weight:bold;">运行日志</div>
    <textarea id="cf_log" class="cf-logbox" rows="14" readonly style="margin-top:8px;"></textarea>
</td></tr></table>
</td></tr></table>
</td><td width="10"></td></tr></table>
<div id="footer"></div>
</body>
</html>
