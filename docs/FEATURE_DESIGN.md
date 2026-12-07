# CloudflareNotify_Merlin 功能扩展设计（v1.1 ~ v1.3）

> 定位不变：**独立通用推送插件**，纯 shell、cron 看门狗、无后台常驻进程、dbus 单一配置源。
> 设计目标：**功能全面 + 快 + 低资源**。所有过滤在本地完成，只有真正要推送时才建立网络连接。
> 本文件只写设计；具体版本变更写 Releases。README 保持不变。
> **已按用户提供的《路由器状态推送插件功能需求》逐章校准（2026-12-07）**，对照与裁剪决策见 §0.3。

## 0. 约束与设计原则

### 0.1 硬件/固件约束

> 适配范围：初始面向 RAX50 · 386.7_2 · hnd（rogsoft 1.5 代）。后续扩展兼容 arm380（380.70_0-X7.9.1，如 R6400V2，软件中心 1.0 代），两者均为博通 ARMv7/ARMv8、纯脚本实现。下表约束对两代同样成立；Web API 差异由页面运行时探测并切换（1.5 用 `/_api/`，1.0 用 `/dbconf` + `/applydb.cgi`），操作码经临时 dbus 键 `cfnotify_action` 传递。

| 约束 | 设计应对 |
|------|----------|
| armv7l 32 位、内存有限 | 全部 busybox ash，不用 python/jq/node；状态文件放 `/tmp`(tmpfs)，单文件 < 10KB |
| cron 最小粒度 1 分钟 | 看门狗保持每分钟一次，但单次 `check` 目标耗时 **< 1 秒**；零事件时 **0 次 curl** |
| dbus 每次调用是独立进程 | 每条脚本 **只 `eval $(dbus export cfnotify_)` 一次**；统计计数先写 tmpfs，批量回写 |
| JFFS 空间宝贵 | 历史日志放 `/tmp`，限长（默认 200 行）；不落地额外二进制 |
| 多插件共用 cron/_api | 所有键统一 `cfnotify_` 前缀；cron 任务名 `cfnotify_watchdog`，退出即注销 |
| 用户可能手动 `send` 与 cron 并发 | 用 `mkdir` 原子锁 `/tmp/cfnotify.lock`，防止 check 重叠写状态 |

### 0.2 核心数据流（保持现有架构，只在前方加过滤层）

```
事件源 ──规范化(level/type/source/fp)──> [静默] ─> [去重] ─> [抑制/恢复] ─> [分级路由] ─> sender ─> 历史
   │                                        │          │           │
   └── WAN/IP/开机/阈值/定时/脚本 ─────────── 全本地判断，零网络 ───────────┘
```

**不变量**（任何扩展不得破坏）：
1. `cfnotify_config.sh send "<title>" "<content>" [type] [source]` 五参以内行为不变。
2. sender 的 HTTP 状态码 + `ok:true` 双重校验、Token 脱敏、`--data-urlencode` 不变。
3. 无后台进程；停止 = 注销 cron + `enable=0`。
4. 未配置 Token 时任何路径都返回“跳过”，不报错、不刷日志。

---

### 0.3 需求文档对照与校准（《路由器状态推送插件功能需求》）

用户提供的需求文档描述的是一个**通用监控平台**（含多路由器集中监控、SSH/SNMP/MQTT/Syslog/Telemetry 适配器、Docker/Python/Node.js/HA 部署、SQLite/CSV 历史、图表面板、多语言等；文末注明部分内容由豆包 AI 生成）。本插件硬约束为**单台 RAX50 本机运行、busybox ash、cron 驱动、无 daemon、JFFS 极省**，两者范围不一致。校准原则：

1. **直接吸收**：告警级别、触发条件、阈值、抑制、静默、多渠道、历史、日志、安全脱敏、配置导入导出、验收——这些是本轮明确要求，且与定位一致。
2. **本机化裁剪**：文档中的"采集"能力只保留**本机可廉价读取**的项（`nvram` / `/proc` / `wl` / `arp` / `ifconfig`），去掉"远程采集多台路由器"。
3. **明确不做**：违背"快、省资源、无二进制依赖、无 daemon"的项——多路由器集中监控、SSH/SNMP/Telemetry 适配器、Docker/Python/Node/HA 部署、SQLite/CSV 持久化、图表、多语言、单设备配置（单机无需）。

