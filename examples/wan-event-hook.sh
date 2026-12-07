#!/bin/sh
# =============================================================================
# 示例：WAN 事件钩子（可选，方式二）
#
# 插件自身已内置“事件看门狗”（cfnotify_config.sh check，每分钟轮询 WAN 状态，
# 状态翻转才推送），绝大多数场景无需再挂钩子。
#
# 但如果你希望“零延迟”（WAN 事件发生的瞬间就推送，而非等下一个 1 分钟），
# 可把本钩子放到 /jffs/scripts/wan-start 或 nat-start 中调用。
# 注意：梅林多个插件共用这些脚本，务必用追加而非覆盖的方式维护。
#
# 使用：
#   sh wan-event-hook.sh up     # WAN 上线时调用
#   sh wan-event-hook.sh down   # WAN 掉线时调用
# =============================================================================

CFN=/koolshare/scripts/cfnotify_config.sh
[ -x "$CFN" ] || exit 0

case "$1" in
    up)
        ip=$(nvram get wan0_ipaddr 2>/dev/null)
        "$CFN" send "路由器 WAN 已上线" \
            "WAN 连接已建立，IP：${ip:-未知}，时间 $(date '+%F %T')." \
            "wanONLINE" "wan-hook"
        ;;
    down)
        "$CFN" send "路由器 WAN 已掉线" \
            "WAN 连接中断，请检查运营商/网线，时间 $(date '+%F %T')." \
            "wanOFFLINE" "wan-hook"
        ;;
    *)
        echo "usage: $0 {up|down}"
        exit 1
        ;;
esac
