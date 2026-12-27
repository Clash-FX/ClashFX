## ClashFX 1.1.12.3 (Lab)

### 中文

- 新增连接数告警：同时打开的连接持续超过上限（默认 500，可改可关）时发一次通知，写明是哪个程序、连到哪里、各有多少条。同一程序 10 分钟内不重复提醒。
- 通知和连接面板新增“断开这个程序的连接”，只断开选中的程序，断开前显示数量。默认只提醒，不会自动断开或限速。
- 连接的一端已经关闭、另一端迟迟不关时，如果 60 秒内两个方向都没有数据，内核现在会主动断开，避免代理节点上长期堆积无用会话。两端都还开着的连接不受影响。

本版本为实验性 Lab。告警的实际通知、增强模式下的程序识别尚未做实机验证。上述内核改动能否减少服务商统计到的会话数，也尚未验证。

### English

- Added a connection alert: when open connections stay above a limit (500 by default, adjustable or off), a notification names the program, where it connects and how many. It does not repeat for the same program within 10 minutes.
- The notification and the connections panel can disconnect one program's connections, showing the count first. Nothing is disconnected or throttled automatically.
- When one end of a connection has closed and the other has not, the core now drops it after 60 seconds without data in either direction, so unused sessions do not pile up on the proxy node. Connections with both ends open are unaffected.

This is an experimental Lab build. The real notification and program identification in enhanced mode have not been verified on a device, nor has the effect on a provider's session count.

---

## ClashFX 1.1.12.2 (Lab)

### 中文

- 内置 Mihomo 升级到 v1.19.34，支持 OpenVPN 出站配置。
- 修复在代理组子菜单点击「重测失败节点」时菜单自动关闭的问题。重测结果会直接更新在当前菜单中。

最低系统要求为 macOS 10.15，Apple Silicon 为 macOS 11。此次隔离验证在 Apple Silicon 上进行。

### English

- Updated bundled Mihomo to v1.19.34, adding support for OpenVPN outbounds.
- Fixed Retry failed nodes so the open proxy group submenu stays visible and shows updated results.

The minimum system version is macOS 10.15 on Intel and macOS 11 on Apple Silicon. Isolated validation was performed on Apple Silicon.

---

## ClashFX 1.1.12.1 (Lab)

### 中文

- 新增"帮助 → DNS 诊断…"：可以向内核自己的 DNS 查询任意域名（例如代理节点的服务器地址），查看返回的状态和地址，并一键清除 DNS 缓存或 Fake-IP 缓存，无需重启。空答案会给出明确提示。
- 新增设置"用公共 DNS 解析代理节点域名"（默认关闭）。部分订阅把节点域名的解析交给自己的 DNS，当该 DNS 间歇返回空答案时，所有节点会同时连不上。开启后改用 223.5.5.5 和 119.29.29.29 解析节点域名；如果订阅自己设置了解析器，替换前会先询问，确认只对该订阅的该设置有效，订阅改动后会重新询问。
- 新增设置"自动检查代理节点 DNS"（默认关闭）。开启后每 2 分钟测试一次所选节点，若连续两次判定为节点域名无法解析，会自动清除 DNS 缓存并重载配置（最多每 30 分钟一次）。网络中断或节点本身失效不会触发。
- 配置校验失败时，日志现在会记录校验器的输出（已遮盖 URL 和凭据，并缩短家目录路径），便于排查。

已知问题：切换订阅时偶发的"重载配置文件失败（exit code 1）"原因尚未查明，本版本只增加了排查用的日志，没有修复。

本版本为实验性 Lab。以上改动通过了单元测试和 CI 构建，DNS 诊断窗口、两个设置开关、确认弹窗和自动检查的实际运行表现尚未做实机验证。

### English

- New Help → DNS Diagnostics…: ask the core's own DNS about any host name (for example a proxy node's server), see the status and addresses it returns, and clear the DNS cache or the Fake-IP cache in one click, without restarting. An empty answer is called out explicitly.
- New setting "Resolve Proxy Node Host Names with Public DNS" (off by default). Some subscriptions leave node host-name resolution to their own DNS, and when that DNS intermittently returns empty answers every node stops connecting at once. When enabled, node host names are resolved through 223.5.5.5 and 119.29.29.29. If a subscription sets its own resolver you are asked before it is replaced; the confirmation applies only to that subscription's value and is asked again if the subscription changes it.
- New setting "Auto-check Proxy Node DNS" (off by default). When enabled, the selected nodes are tested every 2 minutes; if node host names fail to resolve on two consecutive checks, the DNS cache is cleared and the configuration reloaded (at most once every 30 minutes). A network outage or a dead node does not trigger it.
- When configuration validation fails, the log now records the validator's output (URLs and credentials redacted, home directory shortened) to make failures diagnosable.

