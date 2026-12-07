#!/bin/sh
# =============================================================================
# cfnotify_sender.sh - Cloudflare Notify 公共发送模块（rogsoft 官方 sender 范式）
#
# 本模块既可被 source 调用（供 config.sh / 其他插件 / 用户脚本复用），
# 也可直接带参数执行（作为最简 CLI 发送入口）。
#
#   【方式 A：source 调用，推荐给插件内部/其他脚本】
#     source /koolshare/scripts/cfnotify_sender.sh
#     cfnotify_load_config                      # 从 dbus 载入配置（source 后按需调用）
#     cfnotify_send "<title>" "<content>" [type] [source] [level]
#     # 成功返回 0；失败返回 1；诊断见全局变量 $cfnotify_last_diag / $cfnotify_last_resp
#     # [level] 可选（P1-P4），传入则覆盖 type 映射；不传维持 v1.0 行为不变
#
#   【方式 B：直接执行，供 cron / 事件钩子 / 手工调用】
#     /koolshare/scripts/cfnotify_sender.sh "<title>" "<content>" [type] [source] [level]
#
# 配置来源（dbus 单一数据源，由 Web 页写入）：
#   cfnotify_token   = 服务 SEND_TOKEN（敏感，留空则跳过发送并返回 0）
#   cfnotify_server  = 发送端点，默认 https://example.com/send
#   cfnotify_source  = 默认来源标识，默认 merlin-router
# source / type 未在参数给出时回退到配置值 / 默认值。
#
# 设计要点（对照官方 routerhook_sender.sh / cloudflaretunnel_sender.sh）：
#   - 裸 curl，零 command -v 前置探测（同固件 base.sh 已证明 curl 可用）
#   - curl -G --data-urlencode：URL 编码交给 curl，不依赖 busybox od/sed
#     （历史故障：od -An -tx1 带地址前缀、busybox sed 不支持 \{6,\} 区间量词）
#   - HTTP 401/5xx 默认仍返回 0（假成功）：用 -w 捕获状态码 + 响应体 ok:true 双重校验
#   - Token 只走请求参数，不写持久文件、不回显明文；日志脱敏（前4+后4+长度）
#   - 成功/失败用 logger 记录（固件惯例），诊断写入全局变量供上层读取
# =============================================================================

# 默认值（可被 cfnotify_load_config 覆盖）
CFNOTIFY_DEFAULT_SERVER="https://example.com/send"
CFNOTIFY_DEFAULT_SOURCE="merlin-router"
CFNOTIFY_TIMEOUT=15
# v1.1 性能治理：连接超时独立收敛 + 响应体大小上限，避免异常端点拖垮看门狗
# 实际取值在 cfnotify_send 内读取（source 与直接执行两种入口都能拿到 dbus 值）
CFNOTIFY_CONN_TIMEOUT=10
CFNOTIFY_MAX_FILESIZE=65536

cfnotify_server="${cfnotify_server:-$CFNOTIFY_DEFAULT_SERVER}"
cfnotify_source="${cfnotify_source:-$CFNOTIFY_DEFAULT_SOURCE}"

# 全局诊断变量（每次 send 重置）
cfnotify_last_diag=""
cfnotify_last_resp=""
cfnotify_last_http=""

# 去首尾空白（空格/Tab/CR/LF）——Web 表单复制粘贴最易把 token 带脏，导致 401
_cfn_trim() {
    _s="$1"
    _s=$(printf '%s' "$_s" | tr -d '\r\n')
    while :; do
        case "$_s" in
            ' '*|'	'*) _s=${_s#?} ;;
            *) break ;;
        esac
    done
    while :; do
        case "$_s" in
            *' '|*'	') _s=${_s%?} ;;
            *) break ;;
        esac
    done
    printf '%s' "$_s"
}

