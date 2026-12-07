#!/bin/sh
# =============================================================================
# ASUSGO / KoolCenter softcenter uninstaller - cfnotify
# 软件中心调用时参数不可靠，直接执行完整清理，确保菜单注册一并移除。
# 关键：install 键必须置 0（而非仅 remove），否则部分固件前端仍判定为已安装。
# =============================================================================

# 不依赖 base.sh 的 echo_date alias：非交互 shell 中 alias 默认不展开
echo_date() { echo "【$(TZ=UTC-8 date "+%Y年%m月%d日 %H:%M:%S")】:" "$*"; }
module=cfnotify

stop_and_clean() {
    local TITLE="Cloudflare Notify"

    # 1) 停服务 + 移除看门狗 cron（cru + 直接 sed 兼容两种注册方式）
    [ -x /koolshare/scripts/${module}_config.sh ] && \
        sh /koolshare/scripts/${module}_config.sh stop >/dev/null 2>&1
    cru d ${module}_watchdog >/dev/null 2>&1
    cru d ${module}-watchdog >/dev/null 2>&1
    if [ -f /var/spool/cron/crontabs/root ]; then
        sed -i '/${module}_watchdog/d; /${module}-watchdog/d' \
            /var/spool/cron/crontabs/root >/dev/null 2>&1
        killall -HUP cron 2>/dev/null || killall -HUP crond 2>/dev/null || true
    fi

    # 2) 清临时状态文件（含事件基线、过滤链状态与发送临时文件，防止敏感信息残留）
    rm -f /tmp/${module}.wan_state /tmp/${module}.wan_ip \
          /tmp/${module}.last_send /tmp/${module}.lastrestart \
          /tmp/${module}.snd_out.* /tmp/${module}.snd_err.* /tmp/${module}.snd_code.* \
          /tmp/${module}.fp /tmp/${module}.storm /tmp/${module}.stats \
          /tmp/${module}.status /tmp/${module}.strike.* /tmp/${module}.active.* \
          /tmp/${module}.probe_ts /tmp/${module}.net_state /tmp/${module}.gw_state \
          /tmp/${module}.ts_state /tmp/${module}.clients /tmp/${module}.uptime \
          /tmp/${module}.sendfail_strike \
          /tmp/upload/${module}_history.log
    rm -rf /tmp/${module}.lock 2>/dev/null

    # 3) 仅删除本插件文件（不删除自身：卸载流程由框架统一收尾）
    rm -f /koolshare/scripts/${module}_config.sh \
          /koolshare/scripts/${module}_sender.sh \
          /koolshare/scripts/${module}_filter.sh \
          /koolshare/scripts/${module}_collect.sh \
          /koolshare/scripts/${module}_events.sh \
          /koolshare/webs/Module_${module}.asp \
          /koolshare/init.d/S98${module}.sh \
          /koolshare/init.d/S99${module}.sh \
          /koolshare/res/icon-${module}.png

    # 4) 清理插件配置键：动态枚举 dbus，覆盖 config.sh / install.sh 写入的所有键
    for _key in $(dbus list 2>/dev/null | grep "^${module}_" | cut -d= -f1); do
        dbus remove "$_key" >/dev/null 2>&1
    done
    # 兼容固定列表（dbus list 不可用时兜底）
    for _k in enable token server source wan_event ip_event boot_event \
              status last_act last_send send_ok send_fail version \
              log_maxkb send_title send_content send_type send_source send_level \
              level_min level_prefix level_map strike_n \
              digest_enable digest_cron digest_content thr_enable thr_load thr_mem \
              quiet_enable quiet_from1 quiet_to1 quiet_from2 quiet_to2 quiet_levels \
              quiet_bypass_src snooze_until maintenance \
              dedup_win storm_max recovery \
              hist_enable hist_lines stat_ok stat_fail stat_drop \
              lock_enable curl_conn_timeout curl_max_filesize \
              collect_load collect_mem collect_disk collect_clients collect_traffic \
              ev_net ev_gateway ev_device ev_perf ev_tailscale ev_sendfail ev_reboot \
              probe_every ping_target ping_count thr_n thr_disk sendfail_n \
              mac_watch mac_whitelist ts_bin silence_min status_cache; do
        dbus remove ${module}_${_k} 2>/dev/null
    done
    dbus remove /koolshare/${module}_description 2>/dev/null

    # 5) 清理软件中心菜单注册键。
    #    install 键：先 remove 再显式 set 0 —— 多数固件前端靠该键的值(1/0)判定是否已安装。
    for _k in version name title description home home_url; do
        dbus remove softcenter_module_${module}_${_k} 2>/dev/null
    done
    dbus remove softcenter_module_${module}_install 2>/dev/null
    dbus set softcenter_module_${module}_install=0 >/dev/null 2>&1

    echo_date "${TITLE} 已卸载。"
}

stop_and_clean
exit 0
