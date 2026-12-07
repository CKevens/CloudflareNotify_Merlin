#!/bin/sh
# =============================================================================
# cfnotify_config.sh - CloudflareNotify_Merlin 服务/控制脚本（v1.1.0）
# 面向 NETGEAR RAX50 · Asuswrt-Merlin 386.7_2 (ASUSGO softcenter, hnd 平台)
#
# 遵循官方包形态：dbus 单一配置源 / http_response 回调 / /_api 通信 / /tmp/upload 日志
#
# 调用约定：
#   init.d 软链 / cron：  cfnotify_config.sh {start|stop|restart|check|collect}
#   对外发送接口：        cfnotify_config.sh send "<title>" "<content>" [type] [source] [level]
#   静临免打扰：          cfnotify_config.sh silence <分钟>   （0=取消）
#   历史/统计：           cfnotify_config.sh history [n] / stats
#   Web UI 经 /_api/POST：软中心先写 fields 到 dbus，再执行
#                         cfnotify_config.sh <id> <flag>
#       $1 = id（原样回显给 http_response，前端据此判断完成）
#       $2 = flag：1=提交 2=清日志 3=启动 4=停止 5=重启 6=刷新状态
#                  7=测试通知 8=发送自定义消息 9=静默N分钟 10=清历史
#   flag 也兼容直接放在 $1 的软中心实现。
#
# v1.1 过滤链（由 cfnotify_filter.sh 提供，全部本地判定、零网络）：
#   level_min 门槛 -> 静默(时段/snooze/维护) -> 指纹去重 -> 风暴限流 -> sender
#   \-> 历史审计(tmpfs) + 统计批量回写 + 恢复通告 + 进程锁
#
# 设计要点：
#   - 常驻形态是 cron 看门狗（每分钟 check），无后台进程、无 PID 依赖。
#   - 零事件快路径：无事件时 check 不调用 curl、不写历史（0 网络）。
#   - 发送逻辑委托 sender 模块；本脚本只负责触发判定/过滤/组装消息。
#   - 状态基线放 /tmp，进程重启不丢；stop 清基线避免误报。
# =============================================================================

source /koolshare/scripts/base.sh 2>/dev/null
source /koolshare/scripts/cfnotify_sender.sh 2>/dev/null
source /koolshare/scripts/cfnotify_filter.sh 2>/dev/null
source /koolshare/scripts/cfnotify_collect.sh 2>/dev/null
source /koolshare/scripts/cfnotify_events.sh 2>/dev/null
alias echo_date='echo 【$(TZ=UTC-8 date "+%Y年%m月%d日 %H:%M:%S")】:'
eval $(dbus export cfnotify_ 2>/dev/null)

# http_response 兜底（正常由 base.sh 提供；缺失时保证前端不卡死）
type http_response >/dev/null 2>&1 || http_response() { echo "{\"result\":\"$1\"}"; }

NAME=cfnotify
LOG_FILE=/tmp/upload/cfnotify_log.txt
CRON_NAME=cfnotify_watchdog

VERSION=1.2.2
LOG_MAX_KB=${cfnotify_log_maxkb:-1024}

# 事件状态基线文件（记录上次已知的 WAN/IP 状态，翻转才推送）
WAN_STATE_FILE=/tmp/cfnotify.wan_state
WAN_IP_FILE=/tmp/cfnotify.wan_ip
LAST_SEND_FILE=/tmp/cfnotify.last_send
STRIKE_FILE=/tmp/cfnotify.strike.wanOFFLINE
ACTIVE_ALERT_FILE=/tmp/cfnotify.active.wanOFFLINE

dbg() { echo_date "$*" >> "$LOG_FILE" 2>/dev/null; }

