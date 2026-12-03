# miwear 协议笔记

> 本文记录 REDMI Buds 8（固件 1.2.1.8）在 macOS 上的控制协议。
> 内容来自抓包与逐字节探测，非官方文档，仅供参考。

## 0. 概述

该机型在 macOS 上**不广播 BLE**，也**不提供 GATT 服务**（无 `AF00` 一类的小米私有服务）。

因此基于 BLE 的方案不适用：无广播包可扫描，无法完成设备发现。

控制通道位于**经典蓝牙（BR/EDR）的 SDP 记录**中：

```
name=miwear   rfcomm channel = 28     ← 控制协议走这里
name=WATCH    rfcomm channel = 29
name=manu     rfcomm channel = 30
name=TOTA     rfcomm channel = 12
```

其中 `miwear` 为控制服务。其余三条通道可打开，但相同帧无应答。

## 1. 建立连接

以 `IOBluetoothDevice.openRFCOMMChannel(withChannelID:)` 打开控制通道（本机型为 28），MTU 669，打开后即可收发。

### 1.1 通道占用

手机端「小米耳机」连接该耳机时，打开 ch28 返回：

```
0xE00002BC   (kIOReturnError 系列，表示对端拒绝)
```

此时 29 / 30 / 12 仍可打开；关闭手机蓝牙后 ch28 即可用。

即该耳机**仅允许一个控制端**：双设备连接时音频可路由至 Mac，控制权仍在手机。

以下两种失败形态需分别处理：

- 设备**不在**这台 Mac 上：`openRFCOMMChannelAsync` 立刻返回错误（或回调带 `0xE00002BC`）；
- 设备**在线**但通道被占用：`openRFCOMMChannelAsync` **既不返回错误，也不回调**
  `rfcommChannelOpenComplete`，调用长期挂起。若无超时机制，程序将停留在等待状态且不再重试。

因此打开通道须设置看门狗（本项目为 8 秒），超时判定为占用，进入降级态并按退避策略重试。

降级态下控制协议全程不可用，但仍能从系统蓝牙层拿到一个**合并电量**（分不出左右/盒）：

```objc
// IOBluetoothDevice 的私有属性，返回 UInt8，0 表示未知
@property (readonly) unsigned char batteryPercentSingle;
@property (readonly) unsigned char batteryPercentLeft;    // 本机型恒为 0
@property (readonly) unsigned char batteryPercentRight;   // 本机型恒为 0
@property (readonly) unsigned char batteryPercentCase;    // 本机型恒为 0
```

### 1.2 通道重试不得中断音频链路

对不可用通道反复 `closeConnection` / `openConnection` 会重置基带，**中断正在播放的音频**。

链路存在（`isConnected` 为真）时不应重建，仅执行退避重试，等待对端释放。

## 2. 帧格式

```
┌───────────┬───────┬────────┬─────────────┬──────────────┬──────┐
│ FE DC BA  │ flags │ opcode │ len (BE,2B) │     body     │  EF  │
└───────────┴───────┴────────┴─────────────┴──────────────┴──────┘
```

**flags**

| 位 | 含义 |
|---|---|
| bit7 | 1 = 命令（host → device） |
| bit6 | 1 = 需要应答 |
| bit2-0 | 角色标识，手机 App 角色为 `0x04` |

**body**

- 命令：`[seq][payload...]`
- 应答：`[status][seq][payload...]`

**len** = body 的字节数，**包含 seq / status 字节**。

> `len` 必须计入 seq 字节。少算一个字节时设备**不返回任何数据**，也无错误码，
> 现象与帧格式错误无法区分。

**示例**：读设备信息（seq = 0，掩码全 FF）

```
FE DC BA  C4  02  00 04  00 FF FF FF FF  EF
         │   │   └─┬─┘  └──────┬──────┘
         │   │    len=4       body = [seq=00][payload=FFFFFFFF]
         │   └ opcode 0x02
         └ flags = 0x80|0x40|0x04 = 0xC4
```

## 3. 认证

使用 **SAFER+ E21** 做挑战应答，四步：

```
1. host   → authCheck (0x50) 命令   payload = [0x01][16 字节随机 challenge]
2. device → authCheck (0x50) 应答   payload = [0x01][E21(challenge)]
3. host   → authCalc  (0x51) 命令   payload = [0x01, 0x00]
4. device → authCalc  (0x51) 应答   → 认证通过
```

第 2 步设备返回的值，应当与 host 自己算出的 `E21(challenge)` **逐字节相等**。

反向也支持：设备发 `authCheck` 命令挑战 host 时，host 用同样方式回 `E21`。

**E21 的参数**

```swift
key    = challenge;  key[15] ^= 0x06
plain  = [0x11, 0x22, 0x33, 0x33, 0x22, 0x11]   // 循环填充到 16 字节
result = SAFER_AR(key, plain, prime: true)
```

- `SAFER+` 是公开算法（Bluetooth 早期候选加密算法），17 组子密钥，8 轮。
- `prime: true` 表示在第 2 轮之前额外把原文混入一次。

> 未认证时设备**仍接受帧并返回 `status = 0`**，但不执行。
> 因此应答成功不代表写入生效，写操作须**回读确认**。

## 4. 设备信息 `0x02`

命令 payload 是 4 字节掩码，全 `FF` 表示要全部。

应答为 TLV 序列，每项格式 `[len][type][value...]`，其中 `len = 1 + value.count`：

| type | 含义 | 格式 |
|---|---|---|
| `0` | 设备名 | UTF-8 字符串 |
| `1` | 固件版本 | 2 字节，各字节高低半字节分别拼成 `a.b.c.d` |
| `7` | 电量 | `[左, 右, 盒]`，见下 |

