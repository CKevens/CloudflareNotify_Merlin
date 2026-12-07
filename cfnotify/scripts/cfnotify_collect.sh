#!/bin/sh
# =============================================================================
# cfnotify_collect.sh - CloudflareNotify_Merlin 本机状态采集模块（v1.1，模块 I）
#
# 由 cfnotify_config.sh source 后使用。只采集本机可廉价读取的指标，
# 全部来自 busybox 命令 / /proc / nvram，不引入二进制、不联网、不写 JFFS。
#
#   collect_status          采集全部开启项 -> 缓存到 /tmp/cfnotify.status（单行 KV）
#   cfn_status_get <key>    从缓存读取单个值
#
# 设计要点（需求文档 §2.2 的本机化裁剪）：
#   - 默认只采 load / mem（/proc 读取，微秒级）；disk / clients / traffic 默认关
#   - 任一单项失败只跳过该项，不影响整体，不导致插件崩溃
#   - 结果缓存供摘要模板与阈值判定复用，避免重复读 /proc
#   - 不采：温度、路由表、VPN/Docker、OOM——无可靠廉价接口
#
# dbus 开关：collect_load=1 collect_mem=1 collect_disk=0 collect_clients=0
#            collect_traffic=0
# =============================================================================

CFN_STATUS_FILE="/tmp/cfnotify.status"

# 从单行 KV 缓存取值：形如 "LOAD=0.12|MEM=43|..."
cfn_status_get() {
    [ -f "$CFN_STATUS_FILE" ] || { printf ''; return; }
    _gk="$1"
    tr '|' '\n' < "$CFN_STATUS_FILE" 2>/dev/null | grep -m1 "^$_gk=" | cut -d= -f2-
}

collect_status() {
    _parts="TS=$(date +%s)"

    # 负载：/proc/loadavg 前三字段
    if [ "${cfnotify_collect_load:-1}" = "1" ]; then
        _load=$(sed -n '1p' /proc/loadavg 2>/dev/null | cut -d' ' -f1-3)
        [ -n "$_load" ] && _parts="$_parts|LOAD=$_load"
    fi

    # 内存：总/可用/占用率（busybox 环境优先 MemAvailable，回退 MemFree）
    if [ "${cfnotify_collect_mem:-1}" = "1" ]; then
        _mt=$(grep -m1 '^MemTotal:' /proc/meminfo 2>/dev/null | awk '{print $2}')
        _ma=$(grep -m1 '^MemAvailable:' /proc/meminfo 2>/dev/null | awk '{print $2}')
        [ -z "$_ma" ] && _ma=$(grep -m1 '^MemFree:' /proc/meminfo 2>/dev/null | awk '{print $2}')
        case "$_mt" in ''|*[!0-9]*) _mt=0 ;; esac
        case "$_ma" in ''|*[!0-9]*) _ma=0 ;; esac
        if [ "$_mt" -gt 0 ]; then
            _mpct=$(((_mt - _ma) * 100 / _mt))
            _parts="$_parts|MEM=${_mpct}%|MEMKB=$_ma"
        fi
    fi

    # WAN 状态/IP（nvram）
    _wan=$(nvram get wan0_ipaddr 2>/dev/null)
    [ -z "$_wan" ] || [ "$_wan" = "0.0.0.0" ] && _wan="down"
    [ -n "$_wan" ] && _parts="$_parts|WAN=$_wan"

    # 存储占用（默认关，df 略重）
    if [ "${cfnotify_collect_disk:-0}" = "1" ]; then
        _disk=$(df -P /jffs 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5);print $5}')
        [ -z "$_disk" ] && _disk=$(df -P /tmp 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5);print $5}')
        case "$_disk" in ''|*[!0-9]*) : ;; *) _parts="$_parts|DISK=${_disk}%" ;; esac
    fi

    # 在线设备数（ARP + 无线，默认关）
    if [ "${cfnotify_collect_clients:-0}" = "1" ]; then
        _clients=$(arp -an 2>/dev/null | grep -c 'ether' )
        case "$_clients" in ''|*[!0-9]*) _clients=0 ;; esac
        _parts="$_parts|CLIENTS=$_clients"
    fi

    # 接口流量（默认关，取 eth0 累计字节）
    if [ "${cfnotify_collect_traffic:-0}" = "1" ]; then
        _rx=$(grep -m1 'eth0:' /proc/net/dev 2>/dev/null | awk '{print $2}')
        _tx=$(grep -m1 'eth0:' /proc/net/dev 2>/dev/null | awk '{print $10}')
        case "$_rx" in ''|*[!0-9]*) : ;; *) _parts="$_parts|RX=$_rx|TX=$_tx" ;; esac
    fi

    printf '%s' "$_parts" > "$CFN_STATUS_FILE" 2>/dev/null
    return 0
}