# ---------------------------------------------------------------------------
# 状态与统计写入 dbus，前端 GET /_api/cfnotify 一次拿全
# ---------------------------------------------------------------------------
set_state() {
    dbus set cfnotify_status="$1" 2>/dev/null
    dbus set cfnotify_last_act="$(date '+%F %T') $2" 2>/dev/null
}
bump_counter() {
    # $1=ok|fail —— 保留 v1.0 的 send_ok/send_fail（向后兼容与告警升级用）
    _k="cfnotify_send_ok"; [ "$1" = "fail" ] && _k="cfnotify_send_fail"
    _n=$(dbus get "$_k" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    dbus set "$_k"=$((_n + 1)) 2>/dev/null
}

# ---------------------------------------------------------------------------
# 统一发送包装（v1.1：接入过滤链 + 历史 + 分级统计）
#   _cfn_send_wrap <type> <title> <content> [source] [level] [mode]
#   mode: full(默认,全过滤) / manual(跳过去重+风暴) / bypass(全跳过)
#   返回 0=送达或按规则丢弃（丢弃不算失败），1=发送失败
# ---------------------------------------------------------------------------
_cfn_send_wrap() {
    _t="$1"; _ti="$2"; _co="$3"; _src="$4"
    _lvl_in="$5"; _mode="${6:-full}"

    _lvl=$(_cfn_norm_level "${_lvl_in:-$_t}")
    _title_out=$(_cfn_prefix_title "$_lvl" "$_ti")

    # 去重 key：类型|来源|标题（不含时间戳，保证同事件同指纹）
    _gate_key="$_t|$_src|$_ti"
    if ! _cfn_gate "$_lvl" "$_t" "$_src" "$_ti" "$_gate_key" "$_mode"; then
        dbg "消息按规则丢弃（$_t/$_lvl）：未送达不代表失败，详见历史记录"
        return 0
    fi

    if cfnotify_send "$_title_out" "$_co" "$_t" "$_src" "$_lvl"; then
        bump_counter ok
        _cfn_stats_bump ok
        echo "OK|$(date '+%F %T')|$_t|$_title_out" > "$LAST_SEND_FILE" 2>/dev/null
        dbus set cfnotify_last_send="$(date '+%F %T') 成功 · $_lvl · $_t · $_ti" 2>/dev/null
        _cfn_history OK "$_lvl" "$_t" "$_src" "$_title_out" "${cfnotify_last_diag}"
        dbg "通知已送达（$_t/$_lvl）：$_ti — ${cfnotify_last_diag}"
        # 事件驱动：连续失败后恢复 -> 发一条恢复通告（渠道此刻可用）
        case "$_t" in
            RESOLVED|sendFAIL) : ;;   # 避免恢复通告自身递归
            *) type cfn_on_send_result >/dev/null 2>&1 && cfn_on_send_result ok ;;
        esac
        return 0
    fi

    bump_counter fail
    _cfn_stats_bump fail
    echo "FAIL|$(date '+%F %T')|$_t|$_title_out" > "$LAST_SEND_FILE" 2>/dev/null
    dbus set cfnotify_last_send="$(date '+%F %T') 失败 · $_lvl · $_t · ${cfnotify_last_http:-000}" 2>/dev/null
    _cfn_history FAIL "$_lvl" "$_t" "$_src" "$_title_out" "${cfnotify_last_diag}"
    dbg "通知失败（$_t/$_lvl）：$_ti — ${cfnotify_last_diag}"
    # 事件驱动：连续失败达阈值 -> 尝试推送 sendFAIL（带递归守卫）
    case "$_t" in
        sendFAIL) : ;;
        *) type cfn_on_send_result >/dev/null 2>&1 && cfn_on_send_result fail ;;
    esac
    return 1
}

# 对外 CLI 接口：send "<title>" "<content>" [type] [source] [level]
cli_send() {
    _title="$1"; _content="$2"; _type="$3"; _source="$4"; _level="$5"
    [ -n "$_title" ] || { echo "usage: cfnotify_config.sh send <title> <content> [type] [source] [level]"; return 2; }
    [ -n "$_type" ] || _type="manuINFO"
    # 手工调用用 manual 模式：跳过去重/风暴，但仍过 level_min 与静默规则
    _cfn_send_wrap "$_type" "$_title" "$_content" "$_source" "$_level" "manual"
    return $?
}

