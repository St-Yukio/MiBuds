# AGENTS.md

本文件面向维护者与代码助手，说明构建方式、代码组织、实现约束与验证流程。
修改代码前请通读「实现约束」一节：其中部分写法看似冗余，实为对系统行为的必要适配。

- 协议字节级说明 → [`docs/PROTOCOL.md`](docs/PROTOCOL.md)
- 分层、状态机与设计决策 → [`docs/DESIGN.md`](docs/DESIGN.md)
- 面向使用者的说明 → [`README.md`](README.md)

## 项目概览

macOS 菜单栏应用，控制小米 / Redmi 真无线耳机：显示左右耳与充电盒电量，切换降噪 / 通透 / 关闭。
小米未提供 Mac 端客户端，macOS 亦不为第三方耳机提供分项电量与降噪入口，因此本项目直接实现
耳机自身的私有协议 `miwear`（经典蓝牙 RFCOMM 上的自定义帧 + SAFER+ E21 认证）。

技术选型保持精简：**Swift 5 + AppKit，无第三方依赖，单条 `swiftc` 命令完成编译**，
不使用 Xcode 工程、SPM 或包管理器。引入依赖前应先论证必要性。

- 目标系统：macOS 13+
- 开发环境：macOS 14.6.1 / Swift 5.10（Xcode Command Line Tools）
- 产物：`build/MiBuds.app`

## 构建与命令

```bash
make            # 构建
make check      # 构建后自检：产物 / 截图 / 实现约束
make install    # 构建并安装到 /Applications，随后启动
make log        # 跟踪 ~/Library/Logs/MiBuds.log（每次启动清空）
make doctor     # 环境自检：工具链 / 签名证书 / 安装状态
make shot       # 重新生成 README 的四张界面截图
make icon       # 重绘图标母版并打包 Resources/AppIcon.icns
make sdp        # 列出 SDP 服务并逐条试开 RFCOMM 通道
```

`make` 未覆盖的操作可直接调用 `./build.sh`。签名策略位于 `build.sh`：钥匙串中存在
`MiBuds Local Signer` 证书时使用该证书，否则退回 ad-hoc 签名（功能可用，但每次启动都会请求蓝牙授权）。

## 代码组织

| 文件 | 行数 | 职责 | 变更场景 |
|---|---|---|---|
| `Sources/main.swift` | ~115 | 入口：命令行子模式拦截（`--battery-json` / `--sdp-dump` / `--probe-chan` / `--snapshot`）与 App 启动 | 新增诊断子模式 |
| `Sources/Protocol.swift` | ~144 | miwear 帧编解码、opcode、SAFER+ E21、`Batt` / `NoiseMode` / `LinkState` 模型 | 协议字段变更 |
| `Sources/BudsLink.swift` | ~760 | 链路状态机：选设备（含连接事件监听）→ 查通道 → 认证 → 心跳轮询 → 降级重试；电量获取 | 连接、认证、电量、模式切换 |
| `Sources/PanelView.swift` | ~527 | 弹窗卡片：`BatteryRing` 电量环、模式胶囊、页脚按钮、刷新反馈 | 界面布局 |
| `Sources/HUD.swift` | ~211 | 顶部浮层：连接横幅、模式提示、一次性提示 | 提示类交互 |
| `Sources/AppDelegate.swift` | ~370 | 菜单栏项、popover 定位、右键菜单、快捷键、开机自启 | 菜单栏与系统集成 |
| `Sources/Diagnostics.swift` | ~275 | SDP 探查、通道试探、离屏截图渲染 | 诊断能力 |
| `Resources/Info.plist` | — | bundle 标识、`CFBundleIconFile`、`NSBluetoothAlwaysUsageDescription` | 权限与元信息 |
| `Resources/AppIcon.icns` | — | 应用图标，构建时拷入 `Contents/Resources` | 由 `make icon` 生成，不手工编辑 |

关键符号索引：

