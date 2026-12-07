#!/bin/sh
# =============================================================================
# cfnotify_config.sh - CloudflareNotify_Merlin 服务/控制脚本
# 面向 NETGEAR RAX50 · Asuswrt-Merlin 386.7_2 (ASUSGO softcenter, hnd 平台)
#
# 遵循官方包形态：dbus 单一配置源 / http_response 回调 / /_api 通信 / /tmp/upload 日志
#
# 调用约定：
#   init.d 软链 / cron：  cfnotify_config.sh {start|stop|restart|check}
#   对外发送接口：        cfnotify_config.sh send "<title>" "<content>" [type] [source]
#   Web UI 经 /_api/POST：软中心先写 fields 到 dbus，再执行
#                         cfnotify_config.sh <id> <flag>
#       $1 = id（原样回显给 http_response，前端据此判断完成）
#       $2 = flag：1=提交应用 2=清日志 3=启动 4=停止 5=重启 6=刷新状态
#                  7=测试通知 8=发送自定义消息
#   flag 也兼容直接放在 $1 的软中心实现。
#
# 触发时机（参考 serverchan）：
#   - 手动测试（Web 按钮 / CLI send）
#   - WAN 状态翻转（上线/掉线）——check 看门狗轮询 nvram，状态变化才推送
#   - WAN/IP 地址变化——同上，避免刷屏
#   - 开机通知——start 时按开关发送一次
#   - 外部脚本/事件钩子——通过 send 子命令或 source sender 模块
#
# 设计要点：
#   - 常驻形态是 cron 看门狗（每分钟 check），无后台进程、无 PID 依赖，
#     避免与固件进程管理冲突；start=注册 cron，stop=移除 cron。
#   - 发送逻辑全部委托 sender 模块（source 调用），本脚本只负责触发判定与组装消息。
#   - 状态翻转判定用 /tmp 标记文件，进程重启不丢；用户主动 stop 会重置基线避免误报。
# =============================================================================

source /koolshare/scripts/base.sh 2>/dev/null
source /koolshare/scripts/cfnotify_sender.sh 2>/dev/null
alias echo_date='echo 【$(TZ=UTC-8 date -R +%Y年%m月%d日\ %X)】:'
eval $(dbus export cfnotify_ 2>/dev/null)

# http_response 兜底（正常由 base.sh 提供；缺失时保证前端不卡死）
type http_response >/dev/null 2>&1 || http_response() { echo "{\"result\":\"$1\"}"; }

NAME=cfnotify
LOG_FILE=/tmp/upload/cfnotify_log.txt
CRON_NAME=cfnotify_watchdog

VERSION=1.0.0
LOG_MAX_KB=${cfnotify_log_maxkb:-1024}

# 事件状态基线文件（记录上次已知的 WAN/IP 状态，翻转才推送）
WAN_STATE_FILE=/tmp/cfnotify.wan_state
WAN_IP_FILE=/tmp/cfnotify.wan_ip
LAST_SEND_FILE=/tmp/cfnotify.last_send

dbg() { echo_date "$*" >> "$LOG_FILE" 2>/dev/null; }

# ---------------------------------------------------------------------------
# 状态与统计写入 dbus，前端 GET /_api/cfnotify 一次拿全
# ---------------------------------------------------------------------------
set_state() {
    dbus set cfnotify_status="$1" 2>/dev/null
    dbus set cfnotify_last_act="$(date '+%F %T') $2" 2>/dev/null
}
bump_counter() {
    # $1=ok|fail
    _k="cfnotify_send_ok"; [ "$1" = "fail" ] && _k="cfnotify_send_fail"
    _n=$(dbus get "$_k" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    dbus set "$_k"=$((_n + 1)) 2>/dev/null
}

# ---------------------------------------------------------------------------
# 统一发送包装：调用 sender，写统计/最近结果/日志
#   _cfn_send_wrap <type> <title> <content> [source]
# ---------------------------------------------------------------------------
_cfn_send_wrap() {
    _t="$1"; _ti="$2"; _co="$3"; _src="$4"
    if cfnotify_send "$_ti" "$_co" "$_t" "$_src"; then
        bump_counter ok
        echo "OK|$(date '+%F %T')|$_t|$_ti" > "$LAST_SEND_FILE" 2>/dev/null
        dbus set cfnotify_last_send="$(date '+%F %T') 成功 · $_t · $_ti" 2>/dev/null
        dbg "通知已送达（$_t）：$_ti — ${cfnotify_last_diag}"
        return 0
    fi
    bump_counter fail
    echo "FAIL|$(date '+%F %T')|$_t|$_ti" > "$LAST_SEND_FILE" 2>/dev/null
    dbus set cfnotify_last_send="$(date '+%F %T') 失败 · $_t · ${cfnotify_last_http:-000}" 2>/dev/null
    dbg "通知失败（$_t）：$_ti — ${cfnotify_last_diag}"
    return 1
}

# 对外 CLI 接口：cfnotify_config.sh send "<title>" "<content>" [type] [source]
cli_send() {
    _title="$1"; _content="$2"; _type="$3"; _source="$4"
    [ -n "$_title" ] || { echo "usage: cfnotify_config.sh send <title> <content> [type] [source]"; return 2; }
    [ -n "$_type" ] || _type="manuINFO"
    _cfn_send_wrap "$_type" "$_title" "$_content" "$_source"
    return $?
}

# 测试通知：manuINFO，服务端确认才算成功
test_notify() {
    if ! cfnotify_configured; then
        dbg "测试通知失败：请先填写 SEND_TOKEN 并“提交”"
        return 1
    fi
    if _cfn_send_wrap 'manuINFO' 'CloudflareNotify 测试消息' \
        "如果你收到这条消息，说明通知配置正确。时间 $(date '+%F %T')。"; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# WAN / IP 事件检测（serverchan 式触发，状态翻转才推送、不刷屏）
# ---------------------------------------------------------------------------
_get_wan_state() {
    # 返回 up / down / unknown；优先看 ipaddr，再看 state_t
    _ip=$(nvram get wan0_ipaddr 2>/dev/null)
    if [ -n "$_ip" ] && [ "$_ip" != "0.0.0.0" ]; then
        echo "up|$_ip"; return
    fi
    _st=$(nvram get wan0_state_t 2>/dev/null)
    case "$_st" in
        2|up|UP|connected|CONNECTED)
            [ -z "$_ip" ] && _ip="(dhcp)"
            echo "up|$_ip" ;;
        *)
            echo "down|" ;;
    esac
}