| 文档章节 | 决策 | 落地方式 / 理由 |
|---|---|---|
| 1 概述与设计原则 | 吸收 | §0 已覆盖低资源、多渠道、告警降噪、配置安全、稳定容错 |
| 2.1 路由器连接管理 | **裁剪**（保留"连接测试"语义） | 本机运行，无"添加多台/远程登录采集"；连接测试映射为 Web「测试通知」 |
| 2.2 基础状态采集 | **本机化裁剪** | 新增模块 I：只采本机负载/内存/存储/WAN/IP/流量/在线设备数；温度、路由表、VPN/Docker、OOM 不做（无可靠廉价接口） |
| 2.3 定时状态推送 | 扩展吸收 | B3 由"每日"扩展为 5/15/30/60 分钟/每日/自定义 cron + 内容选择（§2.5b） |
| 2.4 实时事件告警 | 扩展吸收 | §2.5a 列出本机可检测事件、数据源、默认级别 |
| 3 告警规则配置 | 吸收 | 阈值表见 §2.5b；规则能力见 A/C/D；抑制见 C3 |
| 4 通知渠道 | 部分吸收 | 后端 Cloudflare Notify 已支持企业微信/钉钉/飞书等转发；插件侧只加"通用 Webhook 备用渠道"（E2），不重复实现 8 种直发，避免体积与资源膨胀 |
| 5 设备识别与在线列表 | **本机化裁剪** | 只做在线设备数 + 指定 MAC 上下线/陌生 MAC 告警；OUI 厂商库、分组、黑白名单 UI 不做 |
| 6 流量统计 | **最小化** | 只读 `/proc/net/dev` 算实时速率与当日累计（放 tmpfs）；SQLite/CSV/外部 DB/排行榜不做 |
| 7 状态面板与日志 | 吸收 | F 历史 + 现有运行日志 + 脱敏；分类筛选在 Web 用文本过滤实现 |
| 8 配置管理 | 部分吸收 | 全局配置 + 导入导出 + 校验 + 一键测试实现（H1/H4）；"单设备配置/环境变量覆盖"因单机定位裁剪 |
| 9 安全要求 | 吸收 | 新增 §8.6：脱敏、令牌显示隐藏、证书开关、消息不泄露、Web 访问控制、禁止高风险操作、超时与大小限制 |
| 10 运行部署 | **裁剪** | 只保留"定时任务 + 并发限制 + 失败退避"（G1/G4）；Docker/Python/Node/HA/OpenWrt 适配器不适用 |
| 11 验收标准 | 吸收 | §11 测试矩阵 T-A~T-I 覆盖基础/稳定性/安全三类 |
| 12 建议优先级 | 吸收 | §10 分期路线按 P0/P1/P2 映射 |
| 13 推荐配置示例 | 转换 | §8.7 给出等价 dbus 配置序列（替代 YAML） |

---

## 1. 模块 A：告警级别与消息模型

### 1.1 功能清单
- A1 四级告警：`P1 严重` / `P2 警告` / `P3 提示` / `P4 调试`。
- A2 每条消息携带完整元数据：`level|type|source|title|content|fingerprint|ts`。
- A3 类型→级别默认映射表（内置），支持用户自定义覆盖。
- A4 最低推送门槛 `level_min`：低于该级别的消息直接丢弃（在发送前，零成本）。
- A5 标题自动加级别前缀（`[严重]`/`[警告]`/`[提示]`），收件箱一眼分优先级。

### 1.2 适用场景
- script 里 `send "备份完成"` 属 P3，深夜自动静默；而 WAN 掉线属 P1，任何时候必须送达。
- 用户只想收告警不想收日常提示 → 设 `level_min=P2`。

### 1.3 优先级
**P0**（其余模块都依赖级别字段）。

### 1.4 关键交互
- CLI 扩展第 5 参：`send <title> <content> [type] [source] [level]`；level 可省略，省略时查映射表。
- source 模块新增：`cfnotify_send <title> <content> [type] [source] [level]`。
- Web「手动发送」增加级别下拉框。
- 内部函数：`_cfn_norm_level <level|type>` → 输出规范级别字符串。

### 1.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_level_min` | `P4` | 最低推送级别，P4=全部推送 |
| `cfnotify_level_prefix` | `1` | 是否在标题加 `[级别]` 前缀 |
| `cfnotify_level_map` | 空 | 自定义映射，格式 `type:P1,type2:P3` |

内置默认映射（type→level）：
`wanOFFLINE:P1` / `ipCHANGED:P2` / `bootNOTIFY:P3` / `manuINFO:P3` / `alertWARN:P1` / `sysINFO:P3` / `backupOK:P3` / `wanONLINE:P3` / `*_DEBUG:P4`。

### 1.6 验收标准
- 传入 `level=P3`、`level_min=P2` → 不调用 curl，`history` 记一条 `DROP_LEVEL`。
- 省略 level、传 `type=alertWARN` → 自动判为 P1，标题带 `[严重]`。
- 自定义 `level_map="backupOK:P1"` 后，`backupOK` 类消息按 P1 处理。
- 五参调用与三参调用返回码、日志格式一致（向后兼容）。

---

## 2. 模块 B：触发条件引擎