- `BudsLink.candidates()` / `admit()` — 设备轮换池准入
- `BudsLink.attemptOpen()` — 打开控制通道（含 8s 看门狗）
- `BudsLink.softReopen()` / `teardown()` — 通道重开与完整拆除
- `BudsLink.verifyLinkAlive()` — 连接状态复查
- `BudsLink.armRefresh()` / `finishRefresh()` — 手动刷新的一次性完成信号
- `BudsLink.refreshSystemLevelFresh()` / `pokeBattery()` — 降级态电量读取
- `ControlChannelQuery` — 按 SDP 服务名解析控制通道
- `AppDelegate.syncStatusItemVisibility()` — 菜单栏项目显隐

## 实现约束

以下约束均为对系统或协议行为的适配，**不应简化为更直接但不等价的写法**。

**C1 控制通道由 SDP 解析，不得固定为 28。**
不同机型将同一协议挂载在不同服务名下：REDMI Buds 8 为 `miwear`/ch28，
Redmi Buds 5 Pro Gaming 为 `xiaoai`/ch24。依据：`openRFCOMMChannelAsync` 对不存在的通道
既不返回错误也不触发回调，只能由超时判定，该结果与「通道被占用」无法区分。
实现应走 `ControlChannelQuery`，服务名按 `miwear` → `xiaoai` 顺序匹配，按 MAC 缓存，均未命中时回退 28。

**C2 电量在主进程之外读取。**
依据：`IOBluetoothDevice.batteryPercentSingle` 为进程级缓存，同进程内重建对象或重新枚举
`pairedDevices()` 均不产生新值；`updateFromServer` 不生效，私有 `batteryLevel:` 的回调不触发，
`BluetoothManager` 私有框架在应用内 `pairedDevices` 返回空。实现为同一可执行文件以
`--battery-json <MAC>` 启动子进程读取一次（`mibudsBatteryFromChild`），子进程不持有旧缓存。

**C3 菜单栏项目按连接状态创建与移除，未连接时不占位。**
依据：`item.length = 0` 只折叠内容，槽位仍留在菜单栏且可点击，点击后系统会绘制一个最小占位圆；
`isVisible = false` 仅将项目淡显，并未隐藏。因此未连接（且未临时唤出）时调用 `removeStatusItem`
并置空引用，连接时新建，不使用 `autosaveName`。新建项目可能落在菜单栏最左端，属系统安排。

**C4 轮换池准入为「已配对 + 受支持 + 当前已连接」，且打开通道前复核。**
依据：对未连接设备发起连接需等待超时，并在蓝牙协议栈累积挂起请求；`attemptOpen` 回到主线程时
设备状态可能已变化，须再次检查 `isConnected()`。不得使用 `openConnection` 主动唤醒设备——
该操作会抢占手机侧音频并同步阻塞主线程。

**C5 浮窗窗口尺寸大于卡片。**
`pad = 24`。依据：CALayer 投影仅在窗口范围内绘制，窗口与卡片同尺寸时投影被窗口边界裁切，
圆角外侧会呈现直角暗区。`shadowPath` 取卡片矩形，`setContentSize(bounds.size)`，定位时 y 减去 pad。

**C6 圆角由 `maskImage` 实现。**
依据：`cornerRadius` 与外层裁剪叠加会使抗锯齿边缘产生亮线；`NSVisualEffectView` 的 `.popover` 材质
自带 1px 高光描边，遮罩需内缩 0.5pt 将其排除在可见区域外。

**C7 刷新为一次性事务。**
完成信号经 `armRefresh(onDone:)` 与 `finishRefresh(ok:)` 传递，触发后即刻清除，避免后续心跳重复回调。
`reconnect()` 中须先 `teardown()` 再 `armRefresh()`；`tick()` 中的超时判定须位于 `guard !connected` 之前，
否则就绪态下提前返回，超时分支不可达。界面侧的兜底计时器仅负责复位按钮，不得参与结果判定。

