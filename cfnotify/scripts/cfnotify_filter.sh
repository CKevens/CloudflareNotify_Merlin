#!/bin/sh
# =============================================================================
# cfnotify_filter.sh - CloudflareNotify_Merlin 过滤链模块（v1.1）
#
# 由 cfnotify_config.sh source 后使用。职责：发送前的全部本地判定，
# 保证「零事件 0 网络调用、所有过滤在本地完成」。状态一律放 /tmp（tmpfs），
# 不写 JFFS、不引入二进制依赖、不需要后台进程。
#
# 对外函数（config.sh 调用）：
#   _cfn_norm_level <level|type>          -> 输出 P1/P2/P3/P4
#   _cfn_level_pass <level>               -> 0=达到 level_min 门槛，1=丢弃
#   _cfn_prefix_title <level> <title>     -> 输出带 [级别] 前缀的标题
#   _cfn_gate <level> <type> <src> <title> <key> [mode]
#       模式：full(默认,全过滤) / manual(跳过去重+风暴) / bypass(跳过全部)
#       返回 0=允许发送，1=丢弃（丢弃原因已写入历史与 drop 计数）
#   _cfn_history <status> <level> <type> <src> <title> <diag>
#   _cfn_stats_bump <ok|fail|drop> / _cfn_stats_get <k> / _cfn_stats_sync
#   _cfn_lock / _cfn_unlock               -> 原子进程锁（mkdir）
#   _cfn_fingerprint <type> <src> <key>   -> 输出短指纹（cksum）
#   _cfn_quiet_hint                       -> 输出当前静默状态描述（供 Web 展示）
#
# dbus 配置键（由 config.sh 的 eval `dbus export cfnotify_` 导入，缺省值在此兜底）：
#   级别: level_min=P4 level_prefix=1 level_map=
#   静默: quiet_enable=0 quiet_from1=23:00 quiet_to1=07:00 quiet_from2/quiet_to2=
#         quiet_levels=P3,P4 quiet_bypass_src= snooze_until=0 maintenance=0
#   去重: dedup_win=300 storm_max=10
#   历史: hist_enable=1 hist_lines=200
#   性能: lock_enable=1
# =============================================================================

CFN_FP_FILE="/tmp/cfnotify.fp"
CFN_STORM_FILE="/tmp/cfnotify.storm"
CFN_STATS_FILE="/tmp/cfnotify.stats"
CFN_HIST_FILE="/tmp/upload/cfnotify_history.log"
CFN_LOCK_DIR="/tmp/cfnotify.lock"

# ---------------------------------------------------------------------------
# 级别模型（模块 A）
# ---------------------------------------------------------------------------
_cfn_level_num() {
    case "$1" in
        P1) echo 1 ;;
        P2) echo 2 ;;
        P3) echo 3 ;;
        P4) echo 4 ;;
        *)  echo 3 ;;
    esac
}

# 归一化：显式级别直接用；否则先查自定义映射 level_map，再查内置 type->级别表
_cfn_norm_level() {
    _nl_in="$1"
    case "$_nl_in" in
        P1|P2|P3|P4) echo "$_nl_in"; return ;;
    esac
    _nl_map="${cfnotify_level_map:-}"
    if [ -n "$_nl_map" ]; then
        case ",$_nl_map," in
            *",$_nl_in:P1,"*) echo P1; return ;;
            *",$_nl_in:P2,"*) echo P2; return ;;
            *",$_nl_in:P3,"*) echo P3; return ;;
            *",$_nl_in:P4,"*) echo P4; return ;;
        esac
    fi
    case "$_nl_in" in
        # P1 严重：断网类、认证失败
        wanOFFLINE|alertWARN|netUNREACH|authFAIL|tsDisconnect|netDown) echo P1 ;;
        # P2 警告：阈值、设备离线、陌生设备、通知失败、PPPoE 失败、网关不可达
        ipCHANGED|cpuHIGH|memHIGH|diskHIGH|clientOFFLINE|strangerMAC|sendFAIL|\
        pppoeFAIL|gwUNREACH|clientNewIP|clientLongOffline|tsAuthFAIL|netLatency|netLoss) echo P2 ;;
        # P3 提示：恢复、上线、新设备、信息类
        wanONLINE|bootNOTIFY|manuINFO|sysINFO|backupOK|digestINFO|RESOLVED|\
        netUp|clientONLINE|clientRecover|tsConnect|rebootINFO|configINFO) echo P3 ;;
        # P4 调试
        debugINFO) echo P4 ;;
        *) echo P3 ;;
    esac
}