### 2.1 功能清单
- B1 **状态翻转触发**（已有）：WAN up/down、IP 变化。
- B2 **连续失败触发**（N-strikes）：连续 N 次检查异常才告警，过滤单次抖动。
- B3 **定时汇总触发**：每日固定时刻发“运行日报”（在线时长、当日推送数、失败数）。
- B4 **阈值触发**（可选开关）：系统负载、内存余量、WAN 在线时长异常；阈值可配。
- B5 **外部事件触发**（已有）：CLI `send`、source 模块、Web 手动发送。
- B6 **事件钩子（可选、零延迟）**：wan-start/nat-start 调 `send`，绕过 1 分钟轮询延迟（示例已提供）。

### 2.2 适用场景
- WAN 偶发闪断一次不应打扰 → N-strikes 设为 3（连续 3 分钟掉线才报）。
- 每天早上 8 点收到路由器“昨日运行报告” → 定时汇总。
- 路由器长期在线但负载异常 → 阈值触发（仅在开启时读取 `/proc/loadavg`，单次读取极廉价）。

### 2.3 优先级
B1/B2/B6 = **P0**；B3/B5 = **P1**；B4 = **P2**（按需开启，默认关）。

### 2.4 关键交互
- `check` 内统一调用 `collect_events()`，返回事件列表（每项含 type/level/content/fp）。
- N-strikes 计数放 `/tmp/cfnotify.strike.<type>`，`_cfn_strike <type> <cond>` 返回是否达阈值。
- 定时汇总用 cron 独立任务 `cfnotify_digest`（与看门狗分开，避免每分钟判断）。

### 2.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_trig_wan` | `1` | WAN 上线/掉线 |
| `cfnotify_trig_ip` | `1` | IP 变化 |
| `cfnotify_trig_boot` | `0` | 开机通知 |
| `cfnotify_trig_digest` | `0` | 每日汇总 |
| `cfnotify_digest_time` | `08:00` | 汇总时刻（本地时间 HH:MM） |
| `cfnotify_strike_n` | `3` | 连续失败告警阈值 |
| `cfnotify_thr_enable` | `0` | 阈值触发总开关 |
| `cfnotify_thr_load` | `2.0` | 1 分钟负载阈值 |
| `cfnotify_thr_mem_kb` | `8192` | 最小可用内存 KB |

### 2.5a 事件清单与数据源（需求文档 §2.4 的本机化）

| 类别 | 事件 | 本机数据源 | 默认级别 | 落地版本 |
|---|---|---|---|---|
| 网络 | WAN 断开 / 上线 | `nvram get wan0_state_t` | P1 / P3 | v1.1（已有） |
| 网络 | 公网 IP 变化 | `nvram get wan0_ipaddr` | P2 | v1.1（已有） |
| 网络 | 互联网不可达 | `ping -c1 -W1`（可关） | P1 | v1.2 |
| 网络 | PPPoE 重拨 | `nvram` / 系统日志关键字 | P2 | v1.2 |
| 网络 | 接口 Down / 丢包超阈 | `/proc/net/dev` | P2 | v1.2 |
| 设备 | 指定 MAC 上线 / 下线 | `arp -an` + `wl assoclist` | P2 | v1.2 |
| 设备 | 陌生 MAC 接入 | 白名单外 MAC | P2 | v1.2 |
| 设备 | 设备 IP 变化 | arp 缓存对比 | P3 | v1.2 |
| 性能 | 负载持续过高 | `/proc/loadavg`（CPU 使用率需 top，代价高，默认用负载） | P2 | v1.2 |
| 性能 | 内存占用超阈 | `/proc/meminfo` | P2 | v1.2 |
| 性能 | 存储占用超阈 | `df -P /jffs` | P2 | v1.2 |
| 服务 | 路由器重启 | uptime 回退检测 | P3 | v1.1 |
| 服务 | 通知渠道发送失败 | sender 返回码 | P2 | v1.1（已有计数） |
| 服务 | 采集失败 | check 内计数 | P2 | v1.2 |

> 温度、DNS 解析失败、路由表变化、VPN/Docker 状态、固件版本更新：本机无稳定廉价接口或需额外工具，**不纳入本期**（符合"快、省资源"）。

### 2.5b 阈值表与周期推送（需求文档 §3.1 / §2.3 的吸收）

| 指标 | dbus 字段 | 默认 | 判定 |
|---|---|---|---|
| 负载（1min） | `cfnotify_thr_load` | `2.0` | 连续 N 周期超阈，`N=cfnotify_thr_n`（默认 2） |
| 内存占用率 | `cfnotify_thr_mem` | `90` | 百分比，连续 N 周期 |
| 存储占用率 | `cfnotify_thr_disk` | `90` | `df -P /jffs` |
| 设备离线时长 | `cfnotify_thr_client_off` | `10` | 分钟 |
| 丢包率 | `cfnotify_thr_loss` | `5` | 百分比 |
| WAN 延迟 | `cfnotify_thr_ping_ms` | `200` | ms，仅开启连通性检测时 |
| 温度 | — | — | 无可靠接口，不实现 |