check_wan_event() {
    [ "${cfnotify_enable:-0}" = "1" ] || return 0
    [ "${cfnotify_wan_event:-0}" = "1" ] || return 0

    _cur=$(_get_wan_state)
    _state=${_cur%%|*}
    _ip=${_cur#*|}
    _prev=$(cat "$WAN_STATE_FILE" 2>/dev/null)
    _prev_ip=$(cat "$WAN_IP_FILE" 2>/dev/null)

    # 首次运行：只记录基线，不推送（避免刚装/开机就误报告警）
    if [ -z "$_prev" ]; then
        printf '%s' "$_state" > "$WAN_STATE_FILE"
        printf '%s' "$_ip" > "$WAN_IP_FILE"
        dbg "WAN 事件基线已记录：$_state / ${_ip:-无IP}"
        return 0
    fi

    if [ "$_state" != "$_prev" ]; then
        printf '%s' "$_state" > "$WAN_STATE_FILE"
        printf '%s' "$_ip" > "$WAN_IP_FILE"
        _ts="$(date '+%F %T')"
        if [ "$_state" = "up" ]; then
            _cfn_send_wrap 'wanONLINE' '路由器 WAN 已上线' \
                "WAN 连接已建立，IP：${_ip:-未知}，时间 $_ts。"
        else
            _cfn_send_wrap 'wanOFFLINE' '路由器 WAN 已掉线' \
                "WAN 连接中断，请检查运营商/网线，时间 $_ts。"
            : > "$WAN_IP_FILE"
        fi
        return 0
    fi

    # 状态仍 up，但 IP 变化（动态 IP / 重拨）
    if [ "${cfnotify_ip_event:-0}" = "1" ] && [ "$_state" = "up" ] \
       && [ -n "$_ip" ] && [ "$_ip" != "$_prev_ip" ]; then
        printf '%s' "$_ip" > "$WAN_IP_FILE"
        _cfn_send_wrap 'ipCHANGED' '路由器公网 IP 变化' \
            "WAN IP 由 ${_prev_ip:-未知} 变为 $_ip，时间 $(date '+%F %T')。"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 服务生命周期
# ---------------------------------------------------------------------------
rotate_log() {
    [ -f "$LOG_FILE" ] || return 0
    _kb=$(du -k "$LOG_FILE" 2>/dev/null | awk '{print $1}')
    if [ -n "$_kb" ] && [ "$_kb" -gt "$LOG_MAX_KB" ] 2>/dev/null; then
        _tmp="${LOG_FILE}.rot.$$"
        tail -n 500 "$LOG_FILE" > "$_tmp" 2>/dev/null && {
            mv "$_tmp" "$LOG_FILE" 2>/dev/null && dbg "日志已轮转（>${LOG_MAX_KB}KB）"
        }
        rm -f "$_tmp"
    fi
    return 0
}

start_it() {
    mkdir -p "$(dirname "$LOG_FILE")"
    rotate_log
    dbus set cfnotify_enable=1 2>/dev/null
    cfnotify_enable=1

    # 注册看门狗（先删后加保证幂等），cron 最小粒度 1 分钟
    cru d "$CRON_NAME" 2>/dev/null
    cru a "$CRON_NAME" "*/1 * * * * /koolshare/scripts/${NAME}_config.sh check >/dev/null 2>&1" 2>/dev/null

    # 建立事件基线：若已有基线则保留，否则以当前状态初始化，避免开机误报
    if [ ! -f "$WAN_STATE_FILE" ]; then
        _cur=$(_get_wan_state)
        printf '%s' "${_cur%%|*}" > "$WAN_STATE_FILE"
        printf '%s' "${_cur#*|}" > "$WAN_IP_FILE"
    fi

    set_state "RUNNING" "服务已启动（看门狗已注册）"
    dbg "===== 服务启动：cfnotify v$VERSION ====="

    # 开机通知（可选）：仅在显式 start 时发一次，check 不触发
    if [ "${cfnotify_boot_event:-0}" = "1" ] && cfnotify_configured; then
        _cur=$(_get_wan_state)
        _cfn_send_wrap 'bootNOTIFY' '路由器已开机' \
            "路由器已开机并完成通知服务初始化。WAN：${_cur%%|*}，IP：${_cur#*|}，时间 $(date '+%F %T')。"
    fi
    return 0
}

stop_it() {
    cru d "$CRON_NAME" 2>/dev/null
    dbus set cfnotify_enable=0 2>/dev/null
    cfnotify_enable=0
    # 清除事件基线：下次启动重建，避免把停机期间的 WAN 变化误判为翻转
    rm -f "$WAN_STATE_FILE" "$WAN_IP_FILE"
    set_state "STOPPED" "服务已停止"
    dbg "服务已停止"
    return 0
}

restart_it() { stop_it; sleep 1; start_it; }

# cron 单次检查：轮转日志 + WAN/IP 事件判定（幂等、无输出）
watchdog_check() {
    rotate_log
    [ "${cfnotify_enable:-0}" = "1" ] || { set_state "STOPPED" "未启用"; return 0; }
    check_wan_event
    set_state "RUNNING" "看门狗运行中"
    return 0
}

# ---------------------------------------------------------------------------
# 参数分发
# ---------------------------------------------------------------------------
_id="$1"
_flag="$2"

# init.d 软链 / cron 直接调用（无 id，动作词在 $1）
case "$_id" in
    start)   start_it; exit 0 ;;
    stop)    stop_it; exit 0 ;;
    restart) restart_it; exit 0 ;;
    check)   watchdog_check >/dev/null 2>&1; exit 0 ;;
    send)    cli_send "$2" "$3" "$4" "$5"; exit $? ;;