# 测试通知：manuINFO，服务端确认才算成功（bypass 全过滤，确保测试必然送达）
test_notify() {
    if ! cfnotify_configured; then
        dbg "测试通知失败：请先填写 SEND_TOKEN 并“提交”"
        return 1
    fi
    if _cfn_send_wrap 'manuINFO' 'CloudflareNotify 测试消息' \
        "如果你收到这条消息，说明通知配置正确。时间 $(date '+%F %T')." \
        "" "" "bypass"; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# N-strikes（模块 B2）：连续 N 次异常才告警，过滤单次抖动
#   _cfn_strike <type> <cond:1异常/0正常>  -> 0=已达阈值，1=未达/已清零
#   strike_n<=1 时立即达标（兼容 v1.0 即时告警；安装默认写 3 启用防抖）
# ---------------------------------------------------------------------------
_cfn_strike() {
    _sk_type="$1"; _sk_cond="$2"
    _sk_n="${cfnotify_strike_n:-1}"
    case "$_sk_n" in ''|*[!0-9]*) _sk_n=1 ;; esac
    _sk_file="/tmp/cfnotify.strike.$_sk_type"
    if [ "$_sk_cond" = "1" ]; then
        [ "$_sk_n" -le 1 ] && return 0
        _sk_c=$(cat "$_sk_file" 2>/dev/null)
        case "$_sk_c" in ''|*[!0-9]*) _sk_c=0 ;; esac
        _sk_c=$((_sk_c + 1))
        printf '%s' "$_sk_c" > "$_sk_file" 2>/dev/null
        [ "$_sk_c" -ge "$_sk_n" ] && return 0
        return 1
    fi
    rm -f "$_sk_file" 2>/dev/null
    return 1
}

# ---------------------------------------------------------------------------
# WAN / IP 事件检测（serverchan 式触发，状态翻转才推送、不刷屏）
# ---------------------------------------------------------------------------
_get_wan_state() {
    # 返回 up|ip / down|
    _ip=$(nvram get wan0_ipaddr 2>/dev/null)
    if [ -n "$_ip" ] && [ "$_ip" != "0.0.0.0" ]; then
        echo "up|$_ip"; return
    fi
    _st=$(nvram get wan0_state_t 2>/dev/null)
    case "$_st" in
        2|up|UP|connected|CONNECTED)
            [ -z "$_ip" ] && _ip="(dhcp)"
            echo "up|$_ip" ;;
        *) echo "down|" ;;
    esac
}

# 恢复通告：严重告警条件解除时发一条 [恢复] 消息
_send_recovery() {
    # $1=原type $2=标题 $3=来源
    [ "${cfnotify_recovery:-1}" = "1" ] || { rm -f "$ACTIVE_ALERT_FILE"; return 0; }
    [ -f "$ACTIVE_ALERT_FILE" ] || return 0
    rm -f "$ACTIVE_ALERT_FILE"
    _cfn_send_wrap 'RESOLVED' "[恢复] $2" \
        "故障已恢复，时间 $(date '+%F %T')。" "$3" "P3" "manual"
}