# 是否达到最低推送门槛：级别数值 <= level_min 数值即通过（P1 最严重）
_cfn_level_pass() {
    _lp_lvl=$(_cfn_level_num "$(_cfn_norm_level "$1")")
    _lp_min=$(_cfn_level_num "${cfnotify_level_min:-P4}")
    [ "$_lp_lvl" -le "$_lp_min" ] && return 0
    return 1
}

_cfn_prefix_title() {
    _pt_lvl=$(_cfn_norm_level "$1")
    [ "${cfnotify_level_prefix:-1}" = "1" ] || { printf '%s' "$2"; return; }
    case "$_pt_lvl" in
        P1) printf '[严重] %s' "$2" ;;
        P2) printf '[警告] %s' "$2" ;;
        P3) printf '[提示] %s' "$2" ;;
        P4) printf '[调试] %s' "$2" ;;
        *)  printf '%s' "$2" ;;
    esac
}

# ---------------------------------------------------------------------------
# 静默规则（模块 D）：白名单 > P1 放行 > snooze > 维护模式 > 时段
# 返回 0=应静默（丢弃），1=放行
# ---------------------------------------------------------------------------
_cfn_hhmm_num() {
    printf '%s' "$1" | tr -d ':'
}

_cfn_in_window() {
    # $1=nowHHMM $2=from $3=to，支持跨午夜
    _iw_now=$(_cfn_hhmm_num "$1")
    _iw_from=$(_cfn_hhmm_num "$2")
    _iw_to=$(_cfn_hhmm_num "$3")
    [ -n "$_iw_from" ] && [ -n "$_iw_to" ] || return 1
    case "$_iw_now" in ''|*[!0-9]*) return 1 ;; esac
    if [ "$_iw_from" -le "$_iw_to" ]; then
        [ "$_iw_now" -ge "$_iw_from" ] && [ "$_iw_now" -lt "$_iw_to" ] && return 0
    else
        [ "$_iw_now" -ge "$_iw_from" ] || [ "$_iw_now" -lt "$_iw_to" ] && return 0
    fi
    return 1
}

_cfn_should_silence() {
    _ss_lvl=$(_cfn_norm_level "$1")
    _ss_src="$2"

    # 来源白名单：永不被静默
    _ss_bypass="${cfnotify_quiet_bypass_src:-}"
    [ -n "$_ss_bypass" ] && case ",$_ss_bypass," in *",$_ss_src,"*) return 1 ;; esac

    # P1 严重告警任何时候必须送达
    [ "$_ss_lvl" = "P1" ] && return 1

    _ss_now=$(date +%s)

    # 临时免打扰（snooze）：压 P2/P3/P4，保留 P1
    _ss_until="${cfnotify_snooze_until:-0}"
    case "$_ss_until" in ''|*[!0-9]*) _ss_until=0 ;; esac
    if [ "$_ss_until" -gt 0 ] && [ "$_ss_now" -lt "$_ss_until" ]; then return 0; fi

    # 维护模式：压全部非 P1
    [ "${cfnotify_maintenance:-0}" = "1" ] && return 0

    # 每日静默时段：仅压制 quiet_levels 中列出的级别
    [ "${cfnotify_quiet_enable:-0}" = "1" ] || return 1
    _ss_hm=$(date +%H%M)
    _ss_in=1
    _cfn_in_window "$_ss_hm" "${cfnotify_quiet_from1:-}" "${cfnotify_quiet_to1:-}" && _ss_in=0
    [ "$_ss_in" -eq 1 ] && [ -n "${cfnotify_quiet_from2:-}" ] && \
        _cfn_in_window "$_ss_hm" "${cfnotify_quiet_from2:-}" "${cfnotify_quiet_to2:-}" && _ss_in=0
    [ "$_ss_in" -eq 1 ] && return 1
    case ",${cfnotify_quiet_levels:-P3,P4}," in *",$_ss_lvl,"*) return 0 ;; esac
    return 1
}

_cfn_quiet_hint() {
    _qh=""
    _u="${cfnotify_snooze_until:-0}"
    case "$_u" in ''|*[!0-9]*) _u=0 ;; esac
    if [ "$_u" -gt 0 ] && [ "$(date +%s)" -lt "$_u" ]; then
        _qh="免打扰中（至 $(date -d "@$_u" '+%H:%M' 2>/dev/null || echo "$_u")）"
    fi
    [ "${cfnotify_maintenance:-0}" = "1" ] && _qh="${_qh:+$_qh }维护模式"
    [ "${cfnotify_quiet_enable:-0}" = "1" ] && \
        _qh="${_qh:+$_qh }时段 ${cfnotify_quiet_from1:-}-${cfnotify_quiet_to1:-}"
    [ -z "$_qh" ] && _qh="无"
    printf '%s' "$_qh"
}

