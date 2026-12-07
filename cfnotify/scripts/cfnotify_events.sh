#!/bin/sh
# =============================================================================
# cfnotify_events.sh - CloudflareNotify_Merlin 统一事件检测模块（v1.2）
#
# 由 cfnotify_config.sh source 后使用。职责：把用户点名的事件接入现有过滤链。
# 设计原则：
#   1) 分频探测——轻量项每分钟（/proc+nvram，微秒级）；重量项默认每 5 分钟
#      （ping/arp/wl/tailscale），由 probe_every 控制；通知结果为事件驱动。
#   2) 每个事件都复用 _cfn_send_wrap，自动获得级别/静默/去重/风暴/历史能力。
#   3) 零事件快路径不变：未到探测时间、未开开关时，1 次 date 比较即返回。
#   4) 状态基线全放 /tmp（tmpfs），不写 JFFS、无后台进程、无二进制依赖。
#
# 对外函数（config.sh 调用）：
#   check_light_events        每分钟：性能阈值 / uptime 归零（WAN/IP 由 config 自带）
#   check_heavy_events        到达 probe_every 间隔才执行：互联网/网关/Tailscale/设备
#   cfn_on_send_result <ok|fail>  通知结果事件驱动（恢复通告 / 连续失败告警）
#
# dbus 开关与参数（缺省值在此兜底，install.sh 写入默认）：
#   ev_net=0 ev_gateway=0 ev_device=0 ev_perf=0 ev_tailscale=0 ev_sendfail=0
#   probe_every=5 ping_target= ping_count=1
#   thr_enable=0 thr_load=2.0 thr_mem=90 thr_disk=90 thr_n=2
#   mac_watch= mac_whitelist= ts_bin=
# =============================================================================

CFN_PROBE_TS="/tmp/cfnotify.probe_ts"
CFN_NET_STATE="/tmp/cfnotify.net_state"
CFN_GW_STATE="/tmp/cfnotify.gw_state"
CFN_TS_STATE="/tmp/cfnotify.ts_state"
CFN_CLIENTS_FILE="/tmp/cfnotify.clients"
CFN_UPTIME_FILE="/tmp/cfnotify.uptime"
CFN_SENDFAIL_FILE="/tmp/cfnotify.sendfail_strike"
# arp 数据源可覆盖（测试注入 / 特殊固件路径）；真实环境默认 /proc/net/arp
# arp / uptime 数据源可在运行时覆盖（dbus 键 cfnotify_arp_file / cfnotify_uptime_file）
# 注意：必须在函数内取值，因为 config.sh 的 dbus export 在 source 本模块之后执行。
_cfn_arp_file()   { printf '%s' "${cfnotify_arp_file:-/proc/net/arp}"; }
_cfn_uptime_src() { printf '%s' "${cfnotify_uptime_file:-/proc/uptime}"; }

# ---------------------------------------------------------------------------
# 轻量检测总入口：每分钟执行，只读 /proc + 缓存，无网络、无外部命令
# ---------------------------------------------------------------------------
check_light_events() {
    check_perf_event
    check_reboot_event
    return 0
}

# ---------------------------------------------------------------------------
# 通用：连续异常计数（复用 strike 文件，键名隔离）
#   _cfn_ev_strike <key> <cond:1异常/0正常> <n> -> 0=达阈值 1=未达
# ---------------------------------------------------------------------------
_cfn_ev_strike() {
    _es_key="$1"; _es_cond="$2"; _es_n="$3"
    case "$_es_n" in ''|*[!0-9]*) _es_n=1 ;; esac
    _es_file="/tmp/cfnotify.strike.$_es_key"
    if [ "$_es_cond" = "1" ]; then
        [ "$_es_n" -le 1 ] && return 0
        _es_c=$(cat "$_es_file" 2>/dev/null)
        case "$_es_c" in ''|*[!0-9]*) _es_c=0 ;; esac
        _es_c=$((_es_c + 1))
        printf '%s' "$_es_c" > "$_es_file" 2>/dev/null
        [ "$_es_c" -ge "$_es_n" ] && return 0
        return 1
    fi
    rm -f "$_es_file" 2>/dev/null
    return 1
}

