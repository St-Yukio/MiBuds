# MiBuds

<img src="docs/images/app-icon.png" width="96" alt="MiBuds 应用图标：深色圆角方块内是橙色电量环与一对白色耳机">

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-000?logo=apple&logoColor=white)](#系统要求)
[![Swift](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](#工作原理)
[![No dependencies](https://img.shields.io/badge/dependencies-0-brightgreen)](#工作原理)
[![License MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

macOS 菜单栏应用，为 Redmi / 小米真无线耳机提供系统缺失的控制能力：常驻显示左右耳与充电盒电量，
点击展开控制卡片，可切换降噪、通透与关闭模式，耳机连接时于屏幕顶部显示提示横幅。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/panel-ready-dark.png">
  <img src="docs/images/panel-ready.png" width="420" alt="MiBuds 电量卡片：左耳 84%、右耳 82%、充电盒 100%，可切换降噪">
</picture>

## 背景

小米未提供 Mac 端客户端（「小米耳机」仅有手机版），macOS 亦不为第三方耳机提供左右耳分项电量
与降噪控制入口。本项目不依赖 BLE，直接实现耳机自身的私有协议 `miwear`，
由此读取分项电量并下发模式配置。

## 功能

| 能力 | 说明 |
|---|---|
| 左右耳与充电盒电量 | 读取耳机上报值，充电状态单独标注 |
| 降噪 / 通透 / 关闭 | 三档即时切换，与耳机本体按键状态双向同步 |
| 连接横幅 | 耳机连接时于屏幕顶部显示，4 秒后自动消失 |
| 按需显示 | 菜单栏项目仅在耳机已配对且已连接本机时存在，未连接时不占位、不可点击 |
| 断开即收起 | 断开后 2.5 秒内收起图标与面板 |
| 刷新反馈 | 按钮显示进行中与完成状态，结果以耳机应答为判定依据 |
| 全局快捷键 | `⌥⌘B` 循环切换降噪模式，附带浮层提示 |
| 开机自启 | 通过 `SMAppService` 注册为登录项，可在卡片内开关 |
| 断线重试 | 控制通道被占用时按退避策略重试，不中断正在播放的音频 |
| 降级模式 | 控制权由其他设备持有时，显示合并电量，控制项置灰 |

> 无耳机连接时菜单栏不显示该项目，不留可点击的空白区域。需要打开面板或退出应用时，
> 可从启动台或 Finder 再次启动 MiBuds，图标将临时出现 12 秒；该时段内亦可设置开机自启。

## 降级态

耳机与 Mac 保持连接、但控制通道由手机端「小米耳机」持有时，界面如下：

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/panel-blocked-dark.png">
  <img src="docs/images/panel-blocked.png" width="420" alt="降级态：只显示系统合并电量 76%，降噪按钮置灰">
</picture>

## 支持机型

| 机型 | 控制通道 | 状态 |
|---|---|---|
| REDMI Buds 8 | `miwear` / RFCOMM **28** | 已验证（固件 1.2.1.8）：电量与降噪均正常 |
| Redmi Buds 5 Pro Gaming | `xiaoai` / RFCOMM **24** | 已验证（固件 1.0.0）：协议与上者一致，仅通道号不同 |

控制通道由 SDP 服务名解析：按 `miwear`、`xiaoai` 的顺序取 RFCOMM 通道号，按 MAC 缓存；
两者均未命中时回退至 ch28。因此新增机型无需单独适配，只需其 SDP 中存在上述服务之一。

其余采用同代 `miwear` 协议的 Redmi / Xiaomi 真无线耳机推测可用：电量读取成功率较高，
降噪切换取决于固件是否接受 `SetConfig(type 11)`。以下能力**不支持**：非小米系耳机（协议私有，
连接后无法读取数据）、EQ 调节、固件升级、空间音频、低延迟模式。

## 系统要求

macOS 13 或更高版本，Apple 芯片与 Intel 机型均可。无第三方依赖，仅使用 Cocoa / IOBluetooth / Carbon。

## 安装

```bash
git clone <this repo> && cd MiBuds
./build.sh              # 构建到 build/MiBuds.app
./build.sh --install    # 构建并安装到 /Applications，随后启动
```

耳机需先在**系统设置 → 蓝牙**中完成配对。接管范围仅限**当前已连接本机**的耳机：
未连接设备不进入轮换池，以避免对空通道发起无效连接。

### 蓝牙授权只应出现一次

未使用开发者证书的应用只能采用 ad-hoc 签名，而 ad-hoc 依代码哈希识别身份，重新编译后哈希变化，
系统将其视为新应用并重新询问权限。解决方式是提供稳定身份，即本机自签名证书：

```bash
./tools/self-sign.command    # 生成证书并重签，执行一次即可
```

`build.sh` 会自动检测并使用该证书（可用 `SIGN_ID=...` 指定其他名称）。授权一次后即持久保留。

## 使用

| 操作 | 效果 |
|---|---|
| 左键点击菜单栏图标 | 展开电量卡片 |
| 右键点击菜单栏图标 | 刷新 / 开机自启 / 退出 |
| `⌥⌘B` | 循环切换 降噪关闭 → 降噪 → 通透 |
| 卡片内「刷新」 | 重新读取电量与模式；按钮先显示「刷新中…」，随后显示「已刷新」或「未完成」 |

若菜单栏项目被系统隐藏（项目过多时可能发生），按住 `⌘` 拖动即可调整顺序，位置会被记住。

## 工作原理

该类耳机不广播 BLE 服务。控制接口位于经典蓝牙的 SDP 服务记录中，由一条私有 RFCOMM 通道承载
`miwear` 协议，进入通道前需完成一次 SAFER+ E21 认证。

```
菜单栏项 ── 创建 / 移除（removeStatusItem）── 由「已连接且已认证」决定
   │
   ├─ 左键 → NSPopover → PanelView（电量环 / 模式胶囊 / 页脚）
   └─ 右键 → NSMenu（刷新 / 开机自启 / 退出）
                │
            BudsLink ── 枚举已配对且已连接的小米系设备
                │        └─ SDP 查通道号（miwear / xiaoai）
                ├─ openRFCOMMChannelAsync + 8s 看门狗（超时视为被占用 → 降级态）
                ├─ SAFER+ E21 认证 → 心跳轮询（45s）→ TLV 解析电量 / 模式
                └─ 断开复查（2s）→ 收起图标
```

帧格式、认证流程、电量 TLV 与降噪配置项的字节级说明见 [docs/PROTOCOL.md](docs/PROTOCOL.md)；
分层、状态机与设计决策见 [docs/DESIGN.md](docs/DESIGN.md)。

### 代码结构

```
MiBuds/
├── Sources/
│   ├── main.swift          入口：命令行子模式与 App 启动
│   ├── Protocol.swift      miwear 帧格式 / SAFER+ E21 / 数据模型
│   ├── BudsLink.swift      RFCOMM 链路状态机、通道发现、降级与退避重试
│   ├── PanelView.swift     弹窗卡片：电量环 / 模式胶囊 / 布局
│   ├── HUD.swift           顶部浮层（连接横幅、模式提示）
│   ├── AppDelegate.swift   菜单栏项、弹窗交互、刷新反馈、开机自启
│   └── Diagnostics.swift   SDP 探查 / 通道试探 / 截图渲染
├── Resources/
│   ├── Info.plist          应用元信息（图标、蓝牙用途说明）
│   ├── AppIcon.icns        应用图标（由 make icon 生成）
│   └── AppIcon-1024.png    图标母版
├── docs/
│   ├── PROTOCOL.md         协议逐字节说明
│   ├── DESIGN.md           设计说明：分层 / 状态机 / 设计决策
│   └── images/             README 截图（由 make shot 生成）与图标缩略图
├── tools/
│   ├── self-sign.command   生成自签名证书
│   ├── check.sh            自检：产物 / 截图完整性 / 实现约束
│   ├── make-icon.swift     代码绘制图标母版
│   └── make-icns.sh        由母版打包 .icns
├── AGENTS.md               维护指南：代码地图、实现约束、验证流程
├── CLAUDE.md               指向 AGENTS.md（Claude Code 入口）
├── Makefile                统一入口：build / check / install / log / shot / icon / sdp / probe / doctor
├── .github/workflows/      CI：编译并执行 tools/check.sh
└── build.sh                构建 / 安装
```

## 排查与调试

应用内置若干诊断模式，统一通过 `/tmp/*.request` 标志文件触发（`open --args` 传参不可靠）：

```bash
make sdp                                                     # 列出 SDP 服务并逐条试开通道，用于确认机型通道号
make probe MAC=48-73-cb-29-14-e4 CH=21,24 SEC=5 MODE=send     # 在指定通道监听或试发 miwear 帧
make shot                                                    # 重新生成 README 所用界面截图
```

运行日志位于 `~/Library/Logs/MiBuds.log`，每次启动时清空。

| 现象 | 说明 |
|---|---|
| 提示「控制被其他设备占用」 | 手机端「小米耳机」正与该耳机保持连接。关闭手机蓝牙后自动恢复，无需重启应用 |
| 充电盒电量显示 `—` | 盒电量仅在耳机回盒或开盖时上报 |
| 菜单栏仅有图标、无数字 | 该机型未上报 HFP / AVRCP，或当前处于降级模式 |
| 电量与系统面板数值不一致 | 电量由独立进程读取，与系统面板的刷新时机不同 |

## 参与开发

```bash
make            # 构建
make check      # 构建后自检：产物 / 截图 / 实现约束
make install    # 构建并安装到 /Applications，随后启动
make log        # 跟踪日志
make doctor     # 环境自检：工具链 / 签名证书 / 安装状态
```

项目无第三方依赖，由 `swiftc` 直接编译，不需要 Xcode 工程文件。修改前请阅读
[AGENTS.md](AGENTS.md)：其中包含代码地图、实现约束与验证流程。

项目在开发过程中大量使用 AI 辅助，因此将实现约束与验证方法一并写入文档，
使新的协作者或代码助手无需依赖个人经验即可接手。

两条约定：修改界面后须执行 `make shot` 重新生成截图并一并提交；
新增或变更设计决策时，请同步更新 `docs/DESIGN.md`。

## 已知限制

1. **单控制端限制。** 一副耳机同时只允许一个控制端。手机连接期间 Mac 无法打开控制通道，
   只能降级显示合并电量。此为耳机固件行为。
2. **无法接入系统音量面板。** macOS 仅为 AirPods / Beats 提供左右耳电量与降噪入口（Apple 私有协议），
   第三方应用没有写入接口。
3. **降噪开关受固件影响。** 部分固件不接受 `SetConfig(type 11)`，可正常读取电量但无法切换模式。

## 免责声明

非官方工具，使用社区逆向分析得到的私有协议，与小米公司无关。仅供个人使用，风险自负。

## License

MIT，见 [LICENSE](LICENSE)。