周期摘要：`cfnotify_digest_cron` 默认 `0 8 * * *`（每日 8 点），可选 `*/15 * * * *` 等；内容由 `cfnotify_digest_content` 选择 `abnormal|summary|clients|traffic`；单机无分组概念，用 source 区分来源。

### 2.6 验收标准
- WAN 连续掉线 2 次（2 分钟）不推送，第 3 次推送 P1；期间恢复则计数清零。
- 设置 `digest_time` 为当前分钟后触发 digest 任务 → 收 1 条汇总，内容含当日成功/失败计数。
- `thr_enable=0` 时 `check` 不读取 `/proc/loadavg`（mock 中断言无该调用）。
- 零事件时 `check` 内 curl 调用次数 = 0，耗时 < 1s。

---

## 3. 模块 C：去重与抑制

### 3.1 功能清单
- C1 **指纹去重**：`fp = md5(type|source|关键字段)`（无 md5 时用 `cksum`）；同 fp 在窗口内只推一次。
- C2 **抖动抑制（flapping）**：同一类事件在 T 秒内翻转超过 M 次 → 暂停该类推送并单独发一条“频繁抖动”告警。
- C3 **恢复通告**：P1/P2 告警条件解除时发 `[恢复]` 消息（可关）；与告警共享指纹，形成成对事件。
- C4 **告警升级**：同一未恢复告警持续超过 X 分钟 → 升级一级重发一次（避免被静默吞掉）。
- C5 **全局风暴限流**：单位时间内推送总数上限（默认 10 条/分钟），超限丢弃并记录 `DROP_STORM`。

### 3.2 适用场景
- 运营商网络抖动，WAN 一分钟上下线十几次 → C2 抑制，只报一次“频繁抖动”。
- 严重告警在静默期产生但一直未恢复 → C4 升级后绕过静默（与模块 D 联动）。

### 3.3 优先级
C1/C3/C5 = **P0**；C2 = **P1**；C4 = **P2**。

### 3.4 关键交互
- 单一状态文件 `/tmp/cfnotify.fp`，每行 `fp|last_ts|count`，写入时 `tail -n 200` 限长。
- 判定顺序：`level_min`(A4) → `静默`(D) → `fp去重`(C1) → `flap`(C2) → `storm`(C5) → 发送。
- 恢复事件用 `type=RESOLVED`、 fp 与原告警一致，模块 C1 允许“成对”通过一次。

### 3.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_dedup_win` | `300` | 同指纹去重窗口（秒） |
| `cfnotify_flap_win` | `600` | 抖动统计窗口（秒） |
| `cfnotify_flap_max` | `5` | 窗口内翻转次数阈值 |
| `cfnotify_recovery` | `1` | 是否发恢复通告 |
| `cfnotify_escalate_min` | `0` | 升级分钟数，0=关闭 |
| `cfnotify_storm_max` | `10` | 每分钟最大推送数，0=不限 |

### 3.6 验收标准
- 同指纹消息间隔 100s 内发 3 次 → 实际只推送 1 次，历史记 2 条 `DROP_DEDUP`。
- `flap_win=60, flap_max=3`：60s 内翻转 4 次 → 推送 1 条“频繁抖动”，普通翻转消息被抑制。
- `recovery=1`：WAN 掉线告警后恢复 → 收到 `[恢复] WAN 已上线` 一条。
- `storm_max=2`：1 分钟内第 3 条不同消息 → 丢弃并写 `DROP_STORM`。

---

## 4. 模块 D：静默规则

### 4.1 功能清单
- D1 **每日静默时段**：`HH:MM-HH:MM`，支持跨午夜，最多 2 段。
- D2 **按级别静默**：静默期只压 P3/P4，P1/P2 照常（可配 `quiet_levels`）。
- D3 **临时免打扰（snooze）**：`silence <分钟>` 或 Web 按钮，到时自动失效。
- D4 **维护模式**：一键静默全部非 P1，用于固件升级/配置变更期间。
- D5 **来源白名单**：指定 source 永不被静默（如监控脚本的心跳）。

### 4.2 适用场景
- 夜间 23:00–07:00 不想被 P3 打扰，但 WAN 掉线（P1）必须响铃。
- 手动升级固件 30 分钟 → 开 snooze 30 分钟，避免告警轰炸。

### 4.3 优先级
D1/D2/D3 = **P0**；D4/D5 = **P1**。

### 4.4 关键交互
- `_cfn_in_quiet <now_HHMM>` → 返回 0/1；纯字符串比较，不用 date 库。
- CLI：`cfnotify_config.sh silence 30` / `silence 0`（取消）；Web 按钮复用 flag=9。
- 静默丢弃必须写历史 `DROP_QUIET`，便于事后追溯“为什么没收到”。