Known issue: the occasional "Failed to reload configuration (exit code 1)" when switching subscriptions is not yet root-caused. This build only adds the log needed to diagnose it and does not fix it.

Experimental Lab release. These changes pass unit tests and the CI build. The DNS Diagnostics window, the two settings, the confirmation prompt and the auto-check's behaviour in a live session have not been verified on a real machine.

---

## ClashFX 1.1.11.24 (Lab)

### 中文

- 缩短关闭增强模式时的等待：增强模式核心现在以当前登录用户的身份创建 HTTP、SOCKS、混合和 redir 代理端口，关闭后残留的连接不再阻止 ClashFX 立即重新绑定这些端口。无法以该身份创建时（例如旧版核心刚留下的连接仍在），仍按原方式创建并等待。更新后需要重新授权安装 Helper 和增强模式核心。
- 开启局域网连接时，本机同一用户的其他程序可以占用这些端口的 127.0.0.1 地址，行为与系统代理模式一致。
- 最低系统要求提高到 macOS 10.15（Apple Silicon 仍为 macOS 11）。用于构建核心的 Go 工具链官方并不支持 macOS 10.14，因此不再声明支持。macOS 10.14 用户请继续使用 1.1.11.23 或更早版本。

本版本为实验性 Lab。以上改动通过了托管环境的自动化测试，尚未做实机验证；macOS 10.15 和 Intel 实机运行尚未验证。

### English

