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
                setTimeout(function(){ get_dbus(); get_log(); }, 800);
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
    return f;
}

function save(){ api(1, collect_fields()); }
function start_it(){ api(3, {}); }
function stop_it(){ api(4, {}); }
function restart_it(){ api(5, {}); }
function refresh(){ api(6, {}); }
function clear_log(){ api(2, {}); }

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

    <div class="apply_gen">
        <input class="button_gen" type="button" onclick="save()" value="提交">
        <input class="button_gen" type="button" onclick="start_it()" value="启动">
        <input class="button_gen" type="button" onclick="stop_it()" value="停止">
        <input class="button_gen" type="button" onclick="restart_it()" value="重启">
        <input class="button_gen" type="button" onclick="refresh()" value="刷新状态">
        <input class="button_gen" type="button" onclick="test_notify()" value="测试通知">
        <input class="button_gen" type="button" onclick="clear_log()" value="清除日志">
    </div>
    <div class="cf-hint" style="margin:6px 0;">更改配置后先“提交”，再按需“重启”。测试通知只保存上方 token/server/source 并发送，日志显示 <code>成功</code> 才算送达。<br>卸载：软件中心要求插件处于“关闭”状态，请先点“停止”（会同时关闭开关）再卸载。</div>

    <div style="margin:10px 5px;" class="splitLine"></div>
    <div style="margin:8px 0;">服务状态：<span id="cf_status_badge" class="cf-badge cf-warn">检测中...</span>　
        成功 <span id="cf_send_ok">0</span> · 失败 <span id="cf_send_fail">0</span></div>
    <div class="cf-hint">最近活动：<span id="cf_last_act"></span></div>
    <div class="cf-hint">最近发送：<span id="cf_last_send"></span></div>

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
    <textarea id="cf_log" class="cf-logbox" rows="14" readonly style="margin-top:8px;"></textarea>
</td></tr></table>
</td></tr></table>
</td><td width="10"></td></tr></table>
<div id="footer"></div>
</body>
</html>