# Token 脱敏：前 4 + 后 4 + 长度，便于核对但不泄露明文
_cfn_mask_token() {
    _t="$1"
    _len=${#_t}
    if [ "$_len" -le 8 ]; then
        printf '***(len=%s)' "$_len"
        return
    fi
    _head=$(printf '%s' "$_t" | cut -c1-4)
    _tail=$(printf '%s' "$_t" | tail -c 4)
    printf '%s...%s(len=%s)' "$_head" "$_tail" "$_len"
}

# 从 dbus 载入配置。由调用方在 source 后显式执行（避免 source 时产生副作用）。
# 使用 eval $(dbus export cfnotify_) 一次性导入，兼容固件标准用法。
cfnotify_load_config() {
    eval $(dbus export cfnotify_ 2>/dev/null)
    cfnotify_server=$(_cfn_trim "${cfnotify_server:-}")
    cfnotify_source=$(_cfn_trim "${cfnotify_source:-}")
    [ -n "$cfnotify_server" ] || cfnotify_server="$CFNOTIFY_DEFAULT_SERVER"
    [ -n "$cfnotify_source" ] || cfnotify_source="$CFNOTIFY_DEFAULT_SOURCE"
}

# 是否已配置 token
cfnotify_configured() {
    [ -n "$(_cfn_trim "${cfnotify_token:-}" 2>/dev/null)" ]
}

# 解析服务成功响应：{"ok":true,...}。兼容 ok 后带空格。
_cfn_resp_ok() {
    _rf="$1"
    [ -f "$_rf" ] || return 1
    [ -s "$_rf" ] || return 1
    grep -qiE '"ok"[[:space:]]*:[[:space:]]*true' "$_rf" && return 0
    return 1
}

# 发送一条消息。
#   cfnotify_send <title> <content> [type] [source] [level]
# 成功 0 / 失败 1；未配置 token 视为“无需发送”，返回 0 且 diag 标注 skip。
# [level] 仅写入 type 之外的诊断标记（P1-P4），不改变 v1.0 的 URL 与校验行为。
cfnotify_send() {
    _title="$1"
    _content="$2"
    _type="$3"
    _source="$4"
    _level="$5"
    cfnotify_last_diag=""
    cfnotify_last_resp=""
    cfnotify_last_http=""

    _tok=$(_cfn_trim "${cfnotify_token:-}" 2>/dev/null)
    if [ -z "$_tok" ]; then
        cfnotify_last_diag="未配置 SEND_TOKEN，跳过发送"
        return 0
    fi
    # 脱敏占位端点不是真实服务：未填写自己的端点前不发包，避免误投到保留域名
    case "$cfnotify_server" in
        *example.com*|*你的域名*|*your-domain*)
            cfnotify_last_diag="发送端点仍是示例占位符，未配置真实端点，跳过发送"
            return 0 ;;
    esac
    [ -n "$_type" ] || _type="manuINFO"
    _source=$(_cfn_trim "$_source")
    [ -n "$_source" ] || _source="$cfnotify_source"
    [ -n "$cfnotify_server" ] || cfnotify_server="$CFNOTIFY_DEFAULT_SERVER"
    # 超时/大小上限在调用时读取，兼容 source 与直接执行两种入口
    _conn_to="${cfnotify_curl_conn_timeout:-10}"
    _max_size="${cfnotify_curl_max_filesize:-65536}"
    case "$_conn_to" in ''|*[!0-9]*) _conn_to=10 ;; esac
    case "$_max_size" in ''|*[!0-9]*) _max_size=65536 ;; esac

    _pid=$$
    _out="/tmp/cfnotify.snd_out.$_pid"
    _errfile="/tmp/cfnotify.snd_err.$_pid"
    _codefile="/tmp/cfnotify.snd_code.$_pid"
    : > "$_out" 2>/dev/null; : > "$_errfile" 2>/dev/null; : > "$_codefile" 2>/dev/null

    # curl -G --data-urlencode：中文/空格/& 全部由 curl 正确编码；
    # -w 捕获 HTTP 状态码写入 $_codefile，响应体保留在 $_out 供 ok:true 校验与诊断。
    curl --noproxy '*' -s --connect-timeout "$_conn_to" \
        --max-filesize "$_max_size" -m "$CFNOTIFY_TIMEOUT" -G \
        --data-urlencode "token=$_tok" \
        --data-urlencode "title=$_title" \
        --data-urlencode "content=$_content" \
        --data-urlencode "source=$_source" \
        --data-urlencode "type=$_type" \
        -o "$_out" -w '%{http_code}' "$cfnotify_server" >"$_codefile" 2>>"$_errfile"
    _crc=$?
    _httpcode=$(tr -d '\r\n' < "$_codefile" 2>/dev/null)
    cfnotify_last_http="$_httpcode"
    rm -f "$_codefile"
    _cresp=$(sed -n '1p' "$_out" 2>/dev/null | tr -d '\r' | cut -c1-200)
    cfnotify_last_resp="$_cresp"

    case "$_httpcode" in
        2??) _codeok=1 ;;
        *)   _codeok=0 ;;
    esac
    if [ $_crc -eq 0 ] && [ $_codeok -eq 1 ] && _cfn_resp_ok "$_out"; then
        _lvl_tag=""; [ -n "$_level" ] && _lvl_tag=", level=$_level"
        cfnotify_last_diag="OK (HTTP $_httpcode, type=$_type, source=$_source$_lvl_tag)"
        logger "[cfnotify]: ${_type} 推送成功（HTTP $_httpcode）"
        rm -f "$_out" "$_errfile"
        return 0
    fi

    _cerr=$(sed -n '1p' "$_errfile" 2>/dev/null | tr -d '\r')
    cfnotify_last_diag="失败[HTTP ${_httpcode:-000} curl=${_crc}] err[${_cerr:-无}] resp[${_cresp:-空}]"
    case "$_cresp" in
        *'invalid token'*|*'invalid_token'*|*'Unauthorized'*)
            cfnotify_last_diag="${cfnotify_last_diag}；Token 无效，当前保存值 $(_cfn_mask_token "$_tok")（非明文），请核对 SEND_TOKEN 后重新提交"
            ;;
    esac
    logger "[cfnotify]: ${_type} 推送失败！${cfnotify_last_diag}"
    rm -f "$_out" "$_errfile"
    return 1
}

# 直接执行入口：从位置参数发送（不做 dbus 读取，除非环境已导出变量）
if [ "${0##*/}" = "cfnotify_sender.sh" ]; then
    # 尝试从 dbus 载入（若可用），使直接执行也能拿到 token
    # 用 type（POSIX 内建）：arm380 busybox ash 无 command 内建（command -v 报 127），
    # 会导致直接 CLI 执行时永远读不到 dbus token。type 在 ash/bash/dash 均可用。
    if type dbus >/dev/null 2>&1; then
        cfnotify_load_config
    fi
    cfnotify_send "$1" "$2" "$3" "$4" "$5"
    _rc=$?
    printf '%s\n' "${cfnotify_last_diag:-}"
    exit $_rc
fi
