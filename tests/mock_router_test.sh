#!/bin/sh
# =============================================================================
# mock_router_test.sh - CloudflareNotify_Merlin 本机 mock 验证（v1.1 扩展）
#
# 在 PC 上模拟梅林固件的 dbus / curl / nvram / cru / logger，实跑核心脚本。
# v1.0 回归：发送双重校验 / token 脱敏 / 参数分发 / 事件翻转 / 生命周期
# v1.1 新增：T-A 级别 / T-B N-strikes / T-C 去重风暴 / T-D 静默 /
#           T-F 历史 / T-G 锁 / T-I 采集
# 不修改真实系统，全部在临时目录内进行。
#
# 用法：sh tests/mock_router_test.sh
# =============================================================================
set -u
HERE=$(cd $(dirname $0); pwd)
ROOT="$HERE/_mockroot"
SRC="$HERE/../cfnotify"

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
no(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
assert_eq(){ [ "$2" = "$3" ] && ok "$1" || no "$1 (期望[$3] 实际[$2])"; }
assert_contains(){ case "$2" in *"$3"*) ok "$1";; *) no "$1 (未包含[$3])";; esac; }
section(){ echo ""; echo "=== $1 ==="; }

echo "=== 准备 mock 环境 ==="
rm -rf "$ROOT"
mkdir -p "$ROOT/bin" "$ROOT/koolshare/scripts" "$ROOT/tmp/upload"

# ---- mock dbus：文件键值存储，支持 set/get/export/list/remove ----
cat > "$ROOT/bin/dbus" <<'MOCK'
#!/bin/sh
DB="$MOCK_DB_FILE"
[ -f "$DB" ] || : > "$DB"
case "$1" in
  set)
    pair="$2"
    key="${pair%%=*}"; val="${pair#*=}"
    grep -v "^${key}=" "$DB" > "$DB.t" 2>/dev/null || : > "$DB.t"
    mv "$DB.t" "$DB"
    printf '%s=%s\n' "$key" "$val" >> "$DB"
    ;;
  get)  grep -m1 "^$2=" "$DB" 2>/dev/null | cut -d= -f2- ;;
  export)
    grep "^$2" "$DB" 2>/dev/null | while IFS= read -r line; do
      k="${line%%=*}"; v="${line#*=}"
      printf "%s='%s'\n" "$k" "$v"
    done ;;
  list) cat "$DB" ;;
  remove)
    shift
    for k in "$@"; do grep -v "^${k}=" "$DB" > "$DB.t" 2>/dev/null || : > "$DB.t"; mv "$DB.t" "$DB"; done ;;
esac
exit 0
MOCK

# ---- mock curl：按场景返回，记录每次调用 ----
cat > "$ROOT/bin/curl" <<'MOCK'
#!/bin/sh
[ -n "${MOCK_CURL_LOG:-}" ] && echo "$*" >> "$MOCK_CURL_LOG"
out=""; prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then out="$a"; prev=""; continue; fi
  [ "$a" = "-o" ] && prev="-o"
done
code="200"; body='{"ok":true,"id":"mock-1"}'
case "${MOCK_CURL_SCENARIO:-ok}" in
  http401) code="401"; body='{"ok":false,"error":"invalid token"}' ;;
  falseok) code="200"; body='{"ok":false,"error":"quota exceeded"}' ;;
  http500) code="500"; body='{"ok":false,"error":"server"}' ;;
  netfail) echo "curl: Could not resolve host" >&2; exit 6 ;;
esac
[ -n "$out" ] && printf '%s' "$body" > "$out"
printf '%s' "$code"
MOCK

# ---- mock nvram：返回可控的 WAN 状态 ----
cat > "$ROOT/bin/nvram" <<'MOCK'
#!/bin/sh
[ "$1" = "get" ] && shift
case "$1" in
  wan0_ipaddr) printf '%s' "${MOCK_WAN_IP-192.168.1.100}" ;;
  wan0_state_t) printf '%s' "${MOCK_WAN_STATE-2}" ;;
  *) printf '' ;;
esac
MOCK