### 4.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_quiet_enable` | `0` | 静默时段开关 |
| `cfnotify_quiet_from1` | `23:00` | 时段1起 |
| `cfnotify_quiet_to1` | `07:00` | 时段1止 |
| `cfnotify_quiet_from2` | 空 | 时段2 |
| `cfnotify_quiet_to2` | 空 | 时段2 |
| `cfnotify_quiet_levels` | `P3,P4` | 静默期被压制的级别 |
| `cfnotify_snooze_until` | `0` | 临时静默截止 epoch |
| `cfnotify_maintenance` | `0` | 维护模式 |
| `cfnotify_quiet_bypass_src` | 空 | 白名单 source，逗号分隔 |

### 4.6 验收标准
- 静默时段内 P3 → 不推送、历史 `DROP_QUIET`；同刻 P1 → 正常推送。
- `silence 30` 后 30 分钟内全部级别（除 P1 可配）被压，过期自动恢复。
- 跨午夜时段 `23:00-07:00` 在 00:30 判定为静默。
- 白名单 source 在静默期仍送达。

---

## 5. 模块 E：通知渠道与路由

### 5.1 功能清单
- E1 **主渠道**（已有）：Cloudflare Notify，token + server 可配。
- E2 **备用渠道**：通用 Webhook（POST JSON），可指向另一个 cf-notify / Server酱 / PushPlus / Telegram 网关。
- E3 **按级别路由**：`route` 配置决定哪些级别走哪些渠道（如 P1 双发，P3 只主渠道）。
- E4 **失败转移**：主渠道失败（双重校验不通过）→ 自动尝试备用渠道（可关）。
- E5 **渠道级开关**：每渠道独立启用，互不干扰。

### 5.2 适用场景
- 主服务临时不可达时，重要告警通过备用 webhook 仍送达。
- 日常提示只走主渠道节省资源，严重告警双发确保到达。

### 5.3 优先级
E1/E3 = **P0**；E2/E4/E5 = **P1**。

### 5.4 关键交互
- sender 扩展为多渠道调度：`cfnotify_send` 内部遍历启用渠道，按 `route` 过滤。
- Webhook 用 `curl -X POST -H 'Content-Type: application/json' -d '{...}'`，JSON 手工拼接（无 jq）。
- 主渠道保留 GET `--data-urlencode`（现有行为），备用渠道走 POST。

### 5.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_ch1_enable` | `1` | 主渠道（Cloudflare Notify） |
| `cfnotify_ch2_enable` | `0` | 备用 Webhook |
| `cfnotify_ch2_url` | 空 | Webhook URL |
| `cfnotify_ch2_token` | 空 | Webhook 附带的 key（放 header 或 body） |
| `cfnotify_ch2_levels` | `P1,P2` | 走备用渠道的级别 |
| `cfnotify_failover` | `0` | 主失败时自动走备用 |
| `cfnotify_route` | `P1:1,2;P2:1;P3:1;P4:1` | 级别→渠道映射 |

### 5.6 验收标准
- `route="P1:1,2"` + 备用开启 → P1 消息触发 2 次 curl（主+备），P3 只触发 1 次。
- 主渠道 mock 返回 401 且 `failover=1` → 备用渠道仍收到消息，历史记 `FAILOVER_OK`。
- 备用渠道关闭时，无论 route 如何都只走主渠道。

---

## 6. 模块 F：历史记录与统计

### 6.1 功能清单
- F1 **推送历史**：追加式日志，每行 `ts|level|type|source|title|status|channel|diag`。
- F2 **丢弃审计**：所有被过滤的消息都记一行（含原因 `DROP_*`），可追溯。
- F3 **限长轮转**：默认 200 行，超过用 `tail -n` 截断（单次廉价操作）。
- F4 **统计计数**：成功/失败/去重/静默丢弃分级计数，Web 展示。
- F5 **查询接口**：CLI `history [n]` / `stats`，Web 表格按级别/状态筛选。

### 6.2 适用场景
- 排查“为什么没收到告警” → 查历史里的 `DROP_QUIET` / `DROP_DEDUP`。
- 统计一周内推送成功率 → 看 Web 计数。

### 6.3 优先级
F1/F2/F3 = **P0**；F4/F5 = **P1**。

### 6.4 关键交互
- 历史文件 `/tmp/upload/cfnotify_history.log`，与现有运行日志分离，避免互相污染。
- 写历史统一走 `_cfn_history <status> <level> <type> <source> <title> <diag>`。
- 统计计数先用 tmpfs 文件 `/tmp/cfnotify.stats`，Web 刷新时批量回写 dbus（减少 dbus 进程数）。

### 6.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_hist_enable` | `1` | 历史记录开关 |
| `cfnotify_hist_lines` | `200` | 最大行数（1-1000） |
| `cfnotify_stat_ok` | `0` | 成功计数（批量回写） |
| `cfnotify_stat_fail` | `0` | 失败计数 |
| `cfnotify_stat_drop` | `0` | 丢弃计数 |

### 6.6 验收标准
- 连发 250 条 → 历史文件行数 ≤ 200，且保留最新记录。
- 每条被过滤消息在历史中有对应 `DROP_*` 行，原因准确。
- 统计计数与历史中 `OK`/`FAIL` 行数一致（允许批量回写延迟 ≤ 1 分钟）。

