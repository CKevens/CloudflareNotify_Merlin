#!/bin/sh
# =============================================================================
# mock_router_test.sh - CloudflareNotify_Merlin 本机 mock 验证
#
# 在 PC 上模拟梅林固件的 dbus / curl / nvram / cru / logger，实跑核心脚本，
# 验证：发送双重校验 / token 脱敏 / 参数分发 / 事件翻转 / 生命周期。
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
    # 真实 dbus 语法：dbus set key=value（单个参数，值可含空格/=）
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

# ---- mock curl：按场景返回，解析 -o（响应体文件）与 -w（HTTP 码到 stdout）----
cat > "$ROOT/bin/curl" <<'MOCK'
#!/bin/sh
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
# 真实固件调用：nvram get <key>  -> $1=get, $2=key
[ "$1" = "get" ] && shift
case "$1" in
  wan0_ipaddr) printf '%s' "${MOCK_WAN_IP:-192.168.1.100}" ;;
  wan0_state_t) printf '%s' "${MOCK_WAN_STATE:-2}" ;;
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
for s in cfnotify_sender.sh cfnotify_config.sh; do
  sed -e "s|/koolshare|$ROOT/koolshare|g" -e "s|/tmp/|$ROOT/tmp/|g" \
    "$SRC/scripts/$s" > "$ROOT/koolshare/scripts/$s"
  chmod 755 "$ROOT/koolshare/scripts/$s"
done

SENDER="$ROOT/koolshare/scripts/cfnotify_sender.sh"
CONFIG="$ROOT/koolshare/scripts/cfnotify_config.sh"

# 公共环境变量
export MOCK_DB_FILE="$ROOT/dbus.db"
export MOCK_CRON_LOG="$ROOT/cron.log"
export MOCK_LOGGER_LOG="$ROOT/logger.log"
export PATH="$ROOT/bin:$PATH"
: > "$MOCK_DB_FILE"; : > "$MOCK_CRON_LOG"; : > "$MOCK_LOGGER_LOG"

# 预置配置
dbus set cfnotify_token='test-send-token-12345678'
dbus set cfnotify_server='https://ntfy.588816.xyz/send'
dbus set cfnotify_source='router-A'

echo ""
echo "=== 测试 1：sender source 调用 + HTTP 200/ok:true 成功 ==="
MOCK_CURL_SCENARIO=ok sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "测试标题" "测试内容 with 中文 & 空格" "manuINFO" "unit-test"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t1.out" 2>&1
assert_contains "成功诊断" "$(cat "$ROOT/t1.out")" "OK (HTTP 200"
assert_eq "成功标志" "$(grep -c 'DIAG=OK' "$ROOT/t1.out")" "1"

echo ""
echo "=== 测试 2：HTTP 401 + invalid token -> 失败且脱敏 ==="
MOCK_CURL_SCENARIO=http401 sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t2.out" 2>&1
assert_contains "401 判失败" "$(cat "$ROOT/t2.out")" "失败[HTTP 401"
assert_contains "Token 脱敏" "$(cat "$ROOT/t2.out")" "test...5678(len=24)"
if grep -q "test-send-token-12345678" "$ROOT/t2.out"; then no "明文未泄露"; else ok "明文未泄露"; fi

echo ""
echo "=== 测试 3：HTTP 200 但 ok:false -> 失败（双重校验，防假成功）==="
MOCK_CURL_SCENARIO=falseok sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t3.out" 2>&1
assert_contains "ok:false 判失败" "$(cat "$ROOT/t3.out")" "失败[HTTP 200"

echo ""
echo "=== 测试 4：网络失败 curl=6 -> 失败 ==="
MOCK_CURL_SCENARIO=netfail sh -c '
  . "$1"
  cfnotify_load_config
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t4.out" 2>&1
assert_contains "netfail 判失败" "$(cat "$ROOT/t4.out")" "curl=6"

echo ""
echo "=== 测试 5：未配置 token -> 跳过返回 0 ==="
sh -c '
  cfnotify_token=""
  . "$1"
  cfnotify_send "t" "c"
  echo "DIAG=$cfnotify_last_diag"
' sh "$SENDER" > "$ROOT/t5.out" 2>&1
assert_contains "未配置跳过" "$(cat "$ROOT/t5.out")" "未配置 SEND_TOKEN，跳过"

echo ""
echo "=== 测试 6：config.sh send 子命令（对外接口）==="
MOCK_CURL_SCENARIO=ok sh "$CONFIG" send "标题A" "内容A" "alertWARN" "cli-src" > "$ROOT/t6.out" 2>&1
# 统计成功计数 dbus
_cnt=$(dbus get cfnotify_send_ok)
assert_eq "send 后成功计数=1" "$_cnt" "1"
_last=$(dbus get cfnotify_last_send)
assert_contains "最近发送记录" "$_last" "alertWARN"

echo ""
echo "=== 测试 7：flag 回调 http_response（前端不卡死）==="
for flag in 1 2 3 4 5 6 7 8; do
  MOCK_CURL_SCENARIO=ok sh "$CONFIG" "12345" "$flag" > "$ROOT/f$flag.out" 2>&1
  if grep -q '"result":"12345"' "$ROOT/f$flag.out"; then ok "flag=$flag 有回调"; else no "flag=$flag 有回调"; fi
done

echo ""
echo "=== 测试 8：生命周期 start 注册 cron / stop 移除 ==="
sh "$CONFIG" start > "$ROOT/t8a.out" 2>&1
grep -q 'cfnotify_watchdog' "$MOCK_CRON_LOG" && ok "start 注册看门狗" || no "start 注册看门狗"
[ "$(dbus get cfnotify_enable)" = "1" ] && ok "start 置 enable=1" || no "start 置 enable=1"
sh "$CONFIG" stop > "$ROOT/t8b.out" 2>&1
[ ! -s "$MOCK_CRON_LOG" ] && ok "stop 移除看门狗" || no "stop 移除看门狗"
[ "$(dbus get cfnotify_enable)" = "0" ] && ok "stop 置 enable=0" || no "stop 置 enable=0"

echo ""
echo "=== 测试 9：WAN/IP 事件翻转推送（serverchan 式，不刷屏）==="
dbus set cfnotify_enable=1
dbus set cfnotify_wan_event=1
dbus set cfnotify_ip_event=1
rm -f "$ROOT/tmp/cfnotify.wan_state" "$ROOT/tmp/cfnotify.wan_ip"
dbus set cfnotify_send_ok=0
# 首次 check：只记录基线，不推送
MOCK_WAN_IP=192.168.1.100 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "0" ] && ok "首次仅记录基线不推送" || no "首次仅记录基线不推送"
# IP 变化 -> 推送一次
MOCK_WAN_IP=192.168.1.200 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "1" ] && ok "IP 变化推送一次" || no "IP 变化推送一次"
# 再 check（IP 不变）-> 不重复
MOCK_WAN_IP=192.168.1.200 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "1" ] && ok "IP 不变不重复推送" || no "IP 不变不重复推送"
# WAN 掉线 -> 推送 wanOFFLINE
MOCK_WAN_IP="" MOCK_WAN_STATE=0 MOCK_CURL_SCENARIO=ok sh "$CONFIG" check >/dev/null 2>&1
[ "$(dbus get cfnotify_send_ok)" = "2" ] && ok "WAN 掉线推送一次" || no "WAN 掉线推送一次"

echo ""
echo "=== 汇总 ==="
echo "PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && echo "全部通过 ✅" || echo "存在失败 ❌"
exit $FAIL