check_wan_event() {
    [ "${cfnotify_enable:-0}" = "1" ] || return 0
    if [ "${cfnotify_wan_event:-0}" != "1" ] && [ "${cfnotify_ip_event:-0}" != "1" ]; then
        return 0
    fi

    _cur=$(_get_wan_state)
    _state=${_cur%%|*}
    _ip=${_cur#*|}
    _prev=$(cat "$WAN_STATE_FILE" 2>/dev/null)
    _prev_ip=$(cat "$WAN_IP_FILE" 2>/dev/null)

    # 首次运行：只记录基线，不推送
    if [ -z "$_prev" ]; then
        printf '%s' "$_state" > "$WAN_STATE_FILE"
        printf '%s' "$_ip" > "$WAN_IP_FILE"
        dbg "WAN 事件基线已记录：$_state / ${_ip:-无IP}"
        return 0
    fi

    # ---- 掉线分支：每次 check 累加 strike，达阈值且未报过警才推送 ----
    if [ "$_state" = "down" ]; then
        [ "$_prev" != "down" ] && : > "$WAN_IP_FILE"
        if _cfn_strike wanOFFLINE 1; then
            if [ ! -f "$ACTIVE_ALERT_FILE" ]; then
                : > "$ACTIVE_ALERT_FILE"
                _cfn_send_wrap 'wanOFFLINE' '路由器 WAN 已掉线' \
                    "WAN 连接中断，请检查运营商/网线，时间 $(date '+%F %T')。"
            else
                dbg "WAN 持续掉线，告警已发送，不重复推送"
            fi
        else
            dbg "WAN 掉线未达连续阈值，暂不告警"
        fi
        return 0
    fi

    # ---- 上线分支 ----
    if [ "$_prev" = "down" ]; then
        # 从掉线中恢复：清 strike、发恢复通告（若报过警）、发上线通知
        _cfn_strike wanOFFLINE 0
        _send_recovery 'wanOFFLINE' '路由器 WAN 已恢复' "${cfnotify_source:-merlin-router}"
        printf '%s' "$_state" > "$WAN_STATE_FILE"
        printf '%s' "$_ip" > "$WAN_IP_FILE"
        if [ "${cfnotify_wan_event:-0}" = "1" ]; then
            _cfn_send_wrap 'wanONLINE' '路由器 WAN 已上线' \
                "WAN 连接已建立，IP：${_ip:-未知}，时间 $(date '+%F %T')。"
        fi
        return 0
    fi

    # 状态仍 up，但 IP 变化（动态 IP / 重拨）
    if [ "${cfnotify_ip_event:-0}" = "1" ] \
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

    # 开机通知（可选）：仅在显式 start 时发一次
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
    # 清除事件基线与告警活跃标记：下次启动重建，避免把停机期间的变化误判为翻转
    rm -f "$WAN_STATE_FILE" "$WAN_IP_FILE" "$ACTIVE_ALERT_FILE" "$STRIKE_FILE" \
          /tmp/cfnotify.probe_ts /tmp/cfnotify.net_state /tmp/cfnotify.gw_state \
          /tmp/cfnotify.ts_state /tmp/cfnotify.clients /tmp/cfnotify.uptime \
          /tmp/cfnotify.sendfail_strike /tmp/cfnotify.strike.* /tmp/cfnotify.active.*
    set_state "STOPPED" "服务已停止"
    dbg "服务已停止"
    return 0
}

restart_it() { stop_it; sleep 1; start_it; }

# cron 单次检查：进程锁 + 轮转 + WAN/IP 判定；零事件快路径（0 curl / 0 history）
watchdog_check() {
    _cfn_lock || { dbg "看门狗重叠运行，跳过本次"; return 0; }
    rotate_log
    if [ "${cfnotify_enable:-0}" = "1" ]; then
        check_wan_event
        # v1.2 事件检测：轻量每分钟，重量按 probe_every 间隔调度
        type check_light_events  >/dev/null 2>&1 && {
            # 性能阈值/uptime 只读 /proc，开销微秒级；采集结果供阈值判定复用
            if [ "${cfnotify_ev_perf:-0}" = "1" ] && [ "${cfnotify_thr_enable:-0}" = "1" ]; then
                collect_status >/dev/null 2>&1
            fi
            check_light_events
        }
        type check_heavy_events  >/dev/null 2>&1 && check_heavy_events
        set_state "RUNNING" "看门狗运行中"
    else
        set_state "STOPPED" "未启用"
    fi
    _cfn_unlock
    return 0
}

# 采集一次本机状态（Web 刷新 / 手动 collect 调用；check 快路径不触发）
collect_once() {
    collect_status
    dbus set cfnotify_status_cache="$(cat /tmp/cfnotify.status 2>/dev/null)" 2>/dev/null
    echo "$(cat /tmp/cfnotify.status 2>/dev/null)"
    return 0
}

# 立即探测全部事件（忽略 probe_every 间隔），供 CLI probe / Web flag 11 调用
run_probe() {
    collect_status >/dev/null 2>&1
    type check_light_events >/dev/null 2>&1 && check_light_events
    type check_heavy_events >/dev/null 2>&1 && {
        printf '0' > /tmp/cfnotify.probe_ts
        check_heavy_events
    }
    dbg "手动探测已完成"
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
    collect) collect_once; exit 0 ;;
    probe)   run_probe; echo "事件探测已完成，详见日志与历史"; exit 0 ;;
    send)    cli_send "$2" "$3" "$4" "$5" "$6"; exit $? ;;
    silence)
        _min="$2"; case "$_min" in ''|*[!0-9]*) _min=0 ;; esac
        if [ "$_min" -eq 0 ]; then
            dbus set cfnotify_snooze_until=0 2>/dev/null; echo "免打扰已取消"
        else
            _until=$(( $(date +%s) + _min * 60 ))
            dbus set cfnotify_snooze_until=$_until 2>/dev/null
            echo "免打扰已开启 $_min 分钟"
        fi
        exit 0 ;;
    history)
        _n="$2"; case "$_n" in ''|*[!0-9]*) _n=20 ;; esac
        tail -n "$_n" /tmp/upload/cfnotify_history.log 2>/dev/null
        exit 0 ;;
    stats)
        printf 'ok=%s fail=%s drop=%s\n' \
            "$(dbus get cfnotify_stat_ok 2>/dev/null)" \
            "$(dbus get cfnotify_stat_fail 2>/dev/null)" \
            "$(dbus get cfnotify_stat_drop 2>/dev/null)"
        exit 0 ;;