esac

# 兼容把 flag 直接放在 $1 的软中心实现
case "$_flag" in
    1|2|3|4|5|6|7|8) : ;;
    *)
        case "$_id" in
            1|2|3|4|5|6|7|8) _flag="$_id"; _id="0" ;;
        esac
        ;;
esac

case "$_flag" in
    1)  # 提交：配置已由软中心写入 dbus，按开关应用
        http_response "$_id"
        if [ "${cfnotify_enable:-0}" = "1" ]; then
            dbg "===== Web 提交：应用配置并重启服务 ====="
            restart_it
        else
            stop_it
        fi
        ;;
    2)  # 清除日志
        : > "$LOG_FILE" 2>/dev/null
        dbg "日志已清除"
        http_response "$_id"
        ;;
    3)  # 启动：显式置 enable=1
        http_response "$_id"
        start_it
        ;;
    4)  # 停止：同步关开关（软件中心卸载前置检查只读 dbus enable）
        http_response "$_id"
        stop_it
        ;;
    5)  # 重启：隐式保持启用
        http_response "$_id"
        restart_it
        ;;
    6)  # 刷新状态：仅同步 dbus，不改动服务
        if cru l 2>/dev/null | grep -q "$CRON_NAME"; then
            set_state "RUNNING" "看门狗运行中"
        else
            set_state "STOPPED" "未运行"
        fi
        http_response "$_id"
        ;;
    7)  # 测试通知
        http_response "$_id"
        test_notify
        ;;
    8)  # 发送自定义消息：字段由 fields 写入 dbus 的 cfnotify_send_title/content/type/source
        http_response "$_id"
        _ti=$(dbus get cfnotify_send_title 2>/dev/null)
        _co=$(dbus get cfnotify_send_content 2>/dev/null)
        _ty=$(dbus get cfnotify_send_type 2>/dev/null)
        _sr=$(dbus get cfnotify_send_source 2>/dev/null)
        [ -n "$_ti" ] && cli_send "$_ti" "$_co" "$_ty" "$_sr"
        dbus remove cfnotify_send_title cfnotify_send_content \
                    cfnotify_send_type cfnotify_send_source 2>/dev/null
        ;;
    *)  # 兜底：任何情况都回调，避免前端等待
        http_response "$_id"
        ;;
esac

exit 0
