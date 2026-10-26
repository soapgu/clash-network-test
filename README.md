# clash-network-test

诊断 Clash 配置中的多 IP 域名入口，并在确认后将节点锁定到稳定 IP。

项目提供两套完全独立的工具：

- <img src="https://upload.wikimedia.org/wikipedia/commons/d/d7/Android_robot.svg" alt="Android 机器人 Logo" width="20"> **Android / Clash for Android（CFA）**：使用 `cfa-entry-ip.sh` 读取手机导出的 YAML，在电脑上生成锁定 IP 的新 YAML；
- <img src="https://upload.wikimedia.org/wikipedia/commons/8/8a/Apple_Logo.svg" alt="Apple Logo" width="18"> **macOS / Clash Verge Rev**：使用 `clash-entry-ip.sh` 直接诊断和修改 Mac 上的当前订阅。

> 请先确认自己的平台和客户端，再选择对应脚本。两个脚本的输入和应用方式不同，不能混用。

---

<img src="https://upload.wikimedia.org/wikipedia/commons/d/d7/Android_robot.svg" alt="Android 机器人 Logo" width="72">

## Android — Clash for Android（CFA）

> **适用平台：Android 手机。** 脚本在电脑上处理手机 CFA 导出的配置，不会连接或修改手机，也不要对它使用 macOS 的 `clash-entry-ip.sh`。

### 使用手机导出的 YAML 生成锁定版 YAML

先在手机 CFA 中导出当前配置，将导出的 YAML 传到电脑。`.yaml`、`.yml`、
`.yaml.txt` 和 `.yml.txt` 都可以直接作为输入。文件路径包含中文或空格时必须加引号：

```bash
./cfa-entry-ip.sh diagnose "/路径/手机 导出的配置.yaml.txt"
```

脚本会容错识别 CFA 常见的行内及块状节点，不要求导出文件能通过严格 YAML
解析。诊断方法与 Clash Verge 版本相同：排除官网、剩余流量、套餐时间等展示
节点，发现唯一真实入口域名的候选 IPv4，并抽样节点端口进行多轮 TCP 测试。

以下配置会在诊断阶段说明原因并跳过，不会进入可应用状态：

- 已经直接使用固定 IP；
- 使用多个 IP、多个真实入口域名，或域名和 IP 混合；
- 唯一入口域名只解析到一个 IPv4；
- 入口仅支持 IPv6 或没有有效 IPv4。

查看报告后，应用一个通过全部测试的 IP：

```bash
./cfa-entry-ip.sh apply 198.51.100.20
```

脚本不会修改 CFA 导出的源文件，而是在项目的 `outputs/` 目录生成：

```text
原文件名-locked-198.51.100.20-生成时间.yaml
```

生成时只替换 `proxies` 区域内目标入口的 `server`，节点端口、密码、协议参数、
代理组和规则均保持不变。完成后把这个新 YAML 传回手机，并手动导入 CFA。

查看最近诊断和生成状态：

```bash
./cfa-entry-ip.sh status
```

`status` 只能确认电脑上的报告、源文件和输出文件状态，无法判断手机 CFA 是否
已经导入或启用。CFA 脚本不需要 `rollback`，因为源文件从未被修改；需要回退
时，重新导入原始配置即可。

锁定版是本地配置副本，不会自动跟随远程订阅更新。订阅更新后需要重新执行：
手机导出、电脑诊断、生成锁定 YAML、传回手机并导入。

导出文件和 `outputs/` 中包含节点密码等敏感信息，不要上传到公开位置，也不要
提交到 Git 仓库。`outputs/`、检测报告和状态文件均已加入 `.gitignore`。

可通过独立的 `CFA_ENTRY_*` 环境变量调整测试参数，例如：

```bash
CFA_ENTRY_TEST_ROUNDS=2 CFA_ENTRY_SAMPLE_PORTS=2 \
  ./cfa-entry-ip.sh diagnose "/路径/配置.yaml"
```

---

<img src="https://upload.wikimedia.org/wikipedia/commons/8/8a/Apple_Logo.svg" alt="Apple Logo" width="64">

## macOS — Clash Verge Rev

> **适用平台：macOS。** 脚本直接操作 Mac 上 Clash Verge Rev 的当前订阅，不适用于 Android 手机导出的 YAML。

深入了解：[clash-entry-ip.sh 工作原理](CLASH_ENTRY_IP.md)。

### 自动诊断与锁定

先在 Clash Verge中选择需要诊断的订阅，再执行：

```bash
./clash-entry-ip.sh diagnose
```

脚本会从 `profiles.yaml.current` 定位当前订阅，自动识别真实代理节点使用的
入口域名，再查询系统 DNS、Mihomo 本地 DNS、当前订阅及运行配置中的 UDP/TCP DNS、
各个 HTTPS DNS（DoH）上游和权威 DNS。订阅与运行配置中的相同上游只查询一次，
不同上游分别查询，合并去重后统一诊断。终端按三行展示来源：订阅中哪个编号的 DNS
返回过此 IP、Clash 本地 DNS 是否返回过、其他查询来源的种类与数量；不再堆叠完整
域名。DNS 编号对照只显示简短地址，完整应答域名/IP、端口和原始标签保留在报告中。
每个 IP 只标记本轮查询实际返回它的对象；本地 DNS 的具体命中上游未知，
不会因配置里有某个 DoH 就将本地结果归因给它。配置关系另列清单，同一上游地址在
订阅和运行配置中重复时合并显示。报告同时保留原始来源标签、中文说明和配置清单，
方便选择与排查。查询失败会提示并
继续使用其他来源；报告不会输出 DoH URL 的私有路径。它最多抽取12个
代表端口；如果存在 `9051` 会强制纳入。每个候选 IP和端口测试5次，只有
全部成功的 IP才允许应用。检测结束会打印推荐 IP、可用备选和不可用 IP。

