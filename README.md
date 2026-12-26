# SwiftFlClash（个人修复版）

本仓库是 [Arispex/FlClash](https://github.com/Arispex/FlClash)（`ios` 分支，即 SwiftFlClash 0.9.7）的个人副本，用于**自行修改并在 GitHub Actions 上编出 unsigned IPA，再由自己的证书重签安装**。

与原版相比，这里只做了两类事：**修好"用第三方证书重签后 VPN 开不起来 / 偶发启动超时"的问题**，以及**加上排查与日常使用需要的小功能**。App 的界面、内核、bundle id、entitlement、签名配置均未改动，产物仍是未签名 IPA（`*-unsigned.ipa`），需要自行重签。

---

## 相对原版仓库修改了哪些内容

### 1. iOS 隧道启动与握手修复（核心）

| 位置 | 问题 | 修改 |
| --- | --- | --- |
| `ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | 回复 `session` 时把可空的 `digest` / `options`（`String?`）塞进 `[String: Any]`，`JSONSerialization.data(withJSONObject:)` 遇到包装过的 Optional 会直接抛出 Objective-C 异常（Swift 的 `try/catch` 接不住），扩展进程当场被杀，App 收到 `nil` 回复后判定"隧道没应答"并把刚建立的 VPN 停掉（日志表现：`vpn:true` → `vpn:false`，`the tunnel did not answer`） | 仅在非 `nil` 时写入 `digest` / `options`，序列化前用 `JSONSerialization.isValidJSONObject` 兜底 |
| `ios/Host/CorePlugin.swift` → `ask()`、`ios/PacketTunnel/PacketTunnelProvider.swift` → `listen()` | `sendProviderMessage` 的回复偶发丢失时，App 无路可退 | 隧道握手成功后把 session 另存到 App Group 的 `session.json`；App 的 `ask("session")` 收到 `nil` 回复时回退读取该文件 |
| `ios/Host/CorePlugin.swift` → `loaded()` | 设备上存在多个 VPN 配置时，可能选中不是本 App 的 `.tunnel` 扩展的管理器 | 优先选取 `providerBundleIdentifier == <本 App bundle id>.tunnel` 的 `NETunnelProviderManager` |
| `ios/Host/CorePlugin.swift` → `start()` | 冷启动后**首次**自动连接偶发卡在 connecting，60 秒后超时（`the tunnel did not start in 60s`），随后自动重试即可成功 | 60 秒超时后先 `stopVPNTunnel()` 并等其回到 disconnected，再自动重试一次 `startVPNTunnel()`；两次都失败才报错 |

### 2. 隧道诊断信息

- App 侧（`CorePlugin`）与隧道侧（`PacketTunnelProvider`）把关键步骤写入 App Group 容器下的 `tunnel-diagnostic.txt`：`app: starting / status / ask / reply / report`、`tunnel: handleAppMessage … / currentSession / engine.state / reply`、`boot: config applied / engine started / settings set / tun started / listening / tunnel up` 等。
- 报错 `the tunnel did not answer`、`the tunnel did not start in 60s`、`the tunnel ended while starting` 会把上述诊断的最后若干行（上限 1500 字符）直接拼进错误文本，导出日志或日志页即可看到卡在哪一步。
- `ios/Shared/Shared.swift` / `System.c`：App Group 候选除了 `containerURL` 之外，补上从进程 entitlement（`SecTaskCopyValueForEntitlement`）读取到的 `application-groups`；`flc_utun_report` 记录 utun 描述符扫描情况；`listen()` 在路径被非 socket 文件占用时会重试。

### 3. 日志页新增"清空日志"

- `lib/views/logs.dart`：日志页右上角菜单在"导出日志"后新增**清空日志**，清空后同时重置选中项与过滤条件（各平台/等级过滤不会残留旧状态）。
- `lib/providers/app.dart` → `Logs.clear()`、`lib/common/fixed.dart` → `FixedList.cleared()`：清空列表并递增 revision，让日志列表、节流刷新等监听方都能收到变化（原 `clear()` 只清空底层列表，不通知监听者）。
- `arb/intl_*.arb` 与 `lib/l10n/l10n*.dart`：新增 `clearLogs` 文案，覆盖 en / zh / es / fr / ja / ko / ru 七种语言（本机没有 Flutter 环境，生成文件为手工同步）。

### 4. 构建与仓库结构

- 去掉 git submodule：`concord`（Rust 内核）与 `plugins/prism_ui` 直接作为普通目录入库，Actions 检出时不再需要 `submodules: true`。
- `.github/workflows/ios.yaml`：`runs-on` 固定为 `macos-latest`；去掉 `concurrency` 分组以便允许并行触发多次构建；自动选取 runner 上最新的 Xcode；版本号仍从 `build.yaml` 的 `env` 读取（Flutter `3.50.3`、Go `1.27.3`）。
- `.github/workflows/build.yaml`：改为仅 `workflow_dispatch` 手动触发，只保留版本 pin 供 `ios.yaml` 读取。
- 移除原仓库里与本分支无关的自动工作流（pages 发布、issue 门禁等），只保留 `ios.yaml` 与 `build.yaml`。

### 5. 文档

- 根目录 `README.md` 改为本文件，用来记录相对原版仓库的修改。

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