# ---------------------------------------------------------------------------
# 去重（模块 C）：指纹用 cksum（busybox 自带），单文件限长
# ---------------------------------------------------------------------------
_cfn_fingerprint() {
    printf '%s' "$1|$2|$3" | cksum | cut -d' ' -f1
}

_cfn_dedup() {
    _dd_fp="$1"
    _dd_win="${cfnotify_dedup_win:-300}"
    case "$_dd_win" in ''|*[!0-9]*) _dd_win=300 ;; esac
    [ "$_dd_win" -eq 0 ] && return 0
    [ -f "$CFN_FP_FILE" ] || : > "$CFN_FP_FILE"
    _dd_now=$(date +%s)
    _dd_line=$(grep -m1 "^$_dd_fp|" "$CFN_FP_FILE" 2>/dev/null)
    if [ -n "$_dd_line" ]; then
        _dd_last=$(printf '%s' "$_dd_line" | cut -d'|' -f2)
        case "$_dd_last" in ''|*[!0-9]*) _dd_last=0 ;; esac
        _dd_age=$((_dd_now - _dd_last))
        if [ "$_dd_last" -gt 0 ] && [ "$_dd_age" -lt "$_dd_win" ]; then return 1; fi
    fi
    grep -v "^$_dd_fp|" "$CFN_FP_FILE" > "$CFN_FP_FILE.t" 2>/dev/null || : > "$CFN_FP_FILE.t"
    printf '%s|%s\n' "$_dd_fp" "$_dd_now" >> "$CFN_FP_FILE.t"
    tail -n 200 "$CFN_FP_FILE.t" > "$CFN_FP_FILE" 2>/dev/null || mv "$CFN_FP_FILE.t" "$CFN_FP_FILE"
    rm -f "$CFN_FP_FILE.t"
    return 0
}

# 风暴限流：60 秒内最多 storm_max 条发送尝试
_cfn_storm() {
    _st_max="${cfnotify_storm_max:-10}"
    case "$_st_max" in ''|*[!0-9]*) return 0 ;; 0) return 0 ;; esac
    _st_now=$(date +%s)
    _st_cut=$((_st_now - 60))
    awk -v c="$_st_cut" '$1>=c' "$CFN_STORM_FILE" > "$CFN_STORM_FILE.t" 2>/dev/null || : > "$CFN_STORM_FILE.t"
    mv "$CFN_STORM_FILE.t" "$CFN_STORM_FILE" 2>/dev/null
    _st_cnt=$(wc -l < "$CFN_STORM_FILE" 2>/dev/null)
    case "$_st_cnt" in ''|*[!0-9]*) _st_cnt=0 ;; esac
    if [ "$_st_cnt" -ge "$_st_max" ]; then return 1; fi
    printf '%s\n' "$_st_now" >> "$CFN_STORM_FILE"
    return 0
}

# ---------------------------------------------------------------------------
# 历史与统计（模块 F）
# ---------------------------------------------------------------------------
_cfn_history() {
    # $1=status $2=level $3=type $4=source $5=title $6=diag
    [ "${cfnotify_hist_enable:-1}" = "1" ] || return 0
    mkdir -p "$(dirname "$CFN_HIST_FILE")" 2>/dev/null
    _hi_ts=$(date +%s)
    _hi_diag=$(printf '%s' "$6" | tr '|\r\n' '   ' | cut -c1-160)
    printf '%s|%s|%s|%s|%s|%s|1|%s\n' \
        "$_hi_ts" "$2" "$3" "$4" "$5" "$1" "$_hi_diag" >> "$CFN_HIST_FILE" 2>/dev/null
    _hi_max="${cfnotify_hist_lines:-200}"
    case "$_hi_max" in ''|*[!0-9]*) _hi_max=200 ;; esac
    _hi_lines=$(wc -l < "$CFN_HIST_FILE" 2>/dev/null)
    case "$_hi_lines" in ''|*[!0-9]*) _hi_lines=0 ;; esac
    if [ "$_hi_lines" -gt "$_hi_max" ]; then
        tail -n "$_hi_max" "$CFN_HIST_FILE" > "$CFN_HIST_FILE.t" 2>/dev/null && \
            mv "$CFN_HIST_FILE.t" "$CFN_HIST_FILE"
        rm -f "$CFN_HIST_FILE.t"
    fi
    return 0
}

_cfn_stats_init() {
    [ -f "$CFN_STATS_FILE" ] || printf 'ok=0\nfail=0\ndrop=0\n' > "$CFN_STATS_FILE"
}