# 活跃告警标记：同一类故障只推一次，恢复后清除
_cfn_ev_mark() {
    [ -f "/tmp/cfnotify.active.$1" ] && return 1
    : > "/tmp/cfnotify.active.$1"; return 0
}
_cfn_ev_unmark() { rm -f "/tmp/cfnotify.active.$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# 轻量检测 1：性能阈值（负载 / 内存 / 磁盘）
# 读 collect_status 缓存（/tmp/cfnotify.status），不额外起进程。
# thr_enable=0 时直接返回，不读任何 /proc。
# ---------------------------------------------------------------------------
check_perf_event() {
    [ "${cfnotify_ev_perf:-0}" = "1" ] || return 0
    [ "${cfnotify_thr_enable:-0}" = "1" ] || return 0
    _n="${cfnotify_thr_n:-2}"
    case "$_n" in ''|*[!0-9]*) _n=2 ;; esac

    # 负载：缓存形如 LOAD=0.12 0.08 0.03，取 1 分钟值
    _load1=$(cfn_status_get LOAD 2>/dev/null | awk '{print $1}')
    case "$_load1" in ''|*[!a-zA-Z]*)
        case "$_load1" in
            *[!0-9.]*) : ;;
            *)
                _hi=$(awk -v a="$_load1" -v b="${cfnotify_thr_load:-2.0}" \
                    'BEGIN{print (a+0)>(b+0)?1:0}' 2>/dev/null)
                if [ "$_hi" = "1" ]; then
                    if _cfn_ev_strike load 1 "$_n"; then
                        if _cfn_ev_mark perfLOAD; then
                            _cfn_send_wrap 'cpuHIGH' 'CPU / 系统负载过高' \
                                "1 分钟负载 $_load1 已连续 $_n 次超过阈值 ${cfnotify_thr_load:-2.0}，时间 $(date '+%F %T')。"
                        fi
                    fi
                else
                    _cfn_ev_strike load 0 "$_n"
                    if [ -f /tmp/cfnotify.active.perfLOAD ]; then
                        _cfn_ev_unmark perfLOAD
                        _cfn_send_wrap 'RESOLVED' '[恢复] 系统负载已回落' \
                            "负载恢复正常，当前 $_load1，时间 $(date '+%F %T')。" '' 'P3' 'manual'
                    fi
                fi
                ;;
        esac
        ;;
    esac

    # 内存：缓存形如 MEM=91
    _memp=$(cfn_status_get MEM 2>/dev/null | tr -d '%')
    case "$_memp" in ''|*[!0-9]*) : ;;
        *)
            _mm=${cfnotify_thr_mem:-90}
            case "$_mm" in ''|*[!0-9]*) _mm=90 ;; esac
            if [ "$_memp" -ge "$_mm" ]; then
                if _cfn_ev_strike mem 1 "$_n"; then
                    if _cfn_ev_mark perfMEM; then
                        _cfn_send_wrap 'memHIGH' '内存占用过高' \
                            "内存占用 ${_memp}% 已连续 $_n 次超过阈值 ${_mm}%，时间 $(date '+%F %T')。"
                    fi
                fi
            else
                _cfn_ev_strike mem 0 "$_n"
                if [ -f /tmp/cfnotify.active.perfMEM ]; then
                    _cfn_ev_unmark perfMEM
                    _cfn_send_wrap 'RESOLVED' '[恢复] 内存占用已回落' \
                        "内存恢复正常，当前 ${_memp}%，时间 $(date '+%F %T')。" '' 'P3' 'manual'
                fi
            fi
            ;;
    esac

    # 磁盘：collect_disk=1 时缓存才有 DISK=
    if [ "${cfnotify_collect_disk:-0}" = "1" ]; then
        _diskp=$(cfn_status_get DISK 2>/dev/null | tr -d '%')
        case "$_diskp" in ''|*[!0-9]*) : ;;
            *)
                _dm=${cfnotify_thr_disk:-90}
                case "$_dm" in ''|*[!0-9]*) _dm=90 ;; esac
                if [ "$_diskp" -ge "$_dm" ]; then
                    if _cfn_ev_mark perfDISK; then
                        _cfn_send_wrap 'diskHIGH' '存储空间不足' \
                            "存储占用 ${_diskp}% 超过阈值 ${_dm}%，时间 $(date '+%F %T')。"
                    fi
                else
                    [ -f /tmp/cfnotify.active.perfDISK ] && _cfn_ev_unmark perfDISK
                fi
                ;;
        esac
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 轻量检测 2：路由器重启（uptime 回退到小于上次值）
# ---------------------------------------------------------------------------
check_reboot_event() {
    [ "${cfnotify_ev_reboot:-0}" = "1" ] || return 0
    _up=$(cut -d' ' -f1 "$(_cfn_uptime_src)" 2>/dev/null | cut -d. -f1)
    case "$_up" in ''|*[!0-9]*) return 0 ;; esac
    _prev=$(cat "$CFN_UPTIME_FILE" 2>/dev/null)
    printf '%s' "$_up" > "$CFN_UPTIME_FILE"
    case "$_prev" in ''|*[!0-9]*) return 0 ;; esac
    if [ "$_up" -lt "$_prev" ]; then
        _cfn_send_wrap 'rebootINFO' '路由器已重启' \
            "检测到系统运行时间归零（上次 ${_prev}s，本次 ${_up}s），时间 $(date '+%F %T')。"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 重量探测调度：仅当到达 probe_every 间隔才执行