## 5. 电量

TLV `7` 与主动上报 `0x0E` 的 TLV `0` 结构相同，三个字节：

```
每个字节：bit7 = 充电中，bit0-6 = 百分比 (0-100)
0xFF = 未知（比如耳机不在盒里时，盒电量就是 0xFF）
```

实测：耳机放在盒里或开盖状态，盒电量才会上报；戴在耳朵上时左右耳正常、盒为 `0xFF`。

## 6. 运行信息 `0x09`

掩码同 `0x02`。应答 TLV:

| type | 含义 |
|---|---|
| `9` | 当前降噪模式：`0` 关闭 / `1` 降噪 / `2` 通透 |

## 7. 配置读写

| opcode | 方向 | 用途 |
|---|---|---|
| `0xF3` | host → device | 读配置，payload `[type_hi, type_lo]` |
| `0xF2` | host → device | 写配置 |
| `0xF4` | **device → host** | 配置变更主动上报 |

配置项的编码（与 TLV 不同，type 是 2 字节）：

```
[len][type_hi][type_lo][value...]      len = 2 + value.count
```

`type 0x000B`（十进制 11）= 降噪控制，value 为 2 字节 `[模式, 档位]`：

| 值 | 含义 | 实测原始字节 |
|---|---|---|
| `0` | 关闭 | `00 00` |
| `1` | 降噪 | `01 02` |
| `2` | 通透 | `02 00` |

写入示例（切到降噪）：

```
payload = [04, 00, 0B, 01, 02]
          │   └──┬──┘  └──┬──┘
          len=4  type=11   [模式=1, 档位=2]
```

## 8. 实测记录（REDMI Buds 8 / FW 1.2.1.8）

| 写入 | 回读 | 耳机主动上报 | run-info type 9 |
|---|---|---|---|
| `00 00` | `00 00` | 无（关闭不上报） | 0 |
| `01 02` | `01 02` | `01 02` ✅ | 1 |
| `02 00` | `02 00` | `02 00` ✅ | 2 |

三档均即时生效，无需重连。

长按耳机本体切换降噪时，设备会主动上报 `0xF4`，可据此同步当前模式。

## 9. 尚未确认的部分

- `0x08`（setTarget）路径下的 `[02 04 xx]`：返回 `status=0` 但状态无变化，未采用
- 档位字节（value 第二字节）的完整取值空间。Buds 8 有 3 档降噪 + 3 档通透，目前只确认降噪用 `2`
- 盒电量上报的确切触发条件
- 其他机型是否共用同一套 `type 11` 编码（同代协议推测一致，未验证）
- 是否存在 EQ / 固件升级相关配置项（推测存在，探测风险较高，暂未进行）

## 10. 参考

- [paradox-ng/mebuds](https://github.com/paradox-ng/mebuds) — Buds 8 Active 的协议记录，认证算法与配置项编码的来源
- [JackWPP/MiPods](https://github.com/JackWPP/MiPods) — BLE 方案（`AF00` 服务）。Buds 8 无 BLE 通道，不适用；其连接管理思路可参考

## 11. 自行验证

验证上述内容的最小步骤：

1. 枚举 SDP，确认控制服务的通道号（不固定为 28）
2. 打开 RFCOMM 通道，发送 `FE DC BA C4 02 00 04 00 FF FF FF FF EF`
3. 收到应答即说明帧格式正确；若无应答，检查 `len` 是否计入 seq
4. 按第 3 节完成认证；未通过时后续写入均不生效

## 12. 机型差异：控制通道与服务名

同一套 miwear 协议在不同机型上挂载于不同服务名，通道号因此不同：

| 机型 | SDP 服务名 | RFCOMM | 同机型其他服务 |
|---|---|---|---|
| REDMI Buds 8 | `miwear` | 28 | `WATCH` 29 / `manu` 30 / `TOTA` 12 |
| Redmi Buds 5 Pro Gaming | `xiaoai` | 24 | `Airoha_APP` 21 / `Airoha_IAP2` 30 / `BTNOTIFYR` 8（无 `miwear`） |

Airoha 平台机型（Buds 5 Pro Gaming）的 SDP 中不含 `miwear`，承载 miwear 协议的是 `xiaoai`。
在该通道发送 `authCheck`（`FE DC BA … 50`）可收到标准应答 `FE DC BA 04 50 00 13 00 00 01 …`，
后续 `getInfo` 与模式切换均按相同格式处理。

同一机型上其余通道的表现：`Airoha_APP`(21) 对 miwear 帧无应答；`Airoha_IAP2`(30) 主动发送
`FF 55 02 00 EE 10` 心跳帧。

由于系统对不存在的通道既不返回错误也不触发回调，固定通道号连接时超时结果与「通道被占用」相同，
无法区分。实现应在连接前查询 SDP，按 `miwear` → `xiaoai` 顺序取通道号并按 MAC 缓存，
均未命中时回退 28。

诊断命令：

```sh
# 列出已配对耳机的 SDP 服务并逐条试开通道
touch /tmp/mibuds_sdp.request && open -n build/MiBuds.app
cat /tmp/mibuds_sdp.txt

# 在指定通道监听 / 试发 miwear 帧：<MAC> <通道,通道> <秒> <send|quiet>
printf '48-73-cb-29-14-e4 21,24,30 5 send\n' > /tmp/mibuds_probe.request
open -n build/MiBuds.app && cat /tmp/mibuds_probe.txt
```
