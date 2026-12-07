#!/bin/sh
# =============================================================================
# ASUSGO / KoolCenter softcenter installer - cfnotify (CloudflareNotify_Merlin)
# 遵循官方包形态：base.sh / platform_test / echo_date / /tmp/<module> 暂存目录
# 面向 NETGEAR RAX50 · Asuswrt-Merlin 386.7_2 (hnd 平台)。
# 纯脚本插件，无内置二进制、无 Entware / opkg 依赖。
# =============================================================================

source /koolshare/scripts/base.sh
alias echo_date='echo 【$(TZ=UTC-8 date "+%Y年%m月%d日 %H:%M:%S")】:'
DIR=$(cd $(dirname $0); pwd)
module=${DIR##*/}
PLATFORM="hnd"          # 本包为 hnd（博通）平台；qca/mtk/ipq32/ipq64/arm384 需另行发布

exit_install() {
    echo_date "本插件仅支持 ASUSGO【${PLATFORM}】平台，退出安装！"
    rm -rf /tmp/${module}* >/dev/null 2>&1
    exit 1
}

platform_test() {
    [ -d "/koolshare" -a -f "/usr/bin/skipd" ] || exit_install
    [ "$(cat ${DIR}/.valid 2>/dev/null)" = "${PLATFORM}" ] || exit_install
    # 需要更强校验时可用 nvram get productid 对照机型→平台映射表
    # 本插件为纯脚本，不依赖特定硬件指令集，hnd 平台即可运行。
}

install_now() {
    local TITLE="Cloudflare Notify"
    local DESCR="CloudflareNotify 通用推送插件，对接自建通知服务，支持 WAN/IP 事件与脚本调用推送。"
    local PLVER=$(cat ${DIR}/version)

    # 升级前先停服务（脚本参数 stop 会移除看门狗 cron 并关闭开关）
    if [ -x /koolshare/scripts/${module}_config.sh ]; then
        sh /koolshare/scripts/${module}_config.sh stop >/dev/null 2>&1
    elif [ -x /koolshare/scripts/${module}.sh ]; then
        sh /koolshare/scripts/${module}.sh stop >/dev/null 2>&1
    fi

    # 清理旧版残留：旧脚本名、新旧自启软链、状态/临时文件、旧 cron（两种注册名）
    rm -f /koolshare/scripts/${module}.sh \
          /koolshare/scripts/${module}_sender.sh \
          /koolshare/init.d/S98${module}.sh \
          /koolshare/init.d/S99${module}.sh \
          /koolshare/res/icon-${module}.png \
          /tmp/${module}.wan_state /tmp/${module}.wan_ip \
          /tmp/${module}.last_send /tmp/${module}.lastrestart \
          /tmp/${module}.snd_out.* /tmp/${module}.snd_err.* /tmp/${module}.snd_code.* \
          /tmp/${module}.fp /tmp/${module}.storm /tmp/${module}.stats \
          /tmp/${module}.status /tmp/${module}.strike.* /tmp/${module}.active.* \
          /tmp/${module}.probe_ts /tmp/${module}.net_state /tmp/${module}.gw_state \
          /tmp/${module}.ts_state /tmp/${module}.clients /tmp/${module}.uptime \
          /tmp/${module}.sendfail_strike \
          /tmp/upload/${module}_history.log
    rm -rf /tmp/${module}.lock 2>/dev/null
    cru d ${module}_watchdog 2>/dev/null
    cru d ${module}-watchdog 2>/dev/null
    sed -i '/${module}_watchdog/d; /${module}-watchdog/d' \
        /var/spool/cron/crontabs/root >/dev/null 2>&1

    # 铺文件：脚本 / 页面 / 图标。本插件无 bin 目录（纯脚本）。
    mkdir -p /koolshare/scripts /koolshare/webs /koolshare/res /tmp/upload
    cp -rf ${DIR}/scripts/*  /koolshare/scripts/
    cp -rf ${DIR}/webs/*     /koolshare/webs/
    cp -rf ${DIR}/res/*      /koolshare/res/
    cp -f  ${DIR}/uninstall.sh /koolshare/scripts/uninstall_${module}.sh

    # 权限：确保脚本与卸载入口可执行（tar 内执行位可能丢失）。
    # 注意 ${module}_*.sh 匹配不到 uninstall_${module}.sh（前缀不同），必须单独 chmod。
    chmod 755 /koolshare/scripts/${module}_*.sh \
              /koolshare/scripts/uninstall_${module}.sh 2>/dev/null
    [ -f /koolshare/scripts/uninstall_${module}.sh ] && \
        chmod 755 /koolshare/scripts/uninstall_${module}.sh 2>/dev/null

    # 开机自启：S98 软链指向 config.sh，固件以 start 参数调用
    [ ! -L "/koolshare/init.d/S98${module}.sh" ] && \
        ln -sf /koolshare/scripts/${module}_config.sh /koolshare/init.d/S98${module}.sh

    # dbus 默认值：仅空键写入，覆盖安装/升级不清空用户已保存的 Token 与开关
    [ -z "$(dbus get ${module}_enable)" ]     && dbus set ${module}_enable=0
    [ -z "$(dbus get ${module}_token)" ]      && dbus set ${module}_token=
    [ -z "$(dbus get ${module}_server)" ]     && dbus set ${module}_server="https://ntfy.588816.xyz/send"
    [ -z "$(dbus get ${module}_source)" ]     && dbus set ${module}_source="merlin-router"
    [ -z "$(dbus get ${module}_wan_event)" ]  && dbus set ${module}_wan_event=0
    [ -z "$(dbus get ${module}_ip_event)" ]   && dbus set ${module}_ip_event=0
    [ -z "$(dbus get ${module}_boot_event)" ] && dbus set ${module}_boot_event=0
    [ -z "$(dbus get ${module}_send_ok)" ]    && dbus set ${module}_send_ok=0
    [ -z "$(dbus get ${module}_send_fail)" ]  && dbus set ${module}_send_fail=0

    # v1.1 新增默认键（仅空键写入，升级不清空用户已保存配置）
    # 级别与映射
    [ -z "$(dbus get ${module}_level_min)" ]   && dbus set ${module}_level_min=P4
    [ -z "$(dbus get ${module}_level_prefix)" ]&& dbus set ${module}_level_prefix=1
    [ -z "$(dbus get ${module}_level_map)" ]   && dbus set ${module}_level_map=
    # 触发与阈值
    [ -z "$(dbus get ${module}_strike_n)" ]    && dbus set ${module}_strike_n=3
    [ -z "$(dbus get ${module}_digest_enable)" ]&& dbus set ${module}_digest_enable=0
    [ -z "$(dbus get ${module}_digest_cron)" ]  && dbus set ${module}_digest_cron='0 8 * * *'
    [ -z "$(dbus get ${module}_digest_content)" ]&& dbus set ${module}_digest_content=summary
    [ -z "$(dbus get ${module}_thr_enable)" ]   && dbus set ${module}_thr_enable=0
    [ -z "$(dbus get ${module}_thr_load)" ]     && dbus set ${module}_thr_load=2.0
    [ -z "$(dbus get ${module}_thr_mem)" ]      && dbus set ${module}_thr_mem=90
    # 静默
    [ -z "$(dbus get ${module}_quiet_enable)" ] && dbus set ${module}_quiet_enable=0
    [ -z "$(dbus get ${module}_quiet_from1)" ]  && dbus set ${module}_quiet_from1=23:00
    [ -z "$(dbus get ${module}_quiet_to1)" ]    && dbus set ${module}_quiet_to1=07:00
    [ -z "$(dbus get ${module}_quiet_levels)" ] && dbus set ${module}_quiet_levels=P3,P4
    [ -z "$(dbus get ${module}_snooze_until)" ] && dbus set ${module}_snooze_until=0
    [ -z "$(dbus get ${module}_maintenance)" ]  && dbus set ${module}_maintenance=0
    # 去重/抑制/恢复
    [ -z "$(dbus get ${module}_dedup_win)" ]    && dbus set ${module}_dedup_win=300
    [ -z "$(dbus get ${module}_storm_max)" ]    && dbus set ${module}_storm_max=10
    [ -z "$(dbus get ${module}_recovery)" ]     && dbus set ${module}_recovery=1
    # 历史与统计
    [ -z "$(dbus get ${module}_hist_enable)" ]  && dbus set ${module}_hist_enable=1
    [ -z "$(dbus get ${module}_hist_lines)" ]   && dbus set ${module}_hist_lines=200
    [ -z "$(dbus get ${module}_stat_ok)" ]      && dbus set ${module}_stat_ok=0
    [ -z "$(dbus get ${module}_stat_fail)" ]    && dbus set ${module}_stat_fail=0
    [ -z "$(dbus get ${module}_stat_drop)" ]    && dbus set ${module}_stat_drop=0
    # 性能与采集
    [ -z "$(dbus get ${module}_lock_enable)" ]  && dbus set ${module}_lock_enable=1
    [ -z "$(dbus get ${module}_curl_conn_timeout)" ] && dbus set ${module}_curl_conn_timeout=5
    [ -z "$(dbus get ${module}_curl_max_filesize)" ] && dbus set ${module}_curl_max_filesize=65536
    [ -z "$(dbus get ${module}_collect_load)" ]  && dbus set ${module}_collect_load=1
    [ -z "$(dbus get ${module}_collect_mem)" ]   && dbus set ${module}_collect_mem=1
    [ -z "$(dbus get ${module}_collect_disk)" ]  && dbus set ${module}_collect_disk=0
    [ -z "$(dbus get ${module}_collect_clients)" ]&& dbus set ${module}_collect_clients=0
    [ -z "$(dbus get ${module}_collect_traffic)" ]&& dbus set ${module}_collect_traffic=0

    # v1.2 新增默认键：事件告警开关（默认全关，用户按需开启以省资源）
    [ -z "$(dbus get ${module}_ev_net)" ]       && dbus set ${module}_ev_net=0
    [ -z "$(dbus get ${module}_ev_gateway)" ]   && dbus set ${module}_ev_gateway=0
    [ -z "$(dbus get ${module}_ev_device)" ]    && dbus set ${module}_ev_device=0
    [ -z "$(dbus get ${module}_ev_perf)" ]      && dbus set ${module}_ev_perf=0
    [ -z "$(dbus get ${module}_ev_tailscale)" ] && dbus set ${module}_ev_tailscale=0
    [ -z "$(dbus get ${module}_ev_sendfail)" ]  && dbus set ${module}_ev_sendfail=0
    [ -z "$(dbus get ${module}_ev_reboot)" ]    && dbus set ${module}_ev_reboot=0
    # 探测调度与阈值
    [ -z "$(dbus get ${module}_probe_every)" ]  && dbus set ${module}_probe_every=5
    [ -z "$(dbus get ${module}_ping_target)" ]  && dbus set ${module}_ping_target=
    [ -z "$(dbus get ${module}_ping_count)" ]   && dbus set ${module}_ping_count=1
    [ -z "$(dbus get ${module}_thr_n)" ]        && dbus set ${module}_thr_n=2
    [ -z "$(dbus get ${module}_thr_disk)" ]     && dbus set ${module}_thr_disk=90
    [ -z "$(dbus get ${module}_sendfail_n)" ]   && dbus set ${module}_sendfail_n=3
    [ -z "$(dbus get ${module}_mac_watch)" ]    && dbus set ${module}_mac_watch=
    [ -z "$(dbus get ${module}_mac_whitelist)" ]&& dbus set ${module}_mac_whitelist=
    [ -z "$(dbus get ${module}_ts_bin)" ]       && dbus set ${module}_ts_bin=

    # 清理历史脏值：Token 为字符串，不含空白/控制字符。复制粘贴常带换行或首尾空格，
    # 被固件 httpdb 原样写进 /_api/ 响应会导致前端 JSON.parse "Bad control character"。
    for _k in token server source; do
        _v=$(dbus get ${module}_${_k} 2>/dev/null)
        [ -n "$_v" ] && dbus set ${module}_${_k}="$(printf '%s' "$_v" | tr -d '\r\n\t' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    done
    dbus set ${module}_version="${PLVER}"

    # 软件中心菜单注册：决定插件能否在列表显示并定位到 Web 页面
    dbus set softcenter_module_${module}_version="${PLVER}"
    dbus set softcenter_module_${module}_install="1"
    dbus set softcenter_module_${module}_name="${module}"
    dbus set softcenter_module_${module}_title="${TITLE}"
    dbus set softcenter_module_${module}_description="${DESCR}"
    dbus set softcenter_module_${module}_home="Module_${module}.asp"
    dbus set softcenter_module_${module}_home_url="Module_${module}.asp"

    echo_date "安装完成！请在软件中心打开 Cloudflare Notify，填写 SEND_TOKEN 并启用。"
    rm -rf /tmp/${module}* >/dev/null 2>&1
}

platform_test
install_now