**C8 断连判定以系统断连事件为主，通道回调与轮询作兜底。**
依据：`rfcommChannelClosed` 在耳机入盒、被其他设备接管等场景下不保证送达；`isConnected()`
存在瞬时抖动。对当前设备登记 `register(forDisconnectNotification:selector:)`，事件到达且
`isConnected()` 为假时立即 `teardown()`；同时保留 `tick()` 中每 30 秒一次的 `verifyLinkAlive()`
作为兜底（放在 `guard !connected` 之前，首次为假不动作，0.5 秒后复核仍为假才 `teardown()`）。

**C9 降级态电量轮询为 60s / 30s 双档，poke 冷却 20s。**
有读数时 60 秒、无读数时 30 秒，取值为 `sysPollInterval`。`pokeBattery()` 冷却须小于 30 秒，
否则无读数档会跳过唤醒。读取顺序为「先唤醒再读取」；45 秒心跳与通道超时分支只读缓存，不触发唤醒。

**C10 调试须通过应用自身进程执行。**
依据：TCC 要求蓝牙访问位于具备 `NSBluetoothAlwaysUsageDescription` 的 bundle 内，
直接执行 `.app` 内的二进制或以 `swiftc` 编译的独立程序调用 `IOBluetoothDevice.pairedDevices()`
均会异常终止。全部诊断模式经 `/tmp/*.request` 标志文件触发应用运行时执行。


**C11 连接发现由系统连接事件驱动，4s 轮询仅作兜底。**
依据：`IOBluetoothDevice` 的 `register(forConnectNotifications:)` 在设备建立连接时立即回调，
不必等待轮询周期；回调可能早于 `isConnected()` 刷新，需带短延迟并允许补查。
移除事件监听或调整轮询节奏前，须先确认二者的行为仍然成立。

## 变更流程

1. `make` 编译通过，零警告
2. 界面变更：`make shot` 重新生成截图，逐张核对 `docs/images/` 四张图（浅色 / 深色 × 连接态 / 降级态）
3. 链路变更：`make install && make log`，连接成功时日志应依次出现

```
<设备名> 控制通道 = ch24（来自 SDP）
通道已打开，开始认证
认证校验 MATCH
状态 ready
电量 左=.. 右=.. 盒=..
```

降级态对应「通道打开超时 → 进入降级」；断开后 2.5 秒内应出现「设备已断开（连接状态复查）」。

4. `make check` 全部通过
5. 回归检查：未连接时无图标且不响应点击；连接后图标出现、popover 位置正确；
   手机占用时进入降级态且模式胶囊置灰；刷新按钮显示进行中与完成状态；断开后 2.5 秒内收起

## 需人工验证的部分

以下内容无法通过代码判定，变更后应由使用者确认：

- 真机行为：电量读数、降噪切换、佩戴检测
- 手机占用场景：需手机端「小米耳机」与同一副耳机保持连接
- 签名与授权：授权弹窗次数、开机自启是否生效

以下为硬件或固件限制，不作为缺陷处理：一副耳机仅允许一个控制端；
Redmi Buds 5 Pro Gaming 不上报 HFP，降级态无法取得系统电量，菜单栏不显示数字。

## 提交规范

```
<type>: <一句话说明>

<变更原因与影响范围>
```

`type` 取值 `feat` / `fix` / `docs` / `refactor` / `chore`，一个提交只做一件事。
界面变更须同时提交重新生成的截图。新增或调整设计决策时，同步更新 `docs/DESIGN.md`。

## 待办

- 降级态首次出现时给出一次说明提示
- 底部状态文案调整为「断开手机后可调」
- 佩戴检测（`getInfo` 含对应字段，尚未验证）
- 交付给他人使用需 Apple 开发者账号完成公证（notarization）

## 文档索引

| 文件 | 内容 |
|---|---|
| `docs/PROTOCOL.md` | miwear 帧格式、SAFER+ E21、电量 TLV、各机型通道差异、诊断命令 |
| `docs/DESIGN.md` | 分层结构、连接状态机、时序参数、设计决策 |
| `README.md` | 使用者文档：功能、安装、使用、已知限制 |