# ---- mock cru：记录 cron 注册 ----
cat > "$ROOT/bin/cru" <<'MOCK'
#!/bin/sh
case "$1" in
  a) echo "$2|$3" >> "$MOCK_CRON_LOG" ;;
  d) grep -v "^$2|" "$MOCK_CRON_LOG" > "$MOCK_CRON_LOG.t" 2>/dev/null || : > "$MOCK_CRON_LOG.t"; mv "$MOCK_CRON_LOG.t" "$MOCK_CRON_LOG" ;;
  l) cat "$MOCK_CRON_LOG" 2>/dev/null ;;
esac
exit 0
MOCK

# ---- mock logger ----
cat > "$ROOT/bin/logger" <<'MOCK'
#!/bin/sh
echo "$*" >> "$MOCK_LOGGER_LOG"
MOCK

chmod 755 "$ROOT/bin"/*

# base.sh mock（提供 http_response）
cat > "$ROOT/koolshare/scripts/base.sh" <<'MOCK'
http_response(){ echo "{\"result\":\"$1\"}"; }
MOCK

# ---- 复制脚本并替换路径 /koolshare -> $ROOT/koolshare, /tmp/ -> $ROOT/tmp/ ----
SCRIPTS="cfnotify_sender.sh cfnotify_config.sh cfnotify_filter.sh cfnotify_collect.sh"
for s in $SCRIPTS; do
  sed -e "s|/koolshare|$ROOT/koolshare|g" -e "s|/tmp/|$ROOT/tmp/|g" \
    "$SRC/scripts/$s" > "$ROOT/koolshare/scripts/$s"
  chmod 755 "$ROOT/koolshare/scripts/$s"
done

SENDER="$ROOT/koolshare/scripts/cfnotify_sender.sh"
CONFIG="$ROOT/koolshare/scripts/cfnotify_config.sh"
FILTER="$ROOT/koolshare/scripts/cfnotify_filter.sh"
COLLECT="$ROOT/koolshare/scripts/cfnotify_collect.sh"

# 公共环境变量
export MOCK_DB_FILE="$ROOT/dbus.db"
export MOCK_CRON_LOG="$ROOT/cron.log"
export MOCK_LOGGER_LOG="$ROOT/logger.log"
export MOCK_CURL_LOG="$ROOT/curl.log"
export PATH="$ROOT/bin:$PATH"
: > "$MOCK_DB_FILE"; : > "$MOCK_CRON_LOG"; : > "$MOCK_LOGGER_LOG"; : > "$MOCK_CURL_LOG"

# 预置配置
dbus set cfnotify_token='test-send-token-12345678'
dbus set cfnotify_server='https://ntfy.588816.xyz/send'
dbus set cfnotify_source='router-A'
# v1.1 默认过滤配置（放行全部，供回归测试）
dbus set cfnotify_level_min=P4
dbus set cfnotify_dedup_win=0
dbus set cfnotify_storm_max=0
dbus set cfnotify_hist_enable=1
dbus set cfnotify_hist_lines=200

# ============================================================================
# v1.0 回归测试
# ============================================================================

section "测试 1：sender source 调用 + HTTP 200/ok:true 成功"
MOCK_CURL_SCENARIO=ok sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "测试标题" "测试内容 with 中文 & 空格" "manuINFO" "unit-test"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t1.out" 2>&1
assert_contains "成功诊断" "$(cat "$ROOT/t1.out")" "OK (HTTP 200"
assert_eq "成功标志" "$(grep -c 'DIAG=OK' "$ROOT/t1.out")" "1"

section "测试 2：HTTP 401 + invalid token -> 失败且脱敏"
MOCK_CURL_SCENARIO=http401 sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t2.out" 2>&1
assert_contains "401 判失败" "$(cat "$ROOT/t2.out")" "失败[HTTP 401"
assert_contains "Token 脱敏" "$(cat "$ROOT/t2.out")" "test...5678(len=24)"
if grep -q "test-send-token-12345678" "$ROOT/t2.out"; then no "明文未泄露"; else ok "明文未泄露"; fi

section "测试 3：HTTP 200 但 ok:false -> 失败（双重校验，防假成功）"
MOCK_CURL_SCENARIO=falseok sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t3.out" 2>&1
assert_contains "ok:false 判失败" "$(cat "$ROOT/t3.out")" "失败[HTTP 200"

section "测试 4：网络失败 curl=6 -> 失败"
MOCK_CURL_SCENARIO=netfail sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t4.out" 2>&1
assert_contains "netfail 判失败" "$(cat "$ROOT/t4.out")" "curl=6"

section "测试 5：未配置 token -> 跳过返回 0"
sh -c '
  cfnotify_token=""
  . "$1"
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t5.out" 2>&1
assert_contains "未配置跳过" "$(cat "$ROOT/t5.out")" "未配置 SEND_TOKEN，跳过"

section "测试 6：config.sh send 子命令（对外接口）"
dbus set cfnotify_send_ok=0
MOCK_CURL_SCENARIO=ok sh "$CONFIG" send "标题A" "内容A" "alertWARN" "cli-src" > "$ROOT/t6.out" 2>&1
assert_eq "send 后成功计数=1" "$(dbus get cfnotify_send_ok)" "1"
assert_contains "最近发送记录" "$(dbus get cfnotify_last_send)" "alertWARN"

section "测试 7：flag 回调 http_response（前端不卡死）"
for flag in 1 2 3 4 5 6 7 8 9 10; do
  MOCK_CURL_SCENARIO=ok sh "$CONFIG" "12345" "$flag" > "$ROOT/f$flag.out" 2>&1
  if grep -q '"result":"12345"' "$ROOT/f$flag.out"; then ok "flag=$flag 有回调"; else no "flag=$flag 有回调"; fi
done

section "测试 8：生命周期 start 注册 cron / stop 移除"
sh "$CONFIG" start > "$ROOT/t8a.out" 2>&1
grep -q 'cfnotify_watchdog' "$MOCK_CRON_LOG" && ok "start 注册看门狗" || no "start 注册看门狗"
[ "$(dbus get cfnotify_enable)" = "1" ] && ok "start 置 enable=1" || no "start 置 enable=1"
sh "$CONFIG" stop > "$ROOT/t8b.out" 2>&1
[ ! -s "$MOCK_CRON_LOG" ] && ok "stop 移除看门狗" || no "stop 移除看门狗"
[ "$(dbus get cfnotify_enable)" = "0" ] && ok "stop 置 enable=0" || no "stop 置 enable=0"

section "测试 9：WAN/IP 事件翻转推送（serverchan 式，不刷屏）"
dbus set cfnotify_enable=1
dbus set cfnotify_wan_event=1
dbus set cfnotify_ip_event=1
dbus set cfnotify_strike_n=1
rm -f "$ROOT/tmp/cfnotify.wan_state" "$ROOT/tmp/cfnotify.wan_ip" "$ROOT/tmp/cfnotify.active."* "$ROOT/tmp/cfnotify.strike."*
dbus set cfnotify_send_ok=0
MOCK_WAN_IP=192.168.1.100 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "0" ] && ok "首次仅记录基线不推送" || no "首次仅记录基线不推送"
MOCK_WAN_IP=192.168.1.200 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "1" ] && ok "IP 变化推送一次" || no "IP 变化推送一次"
MOCK_WAN_IP=192.168.1.200 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "1" ] && ok "IP 不变不重复推送" || no "IP 不变不重复推送"
MOCK_WAN_IP="" MOCK_WAN_STATE=0 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "2" ] && ok "WAN 掉线推送一次" || no "WAN 掉线推送一次"

# ============================================================================
# v1.1 新增测试
# ============================================================================

section "T-A：告警级别门槛与映射"
dbus set cfnotify_level_min=P2
dbus set cfnotify_level_prefix=1
: > "$MOCK_CURL_LOG"
MOCK_CURL_SCENARIO=ok sh "$CONFIG" send "低级别" "内容" "sysINFO" "src" P3 > "$ROOT/ta1.out" 2>&1
[ ! -s "$MOCK_CURL_LOG" ] && ok "P3 低于门槛不调用 curl" || no "P3 低于门槛不调用 curl"
grep -q 'DROP_LEVEL' "$ROOT/tmp/upload/cfnotify_history.log" && ok "DROP_LEVEL 记入历史" || no "DROP_LEVEL 记入历史"
dbus set cfnotify_level_min=P4
_lvl=$(sh -c '. "$1"; _cfn_norm_level alertWARN' sh "$FILTER" 2>/dev/null)
assert_eq "alertWARN 映射 P1" "$_lvl" "P1"
_pt=$(sh -c '. "$1"; _cfn_prefix_title P1 "测试"' sh "$FILTER" 2>/dev/null)
assert_eq "P1 标题前缀" "$_pt" "[严重] 测试"
_lvl2=$(sh -c 'cfnotify_level_map="backupOK:P1"; . "$1"; _cfn_norm_level backupOK' sh "$FILTER" 2>/dev/null)
assert_eq "自定义映射生效" "$_lvl2" "P1"

section "T-B：N-strikes 连续异常过滤抖动"
dbus set cfnotify_enable=1; dbus set cfnotify_wan_event=1; dbus set cfnotify_ip_event=0; dbus set cfnotify_strike_n=3
rm -f "$ROOT/tmp/cfnotify.wan_state" "$ROOT/tmp/cfnotify.wan_ip" "$ROOT/tmp/cfnotify.strike."* "$ROOT/tmp/cfnotify.active."*
dbus set cfnotify_send_ok=0
# 先建 up 基线（不告警）
MOCK_WAN_IP=192.168.1.100 MOCK_WAN_STATE=2 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
# 连续掉线：每次 check 单独起进程，strike 计数在 tmpfs 文件累加
MOCK_WAN_IP="" MOCK_WAN_STATE=0 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "0" ] && ok "掉线第1次不告警" || no "掉线第1次不告警($(dbus get cfnotify_send_ok))"
MOCK_WAN_IP="" MOCK_WAN_STATE=0 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "0" ] && ok "掉线第2次不告警" || no "掉线第2次不告警($(dbus get cfnotify_send_ok))"
MOCK_WAN_IP="" MOCK_WAN_STATE=0 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "1" ] && ok "掉线第3次告警" || no "掉线第3次告警($(dbus get cfnotify_send_ok))"
dbus set cfnotify_strike_n=1; dbus set cfnotify_ip_event=1

section "T-C：指纹去重与风暴限流（filter 单测 + gate 集成）"
: > "$ROOT/tmp/cfnotify.fp"; : > "$ROOT/tmp/upload/cfnotify_history.log"
# 同指纹连续两次：第一次放行、第二次拒绝
_fpr=$(sh -c 'cfnotify_dedup_win=300; . "$1"; _cfn_fingerprint ipCHANGED src ip1' sh "$FILTER" 2>/dev/null)
_r1=$(sh -c 'cfnotify_dedup_win=300; . "$1"; _cfn_dedup "$2" && echo PASS || echo BLOCK' sh "$FILTER" "$_fpr" 2>/dev/null)
_r2=$(sh -c 'cfnotify_dedup_win=300; . "$1"; _cfn_dedup "$2" && echo PASS || echo BLOCK' sh "$FILTER" "$_fpr" 2>/dev/null)
assert_eq "同指纹首次放行" "$_r1" "PASS"
assert_eq "同指纹二次拒绝" "$_r2" "BLOCK"
# gate full 模式：被去重时写 DROP_DEDUP 历史
sh -c 'cfnotify_dedup_win=300; . "$1"; _cfn_gate P3 ipCHANGED src "IP变化" "ipCHANGED|src|IP变化" full' sh "$FILTER" >/dev/null 2>&1
sh -c 'cfnotify_dedup_win=300; . "$1"; _cfn_gate P3 ipCHANGED src "IP变化" "ipCHANGED|src|IP变化" full' sh "$FILTER" >/dev/null 2>&1
grep -q 'DROP_DEDUP' "$ROOT/tmp/upload/cfnotify_history.log" && ok "DROP_DEDUP 记入历史" || no "DROP_DEDUP 记入历史"
# 风暴限流：max=2 时第3条拒绝
: > "$ROOT/tmp/cfnotify.storm"
_s1=$(sh -c 'cfnotify_storm_max=2; . "$1"; _cfn_storm && echo PASS || echo BLOCK' sh "$FILTER" 2>/dev/null)
_s2=$(sh -c 'cfnotify_storm_max=2; . "$1"; _cfn_storm && echo PASS || echo BLOCK' sh "$FILTER" 2>/dev/null)
_s3=$(sh -c 'cfnotify_storm_max=2; . "$1"; _cfn_storm && echo PASS || echo BLOCK' sh "$FILTER" 2>/dev/null)
assert_eq "风暴第1条放行" "$_s1" "PASS"
assert_eq "风暴第2条放行" "$_s2" "PASS"
assert_eq "风暴第3条拒绝" "$_s3" "BLOCK"

section "T-D：静默规则（snooze / P1 放行 / 跨午夜判定）"
dbus set cfnotify_snooze_until=$(( $(date +%s) + 600 ))
dbus set cfnotify_send_ok=0
: > "$MOCK_CURL_LOG"
MOCK_CURL_SCENARIO=ok sh "$CONFIG" send "免打扰消息" "c" "sysINFO" "src" P3 >/dev/null 2>&1
[ ! -s "$MOCK_CURL_LOG" ] && ok "snooze 期 P3 被压制" || no "snooze 期 P3 被压制"
: > "$MOCK_CURL_LOG"
MOCK_CURL_SCENARIO=ok sh "$CONFIG" send "严重消息" "c" "alertWARN" "src" P1 >/dev/null 2>&1
[ -s "$MOCK_CURL_LOG" ] && ok "snooze 期 P1 放行" || no "snooze 期 P1 放行"
dbus set cfnotify_snooze_until=0
_mid=$(sh -c '. "$1" && _cfn_in_window "0030" "23:00" "07:00" && echo YES || echo NO' sh "$FILTER" 2>/dev/null)
assert_eq "跨午夜 00:30 判静默" "$_mid" "YES"
_mid2=$(sh -c '. "$1" && _cfn_in_window "1200" "23:00" "07:00" && echo YES || echo NO' sh "$FILTER" 2>/dev/null)
assert_eq "中午 12:00 不静默" "$_mid2" "NO"

section "T-F：历史限长与统计"
: > "$ROOT/tmp/upload/cfnotify_history.log"
# 直接调 history 函数 35 次（避免 35 次 send 进程开销导致命令超时）
sh -c 'cfnotify_hist_enable=1; cfnotify_hist_lines=30; . "$1"; i=0; while [ $i -lt 35 ]; do _cfn_history OK P3 sysINFO src "h$i" diag; i=$((i+1)); done' sh "$FILTER" >/dev/null 2>&1
_hn=$(wc -l < "$ROOT/tmp/upload/cfnotify_history.log")
[ "$_hn" -le 30 ] && ok "历史限长≤30（实际$_hn）" || no "历史限长超限（$_hn）"
printf 'ok=0\nfail=0\ndrop=0\n' > "$ROOT/tmp/cfnotify.stats"
_assert=$(sh -c '. "$1"; _cfn_stats_bump ok; _cfn_stats_get ok' sh "$FILTER" 2>/dev/null)
assert_eq "统计计数递增" "$_assert" "1"

section "T-G：原子进程锁"
sh -c '. "$1"; _cfn_lock && echo LOCK1' sh "$FILTER" > "$ROOT/tg1.out" 2>&1
grep -q LOCK1 "$ROOT/tg1.out" && ok "首次加锁成功" || no "首次加锁成功"
sh -c '. "$1"; _cfn_lock && echo LOCK2 || echo BUSY' sh "$FILTER" > "$ROOT/tg2.out" 2>&1
grep -q BUSY "$ROOT/tg2.out" && ok "二次加锁被拒" || no "二次加锁被拒"
sh -c '. "$1"; _cfn_unlock' sh "$FILTER" 2>/dev/null

section "T-I：本机状态采集"
sh -c '. "$1"; cfnotify_collect_mem=1; cfnotify_collect_load=1; cfnotify_collect_disk=0; collect_status' sh "$COLLECT" >/dev/null 2>&1
grep -q 'LOAD=' "$ROOT/tmp/cfnotify.status" && ok "采集含负载" || no "采集含负载"
grep -q 'MEM=' "$ROOT/tmp/cfnotify.status" && ok "采集含内存" || no "采集含内存"
_sz=$(wc -c < "$ROOT/tmp/cfnotify.status")
[ "$_sz" -lt 1024 ] && ok "状态文件<1KB（实际$_sz）" || no "状态文件过大（$_sz）"

section "T-G2：零事件快路径（无 curl）"
dbus set cfnotify_enable=1; dbus set cfnotify_wan_event=1; dbus set cfnotify_ip_event=1
printf 'up' > "$ROOT/tmp/cfnotify.wan_state"; printf '192.168.1.100' > "$ROOT/tmp/cfnotify.wan_ip"
: > "$MOCK_CURL_LOG"
MOCK_WAN_IP=192.168.1.100 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ ! -s "$MOCK_CURL_LOG" ] && ok "零事件 check 无 curl 调用" || no "零事件 check 产生了 curl 调用"

section "汇总"
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "全部通过 ✅" || echo "存在失败 ❌"
exit $FAIL
