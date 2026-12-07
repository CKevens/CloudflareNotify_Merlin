#!/bin/sh
# =============================================================================
# 示例：从任意脚本调用 CloudflareNotify_Merlin 推送消息
#
# 方式 A：直接调用控制脚本（最简单，推荐给 cron / 事件钩子 / crontab 脚本）
#   /koolshare/scripts/cfnotify_config.sh send "<标题>" "<内容>" [类型] [来源]
#
# 方式 B：source 公共发送模块（适合一个脚本内发多条，避免多次进程启动）
#   source /koolshare/scripts/cfnotify_sender.sh
#   cfnotify_load_config
#   cfnotify_send "<标题>" "<内容>" [类型] [来源]
#   echo "$cfnotify_last_diag"   # 读取诊断
# =============================================================================

# --- 方式 A：单条发送 ---
/koolshare/scripts/cfnotify_config.sh send \
    "脚本任务完成" \
    "备份任务已于 $(date '+%F %T') 完成。" \
    "backupOK" \
    "backup-script"

# --- 方式 B：批量发送（演示诊断读取）---
# source /koolshare/scripts/cfnotify_sender.sh
# cfnotify_load_config
# if cfnotify_send "磁盘告警" "剩余空间 5%" "alertWARN" "nas"; then
#     echo "送达：$cfnotify_last_diag"
# else
#     echo "失败：$cfnotify_last_diag"
# fi
