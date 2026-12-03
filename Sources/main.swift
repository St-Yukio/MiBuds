// MiBuds — 入口：命令行子模式 + 菜单栏 App
//
//   MiBuds                     正常启动（菜单栏常驻）
//   MiBuds --battery-json MAC  读一次电量就退出（绕过 IOBluetooth 的进程级缓存）
//   MiBuds --sdp-dump          列出声明的服务与 RFCOMM 通道
//   MiBuds --probe-chan        在指定通道上监听 / 试发 miwear 帧
//   MiBuds --snapshot DIR      离屏渲染弹窗截图
//
// 传参统一用标志文件触发，见各分支里的 /tmp/*.request

import Cocoa
import IOBluetooth
import ObjectiveC.runtime

// 子进程模式：`MiBuds --battery-json <MAC>` 只读一次电量就退出。
// 为什么要另起进程：IOBluetoothDevice 的电量是**进程级缓存**，本进程不重启就永远是
// 启动那一刻的值（系统面板变了它也不变）。新进程会重新向 bluetoothd 要一次，才是实时值。
if let i = CommandLine.arguments.firstIndex(of: "--battery-json") {
    let mac = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
    var value = -1
    var found = false
    if let all = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
        let pick = all.first { ($0.addressString ?? "").caseInsensitiveCompare(mac) == .orderedSame }
            ?? all.first {
                let n = ($0.name ?? "").uppercased()
                return n.contains("REDMI") || n.contains("XIAOMI")
            }
        if let d = pick {
            found = true
            value = mibudsRawBattery(d)
        }
    }
    FileHandle.standardOutput.write(Data("\(found ? "1" : "0") \(value)\n".utf8))
    exit(0)
}

// 诊断模式：`MiBuds --sdp-dump` 列出已配对耳机在 SDP 里声明的服务与 RFCOMM 通道，
// 并逐个试开（含 28）。用来回答「这台机型的控制通道是不是 ch28」。
// 说明：通过 `open --args` 传参并不可靠，所以另留一个标志文件触发（跑完自删）
let dumpFlag = "/tmp/mibuds_sdp.request"
if CommandLine.arguments.contains("--sdp-dump")
    || FileManager.default.fileExists(atPath: dumpFlag) {
    try? FileManager.default.removeItem(atPath: dumpFlag)
    mibudsDumpSDP()
    exit(0)
}

// 截图模式：标志文件里写输出目录（README 用图）
let shotFlag = "/tmp/mibuds_snapshot.request"
if CommandLine.arguments.contains("--snapshot") || FileManager.default.fileExists(atPath: shotFlag) {
    let dir = (try? String(contentsOfFile: shotFlag, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "/tmp"
    try? FileManager.default.removeItem(atPath: shotFlag)
    mibudsRenderScreenshots(into: dir)
    exit(0)
}

if CommandLine.arguments.contains("--probe-chan")
    || FileManager.default.fileExists(atPath: "/tmp/mibuds_probe.request") {
    mibudsProbeChannels()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()


// MARK: - 电量读取（子进程方式，绕过 IOBluetooth 的进程级缓存）

/// 从某个 IOBluetoothDevice 上抠 batteryPercentSingle（0 = 没有报告）
func mibudsRawBattery(_ d: IOBluetoothDevice) -> Int {
    let sel = NSSelectorFromString("batteryPercentSingle")
    guard let m = class_getInstanceMethod(IOBluetoothDevice.self, sel),
          let e = method_getTypeEncoding(m) else { return -1 }
    let enc = String(cString: e)
    let imp = method_getImplementation(m)
    if enc.hasPrefix("C") {
        return Int(unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> UInt8).self)(d, sel))
    }
    if enc.hasPrefix("d") {
        return Int(unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Double).self)(d, sel))
    }
    return -1
}

/// 起一个自己的副本进程读电量（新进程能拿到实时值），读不到返回 nil
func mibudsBatteryFromChild(mac: String, timeout: TimeInterval = 6) -> Int? {
    guard let exe = Bundle.main.executableURL else { return nil }
    let p = Process()
    p.executableURL = exe
    p.arguments = ["--battery-json", mac]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }

    let deadline = Date().addingTimeInterval(timeout)
    var data = Data()
    while Date() < deadline {
        let chunk = pipe.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        data.append(chunk)
        if data.contains(0x0A) { break }
    }
    p.terminate()
    guard let text = String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    let parts = text.split(separator: " ")
    guard parts.count == 2, parts[0] == "1", let v = Int(parts[1]), (1...100).contains(v) else { return nil }

    return v
}
