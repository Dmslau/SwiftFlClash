# SwiftFlClash（个人修复版）

本仓库是 [Arispex/FlClash](https://github.com/Arispex/FlClash)（`ios` 分支，即 SwiftFlClash 0.9.7）的个人副本，用于**自行修改并在 GitHub Actions 上编出 unsigned IPA，再由自己的证书重签安装**。

**当前上游基线**：[Arispex/FlClash](https://github.com/Arispex/FlClash) `ios` 分支提交 `26ee20c7f4a259a3dc328eac56d2f57044e711c9`（2026-12-27，`fix(ios): let the launch screen follow light and dark mode`）。本 fork 最初的快照来自上游 `059ff8e4`，已依次将上游 `91b787b9`、`26ee20c7` 合并为第二父提交，`git merge-base main upstream/ios` 即当前基线；后续可直接 `git fetch upstream ios && git merge upstream/ios` 继续同步。

与原版相比，这里主要做了两类事：**修好"用第三方证书重签后 VPN 开不起来 / 偶发启动超时"的问题**，以及**新增可开关的 `10.7.0.1` 回环（reflect）功能**。App 的界面、内核、bundle id、entitlement、签名配置均未改动，产物仍是未签名 IPA（`*-unsigned.ipa`），需要自行重签。

---

## 相对原版仓库修改了哪些内容

### 1. iOS 隧道启动与握手修复（核心）

| 位置 | 问题 | 修改 |
| --- | --- | --- |
| `ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | 回复 `session` 时把可空的 `digest` / `options`（`String?`）塞进 `[String: Any]`，`JSONSerialization.data(withJSONObject:)` 遇到包装过的 Optional 会直接抛出 Objective-C 异常（Swift 的 `try/catch` 接不住），扩展进程当场被杀，App 收到 `nil` 回复后判定"隧道没应答"并把刚建立的 VPN 停掉（日志表现：`vpn:true` → `vpn:false`，`the tunnel did not answer`） | 仅在非 `nil` 时写入 `digest` / `options`，序列化前用 `JSONSerialization.isValidJSONObject` 兜底 |
| `ios/Host/CorePlugin.swift` → `ask()`、`ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | `sendProviderMessage` 的回复偶发丢失时，App 无路可退 | 隧道握手成功后把 session 另存到 App Group 的 `session.json`；App 的 `ask("session")` 收到 `nil` 回复时回退读取该文件 |
| `ios/Host/CorePlugin.swift` → `loaded()` | 设备上存在多个 VPN 配置时，可能选中不是本 App 的 `.tunnel` 扩展的管理器 | 优先选取 `providerBundleIdentifier == <本 App bundle id>.tunnel` 的 `NETunnelProviderManager` |
| `ios/Host/CorePlugin.swift` → `start()` / `awaitStart()` / `report()` | 首次启动 VPN 偶发立刻失败（系统报 `VPN会话失败，因为发生了内部错误。`，状态 `connecting → disconnected` 在一次 0.1 秒轮询内就完成了），原逻辑因没看到 `connecting` 而一直等到 60 秒超时才重试，期间界面显示“运行中”但系统 VPN 其实没连上 | ① 最多 3 次尝试，**早失败立即重试**（等约 0.5 秒）：`report()` 状态通知记录本次尝试是否进过 `connecting`、是否回落 `disconnected` 及错误，轮询同时参考该记录，即使状态跳变快于轮询间隔也能立刻发现；`startVPNTunnel()` 同步抛错同样重试；启动后 5 秒仍停在 `disconnected` 也按失败处理；② 配置与上次完全一致时**跳过 `saveToPreferences()`/`loadFromPreferences()`**，启动前留 0.5 秒；③ 每次尝试最多等 60 秒，超时先停掉再重试 |

### 2. iOS 内存信息在开启 VPN 后显示 `--` 的修复

开启 VPN 后内核跑在 PacketTunnel 扩展里，内存信息需要经 `sendProviderMessage("memory")` 向扩展取 `flc_footprint()` / 峰值 / 可用内存；原实现拿到空回复后直接抛 `the tunnel did not answer`，卡片和详情页停在 `--`（日志里每秒钟一条 `updateMemory error: the tunnel did not answer`）。

- `ios/PacketTunnel/PacketTunnelProvider.swift`：内存应答改为普通整数编码（`Int(clamping:)`）；采样定时器把 `footprint` / `peak` / `available` 写入 App Group 的 `home/memory.json`（上游 `d8120355` 将采样间隔调整为 5 秒，首次立即采样）。
- `ios/Shared/Shared.swift`：新增 `savedMemory()` / `writeMemory(_:)`。
- `ios/Host/CorePlugin.swift` → `ask()`：`memory` 与 `session` 一样在 `sendProviderMessage` 无回复（或抛错）时回退读取 App Group 文件，因此即使扩展消息通道不回答也能显示内存。

### 3. 回环地址 `10.7.0.1`（等价 Loon / Surge 的 `[IP Rewrite] 10.7.0.1 = reflect`）

作用：让设备里的 App 访问固定地址 **`10.7.0.1`** 时，像 Loon 的 `include-tun = 10.7.0.1/32` + `[IP Rewrite] 10.7.0.1 = reflect` 那样，由 VPN 把数据包**交换源/目的 IP 后回注本机协议栈**（端口与载荷不变），从而通过 VPN 访问手机本机监听的服务（如 SideStore 刷应用）。

开关：**设置 → 通用 → 启动与后台 →“回环地址 10.7.0.1”**（仅 iOS，默认开启；状态存在 `UserDefaults` 的 `reflectLoopback`，由 `CorePlugin` 的 `reflect` / `setReflect` 读写）。关闭后不添加 `10.7.0.1/32` 路由、不拆分 excludedRoutes、内核也不反射；切换时若 VPN 正在运行，会按现有机制弹出“配置已更改”提示，重启 VPN 后生效。

| 位置 | 修改 |
| --- | --- |
| `concord/crates/tun/src/options.rs`、`crates/tun/src/stack/mod.rs`、`crates/tun/src/runner.rs` | `TunOptions` / `StackOptions` 新增 `reflect: Option<Ipv4Addr>`（默认 `None`），由 `runner` 传入协议栈 |
| `concord/crates/tun/src/stack/driver/dispatch.rs` | `handle_packet()` 入口先调用 `reflect()`：目的 IP 为 reflect 地址的 IPv4 包不进用户态协议栈，而是复制到发送缓冲池、交换源/目的 IP、重算 IP 头校验和（只改地址不碰端口/载荷，TCP/UDP 伪头校验和因对称交换仍然成立），再从 utun 写回设备；本机服务回复时目的地址同样是 `10.7.0.1`，按同一条路径反射回去，请求与应答双向都通，无连接状态 |
| `concord/crates/proto/src/types/live.rs`、`crates/api/src/control/tun.rs`、`crates/engine/src/tun.rs` | `tun.start` 参数（`TunStartParams`）与 `InheritedTun` 新增 `reflect: Option<bool>`；`vpn_options()` 在仅 iOS 且 `reflect` 为真时设置固定地址 `10.7.0.1` |
| `ios/PacketTunnel/PacketTunnelProvider.swift` → `networkSettings()` / `startTun()` | 开关开启时把 `10.7.0.1/32` 加入 IPv4 `includedRoutes`，并把它从 `excludedRoutes` 中包含它的网段里切出来（按 CIDR 拆分该网段其余部分）；原因：FlClash 默认开启 `bypassPrivateRoute`，会把 `10.0.0.0/8` 排除出隧道，而 iOS 的 excluded 优先于 included，不拆的话访问 `10.7.0.1` 根本进不了 VPN。同时把开关值通过 `tun.start` 的 `reflect` 传给内核（Dart 侧路由计算与原有测试不动） |
| `lib/core/ios/tunnel_options.dart`、`lib/providers/ios_tunnel.dart`、`lib/views/config/ios_reflect.dart`、`lib/common/ios_localizations.dart`、`lib/views/config/general.dart` | 隧道选项 JSON 增加 `reflect`；新增 `iosReflectProvider` 与设置页开关 `IosReflectItem`（七种语言文案）；`lib/manager/ios_tunnel_manager.dart` 预读该开关并在选项变化时按现有机制提示重启 VPN |
| `concord/crates/tun/tests/loopback.rs` | 新增单测 `a_packet_to_the_reflector_address_is_turned_round`：校验发往 `10.7.0.1` 的 UDP 包被交换地址反射（校验和仍有效、端口和载荷不变、不交给流处理），以及本机回包同样被反射 |

### 4. 构建与仓库结构

- 去掉 git submodule：`concord`（Rust 内核）与 `plugins/prism_ui` 直接作为普通目录入库，Actions 检出时不再需要 `submodules: true`。
- `.github/workflows/ios.yaml`：`runs-on` 固定为 `macos-latest`；去掉 `concurrency` 分组以便允许并行触发多次构建；自动选取 runner 上最新的 Xcode；版本号仍从 `build.yaml` 的 `env` 读取（Flutter `3.50.3`、Go `1.27.3`）。
- `.github/workflows/build.yaml`：改为仅 `workflow_dispatch` 手动触发，只保留版本 pin 供 `ios.yaml` 读取。
- 移除原仓库里与本分支无关的自动工作流（pages 发布、issue 门禁等），只保留 `ios.yaml` 与 `build.yaml`。

### 5. 文档

- 根目录 `README.md` 改为本文件，用来记录相对原版仓库的修改。
- 删除原仓库的 `.github/README.md`、`.github/README_en.md` 与 `README_zh_CN.md`：GitHub 仓库首页优先展示 `.github/README.md`，不删的话根目录 README 改了也看不到。

---

## 构建

1. 推送到 `main`（`ios.yaml` 监听所有分支的 push，但 `paths-ignore: '**.md'`，只改 Markdown 不会触发构建），或在 Actions 页面手动 **Run workflow** 触发 `ios`。
2. 产物为 Actions artifact：`SwiftFlClash-ios-unsigned-<commit sha>`，内含 `SwiftFlClash-0.9.7-ios-arm64-unsigned.ipa`；另有一个 `SwiftFlClash-ios-symbols-<commit sha>`，内含 Dart 符号表 `SwiftFlClash-0.9.7-ios-arm64-unsigned.symbols`（可用 `flutter symbolize -d <file> -i <trace>` 还原崩溃堆栈）。一次完整构建约 20–25 分钟（需编译 Rust 内核）。
3. 构建完成后用你自己的描述文件/证书重签（步骤见 [.github/ios_signing.md](.github/ios_signing.md)）。

> 提示：GitHub 公开仓库的 `macos-latest` runner 在高峰时会排队。排队超过 30 秒可以取消本次 run 再重新 `workflow_dispatch`，直到状态进入 `in_progress`。

## 上游基线与同步

- 原版仓库：<https://github.com/Arispex/FlClash>（`ios` 分支，即 SwiftFlClash 0.9.7）；上游桌面/安卓版：<https://github.com/concord-net/FlClash>
- **当前上游基线**：`26ee20c7f4a259a3dc328eac56d2f57044e711c9`（2026-12-27，`fix(ios): let the launch screen follow light and dark mode`）。本仓库最初的快照基于上游 `059ff8e4`，此后上游新增的 7 个提交（含 `6d5ce6dc` tab bar、`33998ff2` 体积缩减、`a1294534` 剥离 Tailscale / 合并重复函数、`91b787b9` 内存峰值缓解、`d8120355` 空闲连接省电、`7de22bb7` 编辑器键盘主题、`26ee20c7` 启动页深色模式）已通过 merge commit 合入，同时保留了本文件列出的全部 fork 改动。
- **后续同步步骤**：
  ```bash
  git fetch upstream ios
  git merge upstream/ios
  ```
  `git merge-base main upstream/ios` 即为当前基线提交，可直接用 `git log <基线>..upstream/ios` 查看待同步的上游提交。同步后把本节的基线 commit 更新为新的 `upstream/ios` 即可（同时更新 `.agents/ios-fork.md` 中的记录）。
- **合并冲突面**：通常只有 `.agents/ios-fork.md`、`.github/workflows/ios.yaml`、`ios/Host/CorePlugin.swift`、`ios/PacketTunnel/PacketTunnelProvider.swift`、`ios/Shared/Concord.h`、`lib/core/ios/tunnel.dart`；其余 fork 改动都在独立文件里。
- **子模块已 vendored**：上游的 `concord`（commit `75f4014f`）和 `plugins/prism_ui`（commit `c661c804`）直接提交在本仓库中，无需 `--recursive` 拉子模块。`concord/` 内另有本 fork 的 reflect（`10.7.0.1` 回环）改动；上游新增的 `ios/Core/patches/*.patch` 会在构建时应用到 `concord/` 副本，合并后建议执行 `python3 tool/ios_core_manifest.py <临时目录>` 确认所有 patch 仍可干净应用。
- 本仓库仅用于自行构建与测试，未签署任何证书，也不包含任何授权/破解内容。