以下情况会说明原因并跳过，不修改任何配置：

- 订阅已经直接使用一个固定 IP；
- 订阅使用多个 IP、域名和 IP混合，或包含多个真实入口域名；
- 入口仅支持 IPv6或没有有效 IPv4。

官网、剩余流量、套餐时间等明显的信息展示节点不会参与入口判断。

查看报告后，明确应用一个合格 IP：

```bash
./clash-entry-ip.sh apply 198.51.100.20
```

Mihomo TCP 控制接口默认使用 `set-your-secret` 作为 Bearer 密钥，无需额外配置。
如果已在 Clash Verge Rev 中更换密钥，可通过
`CLASH_ENTRY_CONTROLLER_SECRET=新密钥 ./clash-entry-ip.sh status` 指定。
控制接口返回 401/403 时，`status` 会显示认证失败；`apply` 会在修改配置前
报错退出。建议先用 `status` 确认控制接口可用，再执行 `apply`。

应用操作会：

1. 备份当前订阅的脚本覆写及当前运行配置；
2. 只在当前订阅的脚本覆写中把自动识别的入口域名固定为指定 IP；
3. 通过 Mihomo控制接口立即重新加载配置；
4. 通过本地代理发起请求，确认重载后的代理可用；
5. 任一步骤失败时恢复备份。

查看状态、恢复订阅原始入口或撤销最近一次变更：

```bash
./clash-entry-ip.sh status
./clash-entry-ip.sh reset
./clash-entry-ip.sh rollback
```

`reset` 会移除本工具写入当前订阅的入口锁定，并把当前运行配置中的锁定 IP
恢复为订阅原始域名。它不会用旧快照覆盖整个配置，因此锁定期间的订阅更新会
保留。当前订阅未被本工具锁定时，`reset` 会提示无需恢复并安全退出。

`rollback` 用于撤销最近一次成功变更，包括 `apply` 或 `reset`；因此在执行
`reset` 后仍可通过 `rollback` 回到恢复前的锁定状态。

### 半自动健康监测与切换

锁定入口后，可以先手工执行一次快速健康检查：

```bash
./clash-entry-ip.sh health
```

检查会强制绕过所有代理，并行访问百度、淘宝和腾讯。至少两个站点返回
`200`～`499` 才认为互联网可达；只有一个站点可达时记为
`internet_uncertain`，全部失败时记为 `internet_down`。这两种情况下都不会
评价入口 IP，也不会增加失败次数。

互联网可达时，脚本会检测当前锁定 IP 的代表端口。连续失败 3 次后才执行完整
诊断并推荐不同于当前入口的合格 IP。手工确认切换：

```bash
./clash-entry-ip.sh switch
```

`switch` 会再次确认互联网可达、重新严格诊断，并在终端显示推荐 IP。只有输入
确认后才会复用 `apply` 的备份、重载、代理验证和失败回滚流程。如果当前 IP
已经是唯一合格候选，脚本会说明无需切换并正常退出。

安装、查看或卸载当前用户的 macOS 后台监测：

> **实验性功能：** 以下 `monitor` 命令目前通过 macOS LaunchAgent 实现，
> 主要用于验证持续健康检查、状态记录和通知流程。后续规划开发专门服务来承接
> 后台监测与通知能力，不保证当前实验性实现的接口和状态文件格式长期兼容。

```bash
./clash-entry-ip.sh monitor install
./clash-entry-ip.sh monitor status
./clash-entry-ip.sh monitor uninstall
```

后台任务使用 macOS LaunchAgent，默认每 60 秒运行一次短检查，不常驻 Shell
循环。入口连续失败达到阈值后通过系统通知给出建议，但不会自动切换 IP。
`uninstall` 只停止监测并移除 LaunchAgent，保留历史状态、日志和当前入口锁定；
解除锁定仍使用 `reset`。

默认参数可通过环境变量调整：

```bash
CLASH_ENTRY_CONNECTIVITY_URLS="https://www.baidu.com/ https://www.taobao.com/ https://www.qq.com/favicon.ico" \
CLASH_ENTRY_CONNECTIVITY_TIMEOUT=5 \
CLASH_ENTRY_MONITOR_INTERVAL=60 \
CLASH_ENTRY_FAIL_THRESHOLD=3 \
  ./clash-entry-ip.sh monitor install
```

监测状态保存在 `.state/monitor-state.tsv`，标准输出和错误日志分别写入
`.state/monitor.log` 与 `.state/monitor-error.log`。

检测报告保存在 `reports/`，运行状态保存在 `.state/`。两者均已加入
`.gitignore`。报告记录订阅 UID、原始文件指纹、域名及测试端口，默认30分钟
内有效。切换或更新订阅后旧报告不能用于应用。

可通过环境变量缩短测试，用于开发验证：

```bash
CLASH_ENTRY_TEST_ROUNDS=2 CLASH_ENTRY_SAMPLE_PORTS=2 \
  ./clash-entry-ip.sh diagnose
```

## 单入口持续观察

`check-proxy-port.sh` 用于持续检测单个 TCP入口，不会修改 Clash配置。

指定需要观察的目标：

```bash
./check-proxy-port.sh 198.51.100.20
```

指定 IP、端口和检测间隔（秒）：

```bash
./check-proxy-port.sh 198.51.100.20 9051 1
```

按 `Ctrl+C` 停止检测。

## 图标来源

- Android 机器人图标来自 [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Android_robot.svg)，作者为 Google Inc.，按 CC BY 3.0 使用；
- Apple Logo 来自 [Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Apple_Logo.svg)，仅用于标识适用平台。