# ---------------------------------------------------------------------------
_cfn_probe_due() {
    _every=${cfnotify_probe_every:-5}
    case "$_every" in ''|*[!0-9]*) _every=5 ;; esac
    [ "$_every" -eq 0 ] && return 0
    _last=$(cat "$CFN_PROBE_TS" 2>/dev/null)
    case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
    _now=$(date +%s)
    [ $((_now - _last)) -ge $((_every * 60)) ] || return 1
    printf '%s' "$_now" > "$CFN_PROBE_TS"
    return 0
}

# 探测目标：优先 ping_target，回退网关 nvram，最后回退公共 DNS
_cfn_ping_target() {
    [ -n "${cfnotify_ping_target:-}" ] && { printf '%s' "${cfnotify_ping_target}"; return; }
    _gw=$(nvram get gateway 2>/dev/null)
    [ -n "$_gw" ] && [ "$_gw" != "0.0.0.0" ] && { printf '%s' "$_gw"; return; }
    printf '223.5.5.5'
}

_cfn_do_ping() {
    # $1=host；返回 0 通 1 不通。busybox ping 用 -c/-W/-w
    _pc=${cfnotify_ping_count:-1}
    case "$_pc" in ''|*[!0-9]*) _pc=1 ;; esac
    ping -c "$_pc" -W 1 "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# 重量检测 1：互联网不可达 / 恢复（P1）
# ---------------------------------------------------------------------------
check_internet_event() {
    [ "${cfnotify_ev_net:-0}" = "1" ] || return 0
    _target=$(_cfn_ping_target)
    _st=down
    _cfn_do_ping "$_target" && _st=up
    _prev=$(cat "$CFN_NET_STATE" 2>/dev/null)
    printf '%s' "$_st" > "$CFN_NET_STATE"
    [ -z "$_prev" ] && return 0      # 首次只记基线，避免开机瞬间误报

    if [ "$_st" = "down" ]; then
        if _cfn_ev_strike net 1 "${cfnotify_strike_n:-1}"; then
            if _cfn_ev_mark netUNREACH; then
                _cfn_send_wrap 'netUNREACH' '互联网不可达' \
                    "连续探测目标 $_target 失败，WAN 可能有连接但无法上网，时间 $(date '+%F %T')。"
            fi
        fi
    else
        _cfn_ev_strike net 0 "${cfnotify_strike_n:-1}"
        if [ "$_prev" = "down" ] || [ -f /tmp/cfnotify.active.netUNREACH ]; then
            _cfn_ev_unmark netUNREACH
            [ "$_prev" = "down" ] && _cfn_send_wrap 'netUp' '互联网已恢复' \
                "目标 $_target 已恢复可达，时间 $(date '+%F %T')。"
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 重量检测 2：网关不可达（P2，与互联网分层，便于定位故障点）
# ---------------------------------------------------------------------------
check_gateway_event() {
    [ "${cfnotify_ev_gateway:-0}" = "1" ] || return 0
    _gw=$(nvram get gateway 2>/dev/null)
    [ -n "$_gw" ] && [ "$_gw" != "0.0.0.0" ] || return 0
    _st=down
    _cfn_do_ping "$_gw" && _st=up
    _prev=$(cat "$CFN_GW_STATE" 2>/dev/null)
    printf '%s' "$_st" > "$CFN_GW_STATE"
    if [ "$_st" = "down" ] && [ "$_prev" = "up" ]; then
        _cfn_send_wrap 'gwUNREACH' '网关不可达' \
            "网关 $_gw 无法 ping 通，请检查局域网/光猫，时间 $(date '+%F %T')。"
    elif [ "$_st" = "up" ] && [ "$_prev" = "down" ]; then
        _cfn_send_wrap 'RESOLVED' '[恢复] 网关已恢复' \
            "网关 $_gw 已恢复可达，时间 $(date '+%F %T')。" '' 'P3' 'manual'
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 重量检测 3：Tailscale 断开 / 认证失败（P1/P2）
# 检测优先用 ts_bin（命令），否则按进程/接口判断；未安装时输出 absent 且不告警。
# ---------------------------------------------------------------------------
_cfn_ts_status() {
    _bin="${cfnotify_ts_bin:-}"
    if [ -z "$_bin" ]; then
        for _p in /opt/bin/tailscale /usr/bin/tailscale /usr/sbin/tailscale /usr/local/bin/tailscale; do
            [ -x "$_p" ] && { _bin="$_p"; break; }
        done
    fi
    if [ -n "$_bin" ] && [ -x "$_bin" ]; then
        _out=$("$_bin" status 2>/dev/null)
        if [ -z "$_out" ]; then
            echo down                            # 命令在但取不到状态 -> 断开
            return
        fi
        case "$_out" in
            *'Logged out'*|*'needs login'*|*'not logged in'*) echo authfail ;;
            *) echo up ;;
        esac
        return
    fi
    # 回退：无命令时用进程/接口粗判
    if pidof tailscaled >/dev/null 2>&1 || ifconfig tailscale0 >/dev/null 2>&1; then
        echo up
    else
        echo absent
    fi
}