---

## 7. 模块 G：性能与资源治理

### 7.1 功能清单
- G1 **单进程锁**：`mkdir /tmp/cfnotify.lock` 原子锁，防 cron 重叠；超时自动清理（>5 分钟视为陈旧）。
- G2 **批量 dbus 回写**：统计先写 tmpfs，每次 check 末尾或 Web 刷新时合并写一次。
- G3 **零事件快路径**：无事件时 `check` 只读少量 nvram/proc，**不调用 curl、不写历史**。
- G4 **curl 超时收敛**：连接超时 5s、总超时 15s，失败退避（连续失败 N 次后拉长检查间隔）。
- G5 **日志轮转**（已有）：超阈值保留尾部 500 行。
- G6 **缓存配置**：同一进程内所有函数共享 `eval $(dbus export)` 的结果，不重复读 dbus。

### 7.2 适用场景
- 低端路由器上长期运行，不因推送插件影响主路由功能。
- 网络异常时避免 curl 长时间挂起拖垮 cron。

### 7.3 优先级
G1/G2/G3/G4 = **P0**；G5/G6 = **P1**。

### 7.4 关键交互
- `_cfn_lock()` / `_cfn_unlock()` 用 `mkdir` + `rmdir`。
- 连续失败计数 `/tmp/cfnotify.failcnt`；达到阈值后 `check` 跳过网络发送，仅记录。
- 性能预算：`check` 冷启动 < 1s、常驻内存增量 < 2MB、闲置 CPU 占用 ≈ 0。

### 7.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_lock_enable` | `1` | 进程锁开关 |
| `cfnotify_fail_backoff` | `3` | 连续失败 N 次后退避 |
| `cfnotify_curl_conn_timeout` | `5` | 连接超时（秒） |
| `cfnotify_curl_max_time` | `15` | 总超时（秒） |
| `cfnotify_log_maxkb` | `1024` | 日志轮转阈值 KB |

### 7.6 验收标准
- 并发触发两次 `check` → 第二次因锁存在直接退出，无重复推送。
- 零事件 `check` 的 mock 断言：curl 调用 0 次、history 无新增行。
- mock curl 挂起 20s → `check` 在 15s 内返回，不阻塞后续 cron。
- 连续 3 次发送失败 → 第 4 次 check 不发 curl，仅写退避日志。

---

## 8. 模块 H：实用增强

### 8.1 功能清单
- H1 **配置导出/导入**：`cfnotify_config.sh export` 输出 JSON 到 `/tmp/upload/`；`import <file>` 恢复（自动脱敏提示）。
- H2 **消息模板**：内置模板（WAN 上下线/IP 变化/备份结果），支持变量 `{ip}`/`{time}`/`{host}`。
- H3 **分级测试**：Web「测试通知」增加级别下拉，逐条验证级别路由与静默规则。
- H4 **CLI 状态速查**：`status` / `stats` / `history [n]` / `silence [min]` 一行命令。
- H5 **多设备来源标识**：`source` 参数灵活填，收件箱按设备区分（已有，强化说明）。
- H6 **首次安装引导安装完成后自动发一条“插件已就绪”P3 消息（可关），验证链路。

### 8.2 适用场景
- 换新路由器 → 导出配置 JSON，新机导入即恢复全部规则。
- 不想记 `send` 参数 → 用模板 `tpl wan_down` 一键发送标准格式消息。

### 8.3 优先级
H1/H4 = **P1**；H2/H3/H5/H6 = **P2**。

### 8.4 关键交互
- `export` 生成 `cfnotify-config-YYYYMMDD.json`，含所有非敏感 dbus 值；token 用 `***` 占位。
- `import` 逐键 `dbus set`，导入后提示“需重新启动服务”。
- 模板在 `cfnotify_templates.sh` 中定义，`send_tpl <name> [vars]`。

### 8.5 配置/数据字段
| dbus key | 默认 | 说明 |
|----------|------|------|
| `cfnotify_welcome_msg` | `1` | 首次安装就绪消息 |
| `cfnotify_export_path` | `/tmp/upload` | 导出目录 |
| `cfnotify_tpl_custom` | 空 | 自定义模板（可选） |

### 8.6 验收标准
- `export` 输出 JSON 中 token 字段为 `***`，导入后其他配置逐项一致。
- `send_tpl wan_down` 生成的消息含当前 IP 与时间，级别自动为 P1。
- `history 5` 只返回最近 5 行；`stats` 返回三项计数。

---

## 8.5 模块 I：本机状态采集（需求文档 §2.2 的本机化裁剪）