esac

# 兼容把 flag 直接放在 $1 的软中心实现
case "$_flag" in
    1|2|3|4|5|6|7|8|9|10|11) : ;;
    *)
        case "$_id" in
            1|2|3|4|5|6|7|8|9|10|11) _flag="$_id"; _id="0" ;;
        esac
        ;;
esac

# arm380 (API 1.0)：applydb.cgi 执行 SystemCmd 时不传参数，操作码由 Web 写入 cfnotify_action。
# 无有效 flag 时从该键取，并立即清除，避免下次调用重复执行。
case "$_flag" in
    1|2|3|4|5|6|7|8|9|10|11) : ;;
    *)
        _act=$(dbus get cfnotify_action 2>/dev/null)
        case "$_act" in
            1|2|3|4|5|6|7|8|9|10|11) _flag="$_act"; _id="${_id:-0}" ;;
        esac
        dbus remove cfnotify_action 2>/dev/null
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
    2)  # 清除运行日志
        : > "$LOG_FILE" 2>/dev/null
        dbg "日志已清除"
        http_response "$_id"
        ;;
    3)  http_response "$_id"; start_it ;;
    4)  http_response "$_id"; stop_it ;;
    5)  http_response "$_id"; restart_it ;;
    6)  # 刷新状态：批量回写统计 + 采集本机状态 + 同步 dbus，不改动服务
        _cfn_stats_sync
        collect_status
        if cru l 2>/dev/null | grep -q "$CRON_NAME"; then
            set_state "RUNNING" "看门狗运行中"
        else
            set_state "STOPPED" "未运行"
        fi
        http_response "$_id"
        ;;
    7)  http_response "$_id"; test_notify ;;
    8)  # 发送自定义消息：字段由 fields 写入 dbus 的 cfnotify_send_*
        http_response "$_id"
        _ti=$(dbus get cfnotify_send_title 2>/dev/null)
        _co=$(dbus get cfnotify_send_content 2>/dev/null)
        _ty=$(dbus get cfnotify_send_type 2>/dev/null)
        _sr=$(dbus get cfnotify_send_source 2>/dev/null)
        _lv=$(dbus get cfnotify_send_level 2>/dev/null)
        [ -n "$_ti" ] && cli_send "$_ti" "$_co" "$_ty" "$_sr" "$_lv"
        # arm380 老 dbus 一次 remove 多键只删第一个，必须分次单键删，
        # 否则 send_* 残留会导致下次自定义发送重复内容
        for _k in title content type source level; do
            dbus remove "cfnotify_send_$_k" 2>/dev/null
        done
        ;;
    9)  # 临时免打扰：分钟数来自 dbus cfnotify_silence_min（Web 写入）
        http_response "$_id"
        _sm=$(dbus get cfnotify_silence_min 2>/dev/null)
        case "$_sm" in ''|*[!0-9]*) _sm=0 ;; esac
        if [ "$_sm" -eq 0 ]; then
            dbus set cfnotify_snooze_until=0 2>/dev/null
        else
            dbus set cfnotify_snooze_until=$(( $(date +%s) + _sm * 60 )) 2>/dev/null
        fi
        dbus remove cfnotify_silence_min 2>/dev/null
        dbg "免打扰设置：$_sm 分钟"
        ;;
    10) # 清除历史记录
        http_response "$_id"
        : > /tmp/upload/cfnotify_history.log 2>/dev/null
        printf 'ok=0\nfail=0\ndrop=0\n' > /tmp/cfnotify.stats 2>/dev/null
        # arm380 老 dbus 一次 set 多键会把整串写进第一个键，必须分次单键写
        dbus set cfnotify_stat_ok=0 2>/dev/null
        dbus set cfnotify_stat_fail=0 2>/dev/null
        dbus set cfnotify_stat_drop=0 2>/dev/null
        dbg "历史记录与统计已清除"
        ;;
    11) # 立即探测全部事件
        http_response "$_id"
        run_probe
        ;;
    *)  http_response "$_id" ;;
esac

exit 0