check_tailscale_event() {
    [ "${cfnotify_ev_tailscale:-0}" = "1" ] || return 0
    _st=$(_cfn_ts_status)
    case "$_st" in
        absent|unknown) return 0 ;;
    esac
    _prev=$(cat "$CFN_TS_STATE" 2>/dev/null)
    printf '%s' "$_st" > "$CFN_TS_STATE"
    [ -z "$_prev" ] && return 0      # 首次只记基线

    case "$_st" in
        authfail)
            if _cfn_ev_mark tsAuthFAIL; then
                _cfn_send_wrap 'tsAuthFAIL' 'Tailscale 认证失败' \
                    "Tailscale 已登出或需要重新登录，时间 $(date '+%F %T')。"
            fi
            ;;
        down)
            if _cfn_ev_mark tsDisconnect; then
                _cfn_send_wrap 'tsDisconnect' 'Tailscale 连接断开' \
                    "Tailscale 隧道连接断开，时间 $(date '+%F %T')。"
            fi
            ;;
        up)
            _cfn_ev_unmark tsDisconnect; _cfn_ev_unmark tsAuthFAIL
            if [ "$_prev" = "down" ] || [ "$_prev" = "authfail" ]; then
                _cfn_send_wrap 'tsConnect' 'Tailscale 已连接' \
                    "Tailscale 隧道已恢复连接，时间 $(date '+%F %T')。"
            fi
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# 重量检测 4：设备上下线 / 陌生 MAC / IP 变化
# 数据源：/proc/net/arp（主）+ wl assoclist（补无线）；mac_watch 为空则监控全部。
# 基线文件每行 "MAC|IP"，MAC 统一小写去冒号。
# ---------------------------------------------------------------------------
_cfn_collect_mac() {
    # 输出：MAC|IP（去重）
    {
        awk 'NR>1 && $3=="0x2" && $4!="0:0:0:0:0:0" {
            mac=tolower($4); gsub(/:/,"",mac); print mac"|"$1
        }' "$(_cfn_arp_file)" 2>/dev/null
        if [ "${cfnotify_collect_clients:-0}" = "1" ] || [ "${cfnotify_ev_device:-0}" = "1" ]; then
            wl assoclist 2>/dev/null | awk '/^assoclist/{
                mac=tolower($2); gsub(/:/,"",mac); print mac"|wl"
            }'
        fi
    } | awk -F'|' '!seen[$1]++' | sort
}

_cfn_mac_in_watch() {
    # mac_watch 格式：aabbccddeeff:标签,112233445566:标签2；为空表示全部关注
    _mw="${cfnotify_mac_watch:-}"
    [ -z "$_mw" ] && return 0
    case ",$_mw," in *",$1,"*|*",$1:"*) return 0 ;; esac
    return 1
}

_cfn_mac_in_white() {
    _wl="${cfnotify_mac_whitelist:-}"
    case ",$_wl," in *",$1,"*) return 0 ;; esac
    return 1
}