### 8.5.1 功能清单
- I1 采集范围（全部本机、全部 busybox 命令）：负载 `/proc/loadavg`、内存 `/proc/meminfo`、存储 `df -P`、WAN 状态/IP `nvram`、流量 `/proc/net/dev`、在线设备数 `arp -an` / `wl assoclist`。
- I2 采集时机：默认**只在定时摘要或阈值触发时**采集；普通 `check` 每分钟只读 WAN/IP 两个 nvram 键（< 10ms）。
- I3 结果以单行 KV 缓存到 `/tmp/cfnotify.status`，供摘要模板与阈值判定复用，避免重复读 proc。
- I4 指定 MAC 监控：白名单 MAC 的上下线判定（可选，默认关）。

### 8.5.2 适用场景
- 每天早 8 点收到含负载/内存/WAN/IP/在线设备数的运行日报。
- 内存连续 2 个周期 > 90% 时告警；WAN 掉线立即告警。

### 8.5.3 优先级
I1/I2/I3 = **P1**；I4 = **P2**。

### 8.5.4 关键交互
- `collect_status()` 一次性输出全部指标到 tmpfs，返回 0/1；任何单项读取失败只跳过该项，不中断整体。
- 阈值判定复用 N-strikes（B2），过滤瞬时抖动。
- 所有命令依赖自身快速返回；开启的项均为微秒级 proc/nvram 读取。

### 8.5.5 配置/数据字段
| dbus key | 默认 | 说明 |
|---|---|---|
| `cfnotify_collect_load` | `1` | 负载 |
| `cfnotify_collect_mem` | `1` | 内存 |
| `cfnotify_collect_disk` | `0` | 存储（`df` 略重，默认关） |
| `cfnotify_collect_clients` | `0` | 在线设备数 |
| `cfnotify_collect_traffic` | `0` | 接口流量 |
| `cfnotify_mac_watch` | 空 | 关注 MAC 列表 |
| `cfnotify_mac_whitelist` | 空 | 已知 MAC（用于陌生接入告警） |

状态文件 `/tmp/cfnotify.status`（单行 KV，< 1KB）。

### 8.5.6 验收标准
- 四项采集全关时，`check` 不读取 `/proc/*`（mock 断言）。
- 任一采集命令失败（mock 返回非 0），其余指标仍正常输出，插件不崩溃。
- `/tmp/cfnotify.status` 体积 < 1KB，可被模板变量直接引用。

---

## 8.6 安全设计（需求文档 §9 的落地）

| 文档要求 | 本插件实现 |
|---|---|
| Token/密码/Cookie 不写普通日志 | sender 既有脱敏（前 4 后 4）；Webhook URL 记录时裁掉 query 与 path |
| 敏感配置加密存储 | 梅林 dbus 无加密原语；**如实降级**：token 仅存 dbus（不进日志/历史/导出），Web 密码框回显 `****`。不宣称"加密" |
| HTTPS 证书校验可配 | `cfnotify_ch2_insecure=0`，置 1 时 curl 加 `-k`（仅备用渠道） |
| 消息不泄露认证信息 | 模板变量白名单，禁止引用 token 字段 |
| 渠道地址脱敏显示 | Web 列表 URL 只显示主机名，导出时 query 置 `***` |
| 插件 Web 访问控制 | 复用 ASUSGO 软件中心登录态，不另建认证 |
| 禁止高风险操作 | 设计红线：只读采集，绝不执行拦截/重启/断网 |
| 外部请求超时与大小限制 | `curl --connect-timeout 5 --max-time 15 --max-filesize 65536`（G4） |

---

## 8.7 推荐配置（需求文档 §13 YAML 的 dbus 等价）

```sh
# 全局：告警冷却 10 分钟；静默 23:00-07:00（仅压 P3/P4）
dbus set cfnotify_level_min=P2
dbus set cfnotify_dedup_win=600
dbus set cfnotify_quiet_enable=1
dbus set cfnotify_quiet_from1=23:00
dbus set cfnotify_quiet_to1=07:00
dbus set cfnotify_quiet_levels=P3,P4
dbus set cfnotify_hist_lines=200

# 触发：WAN/IP/开机，负载阈值（连续 2 周期）
dbus set cfnotify_trig_wan=1
dbus set cfnotify_trig_ip=1
dbus set cfnotify_trig_boot=1
dbus set cfnotify_thr_enable=1
dbus set cfnotify_thr_load=2.0
dbus set cfnotify_thr_n=2

# 摘要：每日 8 点
dbus set cfnotify_trig_digest=1
dbus set cfnotify_digest_cron='0 8 * * *'
dbus set cfnotify_digest_content=summary

# 渠道：主 cf-notify 常开，P1 双发备用 Webhook
dbus set cfnotify_ch1_enable=1
dbus set cfnotify_ch2_enable=1
dbus set cfnotify_ch2_url='https://example.com/hook'
dbus set cfnotify_route='P1:1,2;P2:1;P3:1;P4:1'
```

> 文档 YAML 中的 `password: ${ROUTER_PASSWORD}`、`protocol: openwrt_luci` 等属"远程多机连接"配置，本机插件不适用，故未转换。

---