- Shorter waits when turning off Enhanced Mode: the Enhanced Mode core now creates the HTTP, SOCKS, mixed and redir proxy ports as the logged-in user, so leftover connections no longer stop ClashFX from rebinding them right away. When a port cannot be created that way (for example while an older core's connections remain), it is created and waited for as before. After updating you need to approve the helper and the Enhanced Mode core again.
- With Allow LAN on, another program run by the same user can take 127.0.0.1 on those ports, as is already the case in system proxy mode.
- The minimum system version is now macOS 10.15 (still macOS 11 on Apple Silicon). The Go toolchain that builds the core does not officially support macOS 10.14, so support is no longer claimed. macOS 10.14 users should stay on 1.1.11.23 or earlier.

Experimental Lab release. These changes pass automated tests on hosted runners and have not been verified on a real machine; macOS 10.15 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.23 (Lab)

### 中文

- 开启、恢复、关闭增强模式和重载配置时，状态栏菜单顶部和图标悬停提示会显示当前进度；等待代理端口释放时会显示具体端口号。
- 手动关闭增强模式后，一旦增强模式核心已停止就立即记住"已关闭"。此时即使退出或重启 ClashFX，下次也不会自动重新开启增强模式。
- 配置引用了不存在的节点、代理组、子规则或规则集时，错误提示现在指出是第几个代理组或规则（从 0 开始），不显示节点名称等配置内容。

本版本为实验性 Lab。最低系统要求为 macOS 10.14（Apple Silicon 为 macOS 11）。以上改动通过了自动化测试，菜单进度显示和增强模式开关尚未做实机验证；macOS 10.14 和 Intel 实机运行仍未验证。

### English

- While Enhanced Mode is starting, restoring or stopping, and while the configuration reloads, the top of the status menu and the icon tooltip now show the current step, including the port numbers while waiting for proxy ports to be released.
- When you turn Enhanced Mode off, it is remembered as off as soon as the Enhanced Mode core has stopped. Quitting or restarting ClashFX at that point no longer turns Enhanced Mode back on at the next launch.
- When a configuration references a missing proxy, proxy group, sub-rule or rule set, the error now gives the index of the proxy group or rule (starting at 0) without showing node names or other configuration content.

Experimental Lab release. The minimum macOS version is 10.14 (11 on Apple Silicon). These changes pass automated tests; the menu progress display and Enhanced Mode toggling have not been verified on a real machine, and macOS 10.14 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.22 (Lab)

### 中文

- 修复启动或切换订阅时报错"global HTTP listener on port 7890 is not ready"，而端口并未被其他程序占用的问题。当同一个端口需要从一种监听类型换到另一种（例如启动配置的 mixed-port 换成订阅里的 port 或 socks-port）时，ClashFX 现在会先释放旧监听，再创建新监听。
- 非增强模式下切换节点后，关闭现有连接改在后台执行，不再占用主线程。这可能减轻切换节点时的菜单卡顿；卡顿是否因此消除尚未得到实机确认。

本版本为实验性 Lab。最低系统要求为 macOS 10.14（Apple Silicon 为 macOS 11）。以上两项通过了自动化测试，尚未做实机验证；macOS 10.14 和 Intel 实机运行仍未验证。

### English

- Fix the "global HTTP listener on port 7890 is not ready" error on startup or profile switching when no other program holds the port. When a port moves from one listener type to another (for example from the startup mixed-port to a profile's port or socks-port), ClashFX now releases the old listener before creating the new one.
- Outside Enhanced Mode, closing existing connections after a node switch now runs in the background instead of on the main thread. This may reduce menu stalls when switching nodes; that has not been confirmed on real hardware.

Experimental Lab release. The minimum macOS version is 10.14 (11 on Apple Silicon). Both changes pass automated tests but have not been verified on a real machine; macOS 10.14 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.21 (Lab)

### 中文

- 修复关闭增强模式时偶发的"Proxy port handoff timed out"错误。增强模式的核心退出后，系统可能因残留的 TCP 连接（最长约 60 秒）暂时不允许 ClashFX 重新绑定代理端口。代理连接较多时，原来的 45 秒等待不够。现在端口等待总上限延长到 75 秒。

本版本为实验性 Lab。最低系统要求为 macOS 10.14（Apple Silicon 为 macOS 11）。代理连接繁忙时关闭增强模式的实机验证、macOS 10.14 和 Intel 实机运行仍未验证。

### English

- Fix the occasional "Proxy port handoff timed out" error when turning off Enhanced Mode. After the Enhanced Mode core exits, macOS can keep leftover TCP connections (up to about 60 seconds) that stop ClashFX from rebinding the proxy ports. With many proxy connections open, the previous 45-second wait was too short. The shared port wait limit is now 75 seconds.

Experimental Lab release. The minimum macOS version is 10.14 (11 on Apple Silicon). Turning Enhanced Mode off while proxy connections are busy, macOS 10.14 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.20 (Lab)

### 中文

- 修复开启 Claude 代理锁时切换订阅失败（"重载配置文件失败：The locked proxy has cyclic or unresolved dialer dependencies"）。当锁定节点的前置拨号组在所选订阅中不存在时，ClashFX 会忽略该拨号设置并继续应用锁定：优先经订阅的兜底（MATCH）组连接节点服务器，没有则直连；Claude 流量的出口仍是锁定节点。循环或有歧义的依赖仍会被拒绝，并给出具体原因。

本版本为实验性 Lab。最低系统要求为 macOS 10.14（Apple Silicon 为 macOS 11）。macOS 10.14 和 Intel 实机运行仍未验证。

### English

- Fix subscription switching failing while Claude Proxy Lock is on ("Reload configuration failed: The locked proxy has cyclic or unresolved dialer dependencies"). When the locked node's dialer group does not exist in the selected profile, ClashFX now ignores that dialer and still applies the lock: the node's server is reached through the profile's MATCH group when one is available, otherwise directly, and Claude traffic still exits on the locked node. Cyclic or ambiguous dependencies are still rejected, with a specific reason.

Experimental Lab release. The minimum macOS version is 10.14 (11 on Apple Silicon). macOS 10.14 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.19 (Lab)

### 中文

- 修复关闭增强模式或启动本地核心时的代理端口冲突。ClashFX 会等待启动配置和所选配置实际使用的代理端口可重新绑定，每次交接的端口等待总上限为 45 秒。macOS 仍保留旧核心的 TCP 连接（TIME_WAIT）时，等待可能持续约 30 秒。
- 端口等待超时后可重试。交接失效时会取消等待，本地模式会在核心确认完整配置已生效后就绪。

本版本为实验性 Lab。已在 Apple Silicon 真机验证增强模式的开启、关闭和重新开启。最低系统要求为 macOS 10.14（Apple Silicon 为 macOS 11）。macOS 10.14 和 Intel 实机运行仍未验证。

### English

- Fix proxy port conflicts when turning off Enhanced Mode or starting the local core. ClashFX waits for the proxy ports used by the startup and selected configurations to become bindable, with a shared 45-second limit per attempt. When macOS keeps old TCP connections in TIME_WAIT, the wait can take around 30 seconds.
- A port timeout leaves the operation retryable. ClashFX cancels stale handoffs and marks Local ready after the core confirms the full configuration.

Experimental Lab release. Turning Enhanced Mode on, off, and back on passed on Apple Silicon hardware. The minimum macOS version is 10.14 (11 on Apple Silicon). macOS 10.14 and Intel runtime testing remain unverified.

---

## ClashFX 1.1.11.18 (Lab)

### 中文

- 修复退出时「恢复 DNS」与「恢复系统代理」同时写入系统网络偏好、互相抢锁，导致退出清理失败（`Preferences update currently in progress`）的问题：Helper 现在让所有系统网络偏好写入依次执行，并在锁被外部程序短暂占用时有限次退避重试。需要更新并重新安装 Helper 才生效。
- 退出清理未能完成时，不再弹出可能被其他窗口遮住的提示框而看起来像卡死：现在会把 ClashFX 切到前台，并提供「重试」「仍然退出」「保持 ClashFX 运行」三个选项。选择「仍然退出」后，ClashFX 会在下次启动时继续恢复 DNS 和代理设置。

本版本为实验性 Lab。已完成针对锁重试逻辑和退出选项的单元测试；退出时抢锁的真机复现、macOS 10.14 与 Intel 实机运行仍未验证。

### English

- Fix quit-time cleanup failing with "Preferences update currently in progress": restoring DNS and restoring the system proxy both write system network preferences at the same time and raced for the lock. The helper now runs these writes one at a time and retries for a bounded time when an outside program briefly holds the lock. The helper must be updated and reinstalled for this to take effect.
- When quit-time cleanup cannot complete, ClashFX no longer shows a dialog that may be hidden behind other windows and looks like a hang. It now comes to the front and offers Retry, Quit Anyway, or Keep ClashFX Open. After Quit Anyway, ClashFX continues restoring DNS and proxy settings on the next launch.

Experimental Lab release. Unit tests cover the lock-retry logic and the quit choices; reproducing the quit-time lock race on real hardware, macOS 10.14 and Intel hardware are still unverified.

---

## ClashFX 1.1.11.17 (Lab)

### 中文

- 修复重启后自动恢复增强模式时的连锁失败：系统 DNS 缓存刷新超时不再导致增强模式整体回滚。DNS 已写入并通过校验后，缓存刷新改为尽力而为，失败只记录日志；Helper 刷新命令的超时也从 2 秒放宽到 5 秒。
- 修复回退到内置核心时被刚退出的外部核心留下的 TCP 连接挡住、无法重新绑定代理端口（EADDRINUSE）的问题：恢复内置核心前先等待端口可绑定，超时则保留可重试状态，不会停止或改动其他进程和端口。
- 修复增强模式自动恢复在内置核心已停止时只重复报「重启内置核心失败」、从不尝试恢复的问题：现在每次重试都会先等待端口释放，再恢复内置核心并继续恢复增强模式。
- 修复 Lab 升级弹窗只显示「See release notes on GitHub」的问题：更新说明现在同时显示中文和 English，并随发布流程自动生成。

本版本为实验性 Lab。最低系统要求保持 macOS 10.14（Apple Silicon 为 macOS 11）。已完成单元测试和更新说明格式的回归测试；重启后自动恢复增强模式的真机复现、macOS 10.14 与 Intel 实机运行仍未验证。

### English

- Fix a cascading failure when Enhanced Mode is restored automatically after a restart: a timeout while refreshing the system DNS cache no longer rolls back the whole Enhanced Mode start. Once DNS is written and verified, the cache refresh is best-effort and a failure is only logged; the helper's refresh command timeout is also raised from 2 to 5 seconds.
- Fix a fallback to the built-in core being blocked by TCP connections left by the external core that had just exited, which prevented rebinding the proxy port (EADDRINUSE). The app now waits for the port to become bindable before resuming the built-in core; on timeout it stays retryable and never stops or changes other processes or ports.
- Fix the automatic Enhanced Mode restore repeating "Failed to restart built-in core" without ever trying to resume the stopped built-in core. Each retry now waits for the port, resumes the built-in core and then continues restoring Enhanced Mode.
- Fix the Lab update dialog showing only "See release notes on GitHub". Update notes now appear in both Chinese and English and are generated automatically by the release workflow.

Experimental Lab release. Minimum macOS remains 10.14 (macOS 11 for Apple Silicon). Unit tests and a regression test for the update-notes format are complete; reproducing the post-restart Enhanced Mode restore on real hardware, and macOS 10.14 and Intel runtime testing, remain unverified.

## ClashFX 1.1.11.16 (Lab)

### 中文

- 修复睡眠唤醒后增强模式 DNS 监听可能静默失效的问题：先原地重载已确认的配置，仍无响应才重建增强模式，避免争抢 DNS 端口。
- 新增唤醒后代理路径健康检查：最多采样 3 个当前选中的节点。采样节点全部失败时（例如订阅里的 DNS 已过期），区分节点域名无法解析、节点不可达和原因不明，并根据每次探测结果决定是否清理 DNS 缓存、重载配置、稍后复测或发出通知。通知只在探测仍失败时发出，30 分钟内最多一次。
- 系统再次进入睡眠时放弃尚未完成的唤醒恢复，避免在睡眠过渡期继续清理缓存、重载或弹出通知。
- 增强诊断日志：端口冲突时记录占用进程，记录增强模式关闭交接的时间线和监听端口采样，以及唤醒后 DNS 探测结果。
- 新增提示已本地化（简体中文、繁体中文、英文、日文、俄文）。

已知问题：启动或切换增强模式时 7890/7891 端口可能短暂冲突，通常几秒内自动恢复，早于本版本，仍在排查。

本版本为实验性 Lab。最低系统要求保持 macOS 10.14（Apple Silicon 为 macOS 11）。已完成隔离回归、单元测试和真机睡眠唤醒验证；macOS 10.14 与 Intel 实机运行、完整交互 GUI／授权弹窗验收仍未完成。

### English

- Fix the Enhanced Mode DNS listener silently failing after wake: reload the confirmed configuration in place first and rebuild Enhanced Mode only if the listener stays silent, avoiding a race for the DNS port.
- Add a post-wake proxy path check that samples up to 3 selected nodes. If all sampled nodes fail (for example, because the subscription DNS is stale), distinguish hostname resolution failures, unreachable nodes, and unknown causes. Each probe result determines whether to clear the DNS cache, reload the configuration, retry after a short wait, or notify. Notifications are sent only when probes still indicate failure, at most once every 30 minutes.
- Abandon unfinished wake recovery when the system goes back to sleep, so it no longer flushes, reloads or notifies during the sleep transition.
- Improve diagnostics: name the process holding a conflicting port, log a timeline and listener sampling for the Enhanced Mode close handoff, and log wake DNS probe results.
- Localize the new notifications (Simplified and Traditional Chinese, English, Japanese, Russian).

Known issue: ports 7890/7891 can briefly conflict during startup or Enhanced Mode handoff and normally recover within seconds. This predates this release and is still under investigation.

Experimental Lab release. Minimum macOS remains 10.14 (macOS 11 for Apple Silicon). Isolated regressions, unit tests and real-hardware sleep/wake validation are complete; macOS 10.14 and Intel runtime testing and full interactive GUI/authorization-dialog acceptance remain unverified.

## ClashFX 1.1.11.15 (Lab)

### 中文

- 修复首次启动重载订阅失败后的处理：有限重试，保留脱敏后的核心错误，并明确区分回滚到启动初始配置还是完整订阅。
- 统一增强模式退出和失败重试：释放自身旧监听后按配置启动；完整订阅恢复失败时明确停核，避免初始直连配置继续接管流量。
- 保留停核前的完整检查点，禁止从停止的核心重新捕获；监听就绪失败也统一验证完整订阅后才恢复回调，防止重复回调造成重复恢复。
- 修复更改 IPv6 偏好后旧检查点误拦正常恢复，以及配置恢复后的可选刷新不回调导致一直处于切换中的问题。
- 改进 Remote→Local 切换与运行状态保护；避免运行时修改已签名 App 的图标资源导致签名失效。

本版本为实验性 Lab。最低系统要求保持 macOS 10.14（Apple Silicon 为 macOS 11）。已完成隔离回归与独立源码复查；完整交互 GUI／授权弹窗及 macOS 10.14 实机运行仍未完成验收。

### English

- Retry first-start profile reloads within a bounded budget, retain sanitized core errors, and distinguish rollback to startup configuration from a verified full profile.
- Share Enhanced Mode exit and failed-retry handling: release owned listeners before configured startup and stop incomplete recovery instead of leaving the bootstrap DIRECT configuration active.
- Preserve frozen checkpoints while stopped. Validate the full profile before resuming callbacks after listener-readiness failure and keep recovery one-shot.
- Align restored IPv6 expectations with the fresh core session and prevent optional metadata refresh from leaving mode switching pending indefinitely.
- Harden Remote→Local transitions and avoid invalidating signed app bundles through runtime icon persistence.

Experimental Lab release. Minimum macOS remains 10.14 (macOS 11 for Apple Silicon). Isolated regressions and independent source review are complete; full interactive GUI/authorization-dialog and macOS 10.14 runtime acceptance remain unverified.
