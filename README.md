# SwiftFlClash（个人修复版）

本仓库是 [Arispex/FlClash](https://github.com/Arispex/FlClash)（`ios` 分支，即 SwiftFlClash 0.9.7）的个人副本，用于**自行修改并在 GitHub Actions 上编出 unsigned IPA，再由自己的证书重签安装**。

与原版相比，这里主要做了三类事：**修好"用第三方证书重签后 VPN 开不起来 / 偶发启动超时"的问题**、**加上排查与日常使用需要的小功能**，以及**新增固定地址 `10.7.0.1` 的回环（reflect）功能**。App 的界面、内核、bundle id、entitlement、签名配置均未改动，产物仍是未签名 IPA（`*-unsigned.ipa`），需要自行重签。

---

## 相对原版仓库修改了哪些内容

### 1. iOS 隧道启动与握手修复（核心）

| 位置 | 问题 | 修改 |
| --- | --- | --- |
| `ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | 回复 `session` 时把可空的 `digest` / `options`（`String?`）塞进 `[String: Any]`，`JSONSerialization.data(withJSONObject:)` 遇到包装过的 Optional 会直接抛出 Objective-C 异常（Swift 的 `try/catch` 接不住），扩展进程当场被杀，App 收到 `nil` 回复后判定"隧道没应答"并把刚建立的 VPN 停掉（日志表现：`vpn:true` → `vpn:false`，`the tunnel did not answer`） | 仅在非 `nil` 时写入 `digest` / `options`，序列化前用 `JSONSerialization.isValidJSONObject` 兜底 |
| `ios/Host/CorePlugin.swift` → `ask()`、`ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | `sendProviderMessage` 的回复偶发丢失时，App 无路可退 | 隧道握手成功后把 session 另存到 App Group 的 `session.json`；App 的 `ask("session")` 收到 `nil` 回复时回退读取该文件 |
| `ios/Host/CorePlugin.swift` → `loaded()` | 设备上存在多个 VPN 配置时，可能选中不是本 App 的 `.tunnel` 扩展的管理器 | 优先选取 `providerBundleIdentifier == <本 App bundle id>.tunnel` 的 `NETunnelProviderManager` |
| `ios/Host/CorePlugin.swift` → `start()` / `awaitStart()` / `report()` | 冷启动后**首次**启动 VPN 偶发立刻失败（系统报 `VPN会话失败，因为发生了内部错误。`，状态 `connecting → disconnected` 在一次 0.1 秒轮询内就完成了），原逻辑因没看到 `connecting` 而一直等到 60 秒超时才重试，期间界面显示“运行中”但系统 VPN 其实没连上；另外每次启动都 `saveToPreferences()` 后立刻 `startVPNTunnel()` 也容易触发该错误 | ① 重试改为最多 3 次，**早失败立即重试**（等约 0.5 秒）：从状态通知 `report()` 里记录本次尝试是否进过 `connecting`、是否回落 `disconnected` 及断开错误，轮询同时参考该记录，即使 `connecting → disconnected` 快于轮询间隔也能立刻发现；调用 `startVPNTunnel()` 同步抛错同样重试；启动后 5 秒仍停在 `disconnected` 也按失败处理；② 配置与上次完全一致时**跳过 `saveToPreferences()`/`loadFromPreferences()`**，并在启动前留 0.5 秒；③ 保留“60 秒没有新进展”超时（隧道还在写启动阶段就继续等，无进展才停掉重试）与每次尝试的耗时/报错记录（`app: start attempt N failed/refused/timed out`、`app: retrying the start (N of 3)`） |

### 2. 隧道诊断信息

- App 侧（`CorePlugin`）与隧道侧（`PacketTunnelProvider`）把关键步骤写入 App Group 容器下的 `tunnel-diagnostic.txt`：`app: starting / status / ask / reply / report`、`tunnel: handleAppMessage … / currentSession / engine.state / reply`、`boot: config applied / engine started / settings set / tun started / listening / tunnel up` 等。
- 报错 `the tunnel did not answer`、`the tunnel did not start in 60s`、`the tunnel ended while starting` 会把上述诊断的最后若干行（上限 1500 字符）直接拼进错误文本，导出日志或日志页即可看到卡在哪一步。
- 每次启动（无论成功还是重试后成功）都会把本次启动的时间线写进 App 日志：`[APP] tunnel start: app: status 2 | app: start attempt 1 timed out | app: retrying the start | tunnel: startTunnel | tunnel: boot: core opened | …`，不用再单独取 App Group 文件。
- `ios/Shared/Shared.swift` / `System.c`：App Group 候选除了 `containerURL` 之外，补上从进程 entitlement（`SecTaskCopyValueForEntitlement`）读取到的 `application-groups`；`flc_utun_report` 记录 utun 描述符扫描情况；`listen()` 在路径被非 socket 文件占用时会重试。

### 3. 日志页新增"清空日志"

- `lib/views/logs.dart`：日志页右上角菜单在"导出日志"后新增**清空日志**，清空后同时重置选中项与过滤条件（各平台/等级过滤不会残留旧状态）。
- `lib/providers/app.dart` → `Logs.clear()`、`lib/common/fixed.dart` → `FixedList.cleared()`：清空列表并递增 revision，让日志列表、节流刷新等监听方都能收到变化（原 `clear()` 只清空底层列表，不通知监听者）。
- `arb/intl_*.arb` 与 `lib/l10n/l10n*.dart`：新增 `clearLogs` 文案，覆盖 en / zh / es / fr / ja / ko / ru 七种语言（本机没有 Flutter 环境，生成文件为手工同步）。

### 4. 回环地址 `10.7.0.1`（等价 Loon / Surge 的 `[IP Rewrite] 10.7.0.1 = reflect`）

作用：让设备里的 App 访问固定地址 **`10.7.0.1`** 时，像 Loon 的 `include-tun = 10.7.0.1/32` + `[IP Rewrite] 10.7.0.1 = reflect` 那样，由 VPN 把数据包**交换源/目的 IP 后回注本机协议栈**（端口与载荷不变），从而通过 VPN 访问手机本机监听的服务（如 SideStore 刷应用）。

| 位置 | 修改 |
| --- | --- |
| `concord/crates/tun/src/options.rs`、`crates/tun/src/stack/mod.rs`、`crates/tun/src/runner.rs` | `TunOptions` / `StackOptions` 新增 `reflect: Option<Ipv4Addr>`（默认 `None`），由 `runner` 传入协议栈 |
| `concord/crates/tun/src/stack/driver/dispatch.rs` | `handle_packet()` 入口先调用 `reflect()`：目的 IP 为 reflect 地址的 IPv4 包不进用户态协议栈，而是复制到发送缓冲池、交换源/目的 IP、重算 IP 头校验和（只改地址不碰端口/载荷，TCP/UDP 伪头校验和因对称交换仍然成立），再从 utun 写回设备；本机服务回复时目的地址同样是 `10.7.0.1`，按同一条路径反射回去，请求与应答双向都通，无连接状态 |
| `concord/crates/engine/src/tun.rs` → `vpn_options()` | 仅 iOS（`cfg!(target_os = "ios")`）自动启用，地址固定 `10.7.0.1`，无需配置、无界面开关 |
| `ios/PacketTunnel/PacketTunnelProvider.swift` → `networkSettings()` | 把 `10.7.0.1/32` 加入 IPv4 `includedRoutes`，并把它从 `excludedRoutes` 中包含它的网段里切出来（按 CIDR 拆分该网段的其余部分）。原因：FlClash 默认开启 `bypassPrivateRoute`，会把 `10.0.0.0/8` 排除出隧道，而 iOS 的 excluded 优先于 included，不拆的话访问 `10.7.0.1` 根本进不了 VPN（Dart 侧路由计算与测试不动） |
| `concord/crates/tun/tests/loopback.rs` | 新增单测 `a_packet_to_the_reflector_address_is_turned_round`：校验发往 `10.7.0.1` 的 UDP 包被交换地址反射（校验和仍有效、端口和载荷不变、不交给流处理），以及本机回包同样被反射 |

### 5. 构建与仓库结构

- 去掉 git submodule：`concord`（Rust 内核）与 `plugins/prism_ui` 直接作为普通目录入库，Actions 检出时不再需要 `submodules: true`。
- `.github/workflows/ios.yaml`：`runs-on` 固定为 `macos-latest`；去掉 `concurrency` 分组以便允许并行触发多次构建；自动选取 runner 上最新的 Xcode；版本号仍从 `build.yaml` 的 `env` 读取（Flutter `3.50.3`、Go `1.27.3`）。
- `.github/workflows/build.yaml`：改为仅 `workflow_dispatch` 手动触发，只保留版本 pin 供 `ios.yaml` 读取。
- 移除原仓库里与本分支无关的自动工作流（pages 发布、issue 门禁等），只保留 `ios.yaml` 与 `build.yaml`。

### 6. 文档

- 根目录 `README.md` 改为本文件，用来记录相对原版仓库的修改。
- 删除原仓库的 `.github/README.md`、`.github/README_en.md` 与 `README_zh_CN.md`：GitHub 仓库首页优先展示 `.github/README.md`，不删的话根目录 README 改了也看不到。

---

## 构建

1. 推送到 `main`（`ios.yaml` 监听所有分支的 push，但 `paths-ignore: '**.md'`，只改 Markdown 不会触发构建），或在 Actions 页面手动 **Run workflow** 触发 `ios`。
2. 产物为 Actions artifact：`SwiftFlClash-ios-unsigned-<commit sha>`，内含 `SwiftFlClash-0.9.7-ios-arm64-unsigned.ipa`。一次完整构建约 20–25 分钟（需编译 Rust 内核）。
3. 构建完成后用你自己的描述文件/证书重签（步骤见 [.github/ios_signing.md](.github/ios_signing.md)）。

> 提示：GitHub 公开仓库的 `macos-latest` runner 在高峰时会排队。排队超过 30 秒可以取消本次 run 再重新 `workflow_dispatch`，直到状态进入 `in_progress`。

## 与原版的关系

- 原版仓库：<https://github.com/Arispex/FlClash>（`ios` 分支）
- 上游桌面/安卓版：<https://github.com/concord-net/FlClash>
- 同步上游时，以原版 `ios` 分支为基准，把本文件列出的修改重新应用一遍即可（主要集中在上面列出的几个文件，冲突面很小）。
- 本仓库仅用于自行构建与测试，未签署任何证书，也不包含任何授权/破解内容。