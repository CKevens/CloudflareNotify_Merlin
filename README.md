# CloudflareNotify_Merlin

面向 **NETGEAR RAX50（Asuswrt-Merlin 386.7_2 + ASUSGO 软件中心，hnd 平台）** 的通用推送插件。把路由器的事件与任意脚本的执行结果，推送到你自建的 [Cloudflare Notify](https://github.com/CKevens/cloudflare-notify) 服务（收件箱 + 企业微信群）。

> 各版本的具体变更与可安装包下载见 [GitHub Releases](https://github.com/CKevens/CloudflareNotify_Merlin/releases)；本文件只写介绍 / 原理 / 用法 / 部署。

## 一、介绍

插件本身是一个标准的 ASUSGO softcenter 包，纯脚本实现，不内置任何二进制、不依赖 Entware / opkg。它提供三种推送入口：

- **Web 页手动发送 / 测试通知**：在插件页面填标题、内容即可发一条。
- **事件告警**：WAN 上线/掉线、公网 IP 变化、互联网不可达、网关不可达、设备上下线/陌生 MAC/IP 变化、CPU/内存/存储阈值、Tailscale 断开、路由器重启、通知连续失败与恢复——按需开启，状态**翻转才推送一次**，不刷屏。轻量项每分钟检查，ping/arp/Tailscale 等重量项按可配间隔（默认 5 分钟）探测。
- **对外发送接口**：任意路由器脚本、cron 任务或事件钩子，都能通过一条命令或 source 一个模块推送消息——这是它作为“通用推送插件”的核心价值。

设计上参考了同固件的 `Cloudflare_Tunnels_Merlin` 的 sender 范式，以及 serverChan 插件的推送配置、触发时机、消息格式与日志反馈机制，并针对 386.7_2 的特点做了适配（详见“兼容性”）。

## 二、原理

```
路由器事件 / 脚本  ──调用──>  cfnotify_config.sh send   ──┐
Web 手动发送        ──POST /_api/──>  flag=8              ──┤
看门狗(check,每分钟)  ──WAN/IP/负载/uptime 轻量判定──>     ──┼─> cfnotify_sender.sh
重量探测(每 N 分钟)    ──ping/arp/Tailscale/设备──>         ──┤        │
过滤链(级别→静默→去重→风暴→历史)                          ──┘        │
                                              curl -G --data-urlencode
                                                          │
                                        https://<端点>/send?token=...
                                                          ▼
                              Cloudflare Notify Worker ──> 网页收件箱 + 企业微信群
```

- **配置单一数据源**：所有配置只存 dbus（`cfnotify_*`），Web 页经 `GET /_api/cfnotify` 读取、`POST /_api/` 写入。
- **发送双重校验**：`curl -w` 捕获 HTTP 状态码，同时解析响应体 `ok:true`，两级都通过才算送达，杜绝“假成功”。
- **URL 编码交给 curl**：`--data-urlencode` 处理中文、空格、`&`，不依赖 busybox 的 `od` / `sed`，规避该固件上的历史编码故障。
- **Token 安全**：Token 只作为请求参数传递，不写持久文件、不回显明文；日志中用“前 4 + 后 4 + 长度”脱敏。
- **生命周期**：开机由 `/koolshare/init.d/S98cfnotify.sh` 软链以 `start` 调用，注册每分钟看门狗 cron；停止即移除 cron 并关闭开关（软件中心卸载前置检查只读 `*_enable`）。

## 三、用法

### 3.1 配置

软件中心 → Cloudflare Notify → 填写：

| 项 | 说明 |
|----|------|
| 启用插件 | 开机自启 + 事件看门狗总开关 |
| SEND_TOKEN | Cloudflare Notify 的发送密钥，留空不推送 |
| 发送端点 | 默认 `https://ntfy.588816.xyz/send`；自建服务改填 `https://你的域名/send` |
| 默认来源标识 | 消息 `source` 字段默认值，如 `merlin-router` |
| 事件触发 | WAN/IP/开机为常驻开关；互联网/网关/设备/性能/Tailscale/重启/通知失败为 v1.2 独立开关（默认全关，按需开启省资源） |
| 探测间隔 | 重量探测（ping/arp/Tailscale/设备）默认每 5 分钟，可填 0 改为每分钟 |
| 阈值告警 | 负载（1 分钟均值）、内存%、存储%、连续 N 次超阈才告警 |
| 告警分级 | 最低推送级别（P1 严重 → P4 调试）、标题级别前缀、自定义类型映射 |
| 降噪 | 连续异常阈值、静默时段、去重窗口、每分钟上限、恢复通告 |
| 本机采集 | 负载/内存默认开；存储/在线设备/流量按需开（均只读本地，零网络开销） |

填好后先点“提交”，再按需“启动 / 重启”。点“测试通知”，日志显示成功才算送达。

插件内置过滤链：所有消息在发送前依次经过「级别门槛 → 静默 → 去重 → 风暴限流」本地判定，被过滤的消息按 `DROP_*` 原因写入历史，不消耗网络请求。P1 严重告警在静默期与免打扰期仍强制送达。

### 3.2 命令行控制

```sh
/koolshare/scripts/cfnotify_config.sh start|stop|restart|check|collect|probe
/koolshare/scripts/cfnotify_config.sh silence <分钟>     # 临时免打扰，0=取消
/koolshare/scripts/cfnotify_config.sh history [n]        # 查看最近 n 条推送历史
/koolshare/scripts/cfnotify_config.sh stats              # 成功/失败/丢弃计数
```

- `check`：执行一次看门狗检查（cron 调用；无事件时不产生任何网络请求）。
- `collect`：立即采集一次本机状态（负载/内存等），结果写入 `/tmp/cfnotify.status`。
- `probe`：立即探测全部事件（忽略探测间隔），用于验证事件配置是否生效。

### 3.3 对外发送接口（核心）

**方式 A — 单条发送（任意脚本 / cron 最直接）：**

```sh
/koolshare/scripts/cfnotify_config.sh send "标题" "内容" [类型] [来源] [级别]
```

示例：

```sh
/koolshare/scripts/cfnotify_config.sh send "备份完成" "已备份 3.2GB。" backupOK nas P3
```

- 级别（可选，P1–P4）省略时按类型自动映射；手工发送不受去重/风暴限流影响，但仍过级别门槛与静默规则。

**方式 B — source 模块（一个脚本内发多条，省去多次进程启动）：**

```sh
source /koolshare/scripts/cfnotify_sender.sh
cfnotify_load_config
cfnotify_send "磁盘告警" "剩余空间 5%" "alertWARN" "nas"
echo "$cfnotify_last_diag"   # 成功/失败诊断
```

- 返回码：`0` 成功 / `1` 失败 / 未配置 Token 视为“无需发送”返回 `0`。
- 类型（type）任意字符串，建议沿用惯例：`manuINFO`（手动）、`sysINFO`（系统）、`alertWARN`（告警）、`wanONLINE`/`wanOFFLINE`、`ipCHANGED`、`bootNOTIFY`、`backupOK`。
- 来源（source）省略时用页面配置的默认值。

更多示例见 `examples/`：`send_from_script.sh`（脚本调用）、`wan-event-hook.sh`（零延迟 WAN 事件钩子，可选）。

### 3.4 日志与反馈

- 插件日志：`/tmp/upload/cfnotify_log.txt`，Web 页经 `GET /_temp/cfnotify_log.txt` 读取。
- 系统日志：每次发送成功/失败均写 `logger`（`[cfnotify]` 前缀）。
- 页面展示：服务状态徽标、成功/失败/丢弃计数、最近活动、最近发送结果。
- 推送历史：`/tmp/upload/cfnotify_history.log`，Web 页表格展示（最新在前）；每行 `时间|级别|类型|来源|标题|状态|渠道|诊断`，`OK`=送达、`FAIL`=失败、`DROP_*`=按规则过滤。
- 历史与统计存于内存临时目录，重启清空，不占用闪存；行数上限可配（默认 200）。
- 失败诊断含 HTTP 状态码、curl 错误、响应体摘要；Token 无效时附脱敏值供核对。

## 四、部署

1. 从 Releases 下载 `cfnotify.tar.gz`，在路由器 Web 管理页 → 软件中心 → 本地安装，选择该包。
2. 也可手动安装：

```sh
scp cfnotify.tar.gz admin@192.168.50.1:/tmp/
ssh admin@192.168.50.1
cd /tmp && tar -xzf cfnotify.tar.gz
sh /tmp/cfnotify/install.sh
```

3. 安装后在插件页填 SEND_TOKEN，“提交” → “启动” → “测试通知”验证送达。
4. 卸载：软件中心要求插件处于“关闭”状态，先点“停止”（同时关闭开关），再到软件中心卸载；脚本也可执行 `/koolshare/scripts/uninstall_cfnotify.sh`。

### 源码打包

```sh
sh build.sh      # 生成 cfnotify.tar.gz（一级目录 cfnotify）
```

## 五、目录结构

```
CloudflareNotify_Merlin/
├── cfnotify/                         # 插件源码（即安装包一级目录）
│   ├── .valid                        # 平台标记 hnd
│   ├── version                       # 版本号
│   ├── config.json.js                # 软件中心元数据
│   ├── config.json                   # 插件元数据
│   ├── install.sh                    # 安装入口
│   ├── uninstall.sh                  # 卸载入口
│   ├── scripts/
│   │   ├── cfnotify_config.sh        # 服务/控制/看门狗/对外 send 接口
│   │   ├── cfnotify_sender.sh        # 公共发送模块（可被 source 复用）
│   │   ├── cfnotify_filter.sh        # 过滤链：级别/静默/去重/风暴/历史/锁
│   │   ├── cfnotify_collect.sh       # 本机状态采集（负载/内存/存储/设备/流量）
│   │   └── cfnotify_events.sh        # 事件检测：互联网/网关/设备/性能/Tailscale/重启/通知失败
│   ├── webs/Module_cfnotify.asp      # Web 管理页
│   └── res/icon-cfnotify.png         # 菜单图标
├── examples/                         # 调用示例
├── tests/                            # 本机 mock 验证脚本
└── build.sh                          # 打包脚本
```

安装到路由器后的落点：

| 源 | 目标 | 说明 |
|----|------|------|
| `scripts/*` | `/koolshare/scripts/*` | 服务脚本 + 发送/过滤/采集/事件模块 |
| `webs/*` | `/koolshare/webs/*` | Web 页面 |
| `res/*` | `/koolshare/res/*` | 图标 |
| — | `/koolshare/init.d/S98cfnotify.sh` | 软链指向 config.sh，开机自启 |
| — | `/tmp/upload/cfnotify_log.txt` | 运行日志 |
| — | `/tmp/upload/cfnotify_history.log` | 推送历史（含 DROP_* 原因） |
| — | `/tmp/cfnotify.wan_state` / `.wan_ip` | WAN/IP 状态基线（翻转判定用） |
| — | `/tmp/cfnotify.net_state` / `.gw_state` / `.ts_state` / `.clients` / `.uptime` | 事件状态基线（全部 tmpfs，不写闪存） |

## 六、兼容性注意事项

1. **仅 hnd 平台**：`.valid` 为 `hnd`，安装时 `platform_test` 校验 `/koolshare` 与 `/usr/bin/skipd`，其他平台（qca/mtk/ipq 等）会拒绝安装。纯脚本逻辑在 386.7_2 的 busybox ash 上验证语法与流程。
2. **不写 `/opt`、不调用 `opkg`**：与 `Cloudflare_Tunnels_Merlin` 一致的独立包形态，避免 Entware 依赖。
3. **URL 编码**：必须用 `curl --data-urlencode`，不要用 `od`/`sed` 自行编码（busybox 的 `od -An -tx1` 带地址前缀、`sed` 不支持 `\{n,\}` 区间量词，会导致 401/400）。
4. **双重校验**：固件的 curl 对 HTTP 401/5xx 默认仍返回 0，必须 `-w` 捕获状态码 + 校验响应体 `ok:true`。
5. **卸载开关**：停止时务必把 `cfnotify_enable` 置 0——软件中心卸载前置检查只读该 dbus 值，不看进程；本插件无后台进程，靠 cron 运行。
6. **多插件共用 `/_api/` 与 `/_temp/`**：Web 通信与日志读取遵循官方约定，避免自造接口。
7. **事件不刷屏**：WAN/IP 首次启用只记录基线、不推送；用户主动“停止”会清基线，避免把停机期间的变化误报为翻转。
8. **返回按钮**：固件软件中心入口路径不统一，页面优先 `history.back()`，兼容多入口。

## 七、致谢

- ASUSGO / KoolCenter（koolshare）社区：软件中心框架与插件规范。
- Asuswrt-Merlin 项目：稳定、可扩展的路由器固件基础。
- `Cloudflare_Tunnels_Merlin` 与 serverChan 插件：实现范式参考。