check_device_event() {
    [ "${cfnotify_ev_device:-0}" = "1" ] || return 0
    # 用 type（POSIX 内建）：arm380 busybox ash 无 command 内建（command -v 报 127）
    # 会让设备上下线检测在该平台被静默跳过。type 在 ash/bash/dash 均可用。
    type awk >/dev/null 2>&1 || return 0
    _cur=$(_cfn_collect_mac 2>/dev/null)
    _prev=$(cat "$CFN_CLIENTS_FILE" 2>/dev/null)
    printf '%s\n' "$_cur" > "$CFN_CLIENTS_FILE"

    [ -z "$_prev" ] && return 0     # 首次只记基线，避免开机刷屏

    # 上线 / IP 变化 / 陌生 MAC
    printf '%s\n' "$_cur" | while IFS='|' read -r _mac _ip; do
        [ -n "$_mac" ] || continue
        _cfn_mac_in_watch "$_mac" || continue
        _oldip=$(printf '%s\n' "$_prev" | grep -m1 "^$_mac|" | cut -d'|' -f2)
        if [ -z "$_oldip" ]; then
            if [ -n "${cfnotify_mac_whitelist:-}" ] && ! _cfn_mac_in_white "$_mac"; then
                _cfn_send_wrap 'strangerMAC' '陌生设备接入' \
                    "检测到未在白名单的设备 $_mac（IP ${_ip:-未知}）接入，时间 $(date '+%F %T')。"
            else
                _cfn_send_wrap 'clientONLINE' '设备上线' \
                    "设备 $_mac（IP ${_ip:-未知}）已上线，时间 $(date '+%F %T')。"
            fi
        elif [ "$_ip" != "wl" ] && [ "$_oldip" != "wl" ] && [ "$_ip" != "$_oldip" ]; then
            _cfn_send_wrap 'clientNewIP' '设备 IP 地址变化' \
                "设备 $_mac 的 IP 由 $_oldip 变为 $_ip，时间 $(date '+%F %T')。"
        fi
    done

    # 下线
    printf '%s\n' "$_prev" | while IFS='|' read -r _mac _ip; do
        [ -n "$_mac" ] || continue
        _cfn_mac_in_watch "$_mac" || continue
        if ! printf '%s\n' "$_cur" | grep -q "^$_mac|"; then
            _cfn_send_wrap 'clientOFFLINE' '设备下线' \
                "设备 $_mac（上次 IP ${_ip:-未知}）已离线，时间 $(date '+%F %T')。"
        fi
    done
    return 0
}

# ---------------------------------------------------------------------------
# 重量检测总入口（带间隔调度）
# ---------------------------------------------------------------------------
check_heavy_events() {
    _cfn_probe_due || return 0
    check_internet_event
    check_gateway_event
    check_tailscale_event
    check_device_event
    return 0
}

# ---------------------------------------------------------------------------
# 通知结果事件驱动（由 config.sh 的 _cfn_send_wrap 调用）
#   ok   -> 若之前连续失败过，发一条恢复通告（此时渠道可用，能收到）
#   fail -> 连续失败达阈值时尝试发 sendFAIL（带递归守卫，失败不循环）
# ---------------------------------------------------------------------------
cfn_on_send_result() {
    [ "${cfnotify_ev_sendfail:-0}" = "1" ] || return 0
    _res="$1"
    if [ "$_res" = "ok" ]; then
        _sf=$(cat "$CFN_SENDFAIL_FILE" 2>/dev/null)
        case "$_sf" in ''|*[!0-9]*) _sf=0 ;; esac
        if [ "$_sf" -gt 0 ]; then
            : > "$CFN_SENDFAIL_FILE"
            _cfn_send_wrap 'RESOLVED' '[恢复] 通知发送已恢复' \
                "通知渠道已恢复送达（期间连续失败 $_sf 次），时间 $(date '+%F %T')。" '' 'P3' 'manual'
        fi
        return 0
    fi

    # fail：累加计数
    _sf=$(cat "$CFN_SENDFAIL_FILE" 2>/dev/null)
    case "$_sf" in ''|*[!0-9]*) _sf=0 ;; esac
    _sf=$((_sf + 1))
    printf '%s' "$_sf" > "$CFN_SENDFAIL_FILE"
    _need=${cfnotify_sendfail_n:-3}
    case "$_need" in ''|*[!0-9]*) _need=3 ;; esac
    [ "$_sf" -ge "$_need" ] || return 0
    # 每达到阈值倍数才告警一次，避免每次失败都推（且渠道可能本身不可用）
    [ $((_sf % _need)) -eq 0 ] || return 0
    [ "${_cfn_in_sendfail:-0}" = "1" ] && return 0
    _cfn_in_sendfail=1
    _cfn_send_wrap 'sendFAIL' '通知发送连续失败' \
        "通知渠道连续 $_sf 次发送失败，请检查 SEND_TOKEN / 端点 / 网络。时间 $(date '+%F %T')。" \
        '' 'P2' 'manual'
    _cfn_in_sendfail=0
    return 0
}