## 9. 数据字段总表（新增汇总）

| 前缀 | 字段数 | 用途 |
|------|--------|------|
| 级别/模型 | 3 | `level_min` `level_prefix` `level_map` |
| 触发 + 阈值 | ~18 | `trig_*` `digest_*` `strike_n` `thr_*`（含 §2.5b 六项） |
| 去重抑制 | 6 | `dedup_win` `flap_win/max` `recovery` `escalate_min` `storm_max` |
| 静默 | 8 | `quiet_*` `snooze_until` `maintenance` |
| 渠道 | 8 | `ch1/ch2_*`（含 `ch2_insecure`）`failover` `route` |
| 历史统计 | 5 | `hist_*` `stat_*` |
| 性能 | 5 | `lock_enable` `fail_backoff` `curl_*` `log_maxkb` |
| 本机采集（I） | 7 | `collect_*` `mac_watch` `mac_whitelist` |
| 增强 | 3 | `welcome_msg` `export_path` `tpl_custom` |

合计约 **63 个 dbus 键**（新增键均在 install.sh 写默认值、uninstall.sh 清理）。

**tmpfs 状态文件**（全部 `/tmp/cfnotify.*`，≤ 10KB 总量）：
`.wan_state` `.wan_ip` `.fp` `.strike.*` `.stats` `.failcnt` `.lock` `.last_send` `.snooze`（可选）`.status`（模块 I，< 1KB）

---

## 10. 分期落地路线

| 版本 | 包含模块 | 目标 |
|------|----------|------|
| v1.1 | A + C1/C3/C5 + D1/D2/D3 + F1/F2/F3 + G1/G2/G3 + B2 + I1/I2 | 告警分级、去重、静默、历史、低资源底座 + 本机状态采集骨架 |
| v1.2 | B3/B4 + C2/C4 + D4/D5 + E2/E4 + F4/F5 + H1/H4 + I3/I4 + §2.5a 事件扩展 + §2.5b 阈值 | 多渠道、完整事件/阈值、统计与配置管理、安全落地 |
| v1.3 | E5 + H2/H3/H5/H6 | 模板、分级测试、易用性收尾 |

**原则**：每期都保持 §0.2 的四个不变量；每期都必须通过 §11 的验收矩阵并更新 mock 测试。

---

## 11. 验收测试矩阵（mock 环境扩展）

现有 `tests/mock_router_test.sh`（26 项）为基础，新增以下断言组：

| 组 | 断言 | 对应模块 |
|----|------|----------|
| T-A | 级别门槛、映射、标题前缀 | A |
| T-B | N-strikes、日报、零事件 curl=0 | B/G |
| T-C | 指纹去重、抖动、恢复、风暴限流 | C |
| T-D | 时段静默、跨午夜、snooze、白名单 | D |
| T-E | 分级路由、备用渠道、失败转移 | E |
| T-F | 历史限长、DROP 原因、统计一致性 | F |
| T-G | 并发锁、退避、curl 超时、dbus 调用次数 | G |
| T-H | 配置导出导入、模板、CLI 速查 | H |
| T-I | 采集开关、采集失败降级、status 文件体积、MAC 事件 | I |

**性能验收口径**（统一写进 Release）：
- 单次 `check`（无事件）：耗时 P50 < 200ms / P99 < 1s；curl 调用 0 次；dbus 写 0 次。
- 单次发送（含网络）：仅 1~2 次 curl（按 route），总耗时受 `curl_max_time` 约束。
- 常驻内存：无 daemon，进程随 cron 退出；tmpfs 状态 < 10KB。

---

## 12. 与现有代码的最小改动面

| 文件 | 改动 |
|------|------|
| `cfnotify_sender.sh` | 增加 level 参数、多渠道调度、路由（§5）；保留核心校验逻辑不动 |
| `cfnotify_config.sh` | 增加 `collect_events`/过滤链/历史/锁/统计批量回写；flag 扩展 9/10 |
| `Module_cfnotify.asp` | 新增级别、静默、去重、渠道、历史表格的配置区与按钮 |
| 新增 `cfnotify_filter.sh` | 过滤链（静默/去重/抑制）独立模块，便于 source 复用与单测 |
| 新增 `cfnotify_templates.sh` | 模板（v1.3） |
| 新增 `cfnotify_collect.sh` | 本机状态采集 `collect_status()`（模块 I，v1.1 骨架 / v1.2 完整） |
| `install.sh` / `uninstall.sh` | 增加新文件与约 63 个 dbus 默认键；卸载清理新键与全部 tmpfs 状态文件 |
| `tests/mock_router_test.sh` | 扩展 T-A ~ T-H 断言组 |

**不做的事**（避免偏离定位）：
- 不引入任何二进制依赖或包管理器。
- 不做常驻守护进程、不做 webhook 接收端、不做消息持久化到 JFFS。
- 不把本插件变成通用监控平台；阈值触发只是可选增强，默认关闭。