_cfn_stats_bump() {
    _cfn_stats_init
    _sb_k="$1"
    _sb_v=$(grep -m1 "^$_sb_k=" "$CFN_STATS_FILE" 2>/dev/null | cut -d= -f2)
    case "$_sb_v" in ''|*[!0-9]*) _sb_v=0 ;; esac
    grep -v "^$_sb_k=" "$CFN_STATS_FILE" > "$CFN_STATS_FILE.t" 2>/dev/null || : > "$CFN_STATS_FILE.t"
    printf '%s=%s\n' "$_sb_k" "$((_sb_v + 1))" >> "$CFN_STATS_FILE.t"
    mv "$CFN_STATS_FILE.t" "$CFN_STATS_FILE" 2>/dev/null
    return 0
}

_cfn_stats_get() {
    _cfn_stats_init
    grep -m1 "^$1=" "$CFN_STATS_FILE" 2>/dev/null | cut -d= -f2
}

# 批量回写 dbus 并清零（Web 刷新时调用，减少 dbus 进程数）
_cfn_stats_sync() {
    _cfn_stats_init
    for _sy_k in ok fail drop; do
        _sy_v=$(_cfn_stats_get "$_sy_k")
        case "$_sy_v" in ''|*[!0-9]*) _sy_v=0 ;; esac
        if [ "$_sy_v" -gt 0 ]; then
            _sy_old=$(dbus get "cfnotify_stat_$_sy_k" 2>/dev/null)
            case "$_sy_old" in ''|*[!0-9]*) _sy_old=0 ;; esac
            dbus set "cfnotify_stat_$_sy_k"=$((_sy_old + _sy_v)) 2>/dev/null
        fi
    done
    printf 'ok=0\nfail=0\ndrop=0\n' > "$CFN_STATS_FILE"
    return 0
}

# ---------------------------------------------------------------------------
# 进程锁（模块 G）：mkdir 原子锁，>5 分钟视为陈旧
# ---------------------------------------------------------------------------
_cfn_lock() {
    [ "${cfnotify_lock_enable:-1}" = "1" ] || return 0
    if mkdir "$CFN_LOCK_DIR" 2>/dev/null; then
        date +%s > "$CFN_LOCK_DIR/ts" 2>/dev/null
        return 0
    fi
    _lk_ts=$(cat "$CFN_LOCK_DIR/ts" 2>/dev/null)
    case "$_lk_ts" in ''|*[!0-9]*) _lk_ts=0 ;; esac
    _lk_now=$(date +%s)
    if [ $((_lk_now - _lk_ts)) -gt 300 ]; then
        rm -rf "$CFN_LOCK_DIR" 2>/dev/null
        if mkdir "$CFN_LOCK_DIR" 2>/dev/null; then
            date +%s > "$CFN_LOCK_DIR/ts" 2>/dev/null
            return 0
        fi
    fi
    return 1
}

_cfn_unlock() {
    [ "${cfnotify_lock_enable:-1}" = "1" ] || return 0
    rm -rf "$CFN_LOCK_DIR" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# 统一过滤闸门：level_min -> 静默 -> 去重 -> 风暴 -> 放行
# mode: full(默认) / manual(跳过去重+风暴) / bypass(全跳过)
# ---------------------------------------------------------------------------
_cfn_gate() {
    _g_lvl=$(_cfn_norm_level "$1")
    _g_type="$2"
    _g_src="$3"
    _g_title="$4"
    _g_key="$5"
    _g_mode="${6:-full}"

    [ "$_g_mode" = "bypass" ] && return 0

    if ! _cfn_level_pass "$_g_lvl"; then
        _cfn_history DROP_LEVEL "$_g_lvl" "$_g_type" "$_g_src" "$_g_title" \
            "level_min=${cfnotify_level_min:-P4}"
        _cfn_stats_bump drop
        return 1
    fi
    if _cfn_should_silence "$_g_lvl" "$_g_src"; then
        _cfn_history DROP_QUIET "$_g_lvl" "$_g_type" "$_g_src" "$_g_title" \
            "静默规则命中（$(_cfn_quiet_hint)）"
        _cfn_stats_bump drop
        return 1
    fi
    if [ "$_g_mode" != "manual" ]; then
        _g_fp=$(_cfn_fingerprint "$_g_type" "$_g_src" "$_g_key")
        if ! _cfn_dedup "$_g_fp"; then
            _cfn_history DROP_DEDUP "$_g_lvl" "$_g_type" "$_g_src" "$_g_title" \
                "fp=$_g_fp win=${cfnotify_dedup_win:-300}s"
            _cfn_stats_bump drop
            return 1
        fi
        if ! _cfn_storm; then
            _cfn_history DROP_STORM "$_g_lvl" "$_g_type" "$_g_src" "$_g_title" \
                "max=${cfnotify_storm_max:-10}/min"
            _cfn_stats_bump drop
            return 1
        fi
    fi
    return 0
}
