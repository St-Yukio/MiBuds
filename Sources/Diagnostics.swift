// MiBuds — 诊断工具：SDP 探查、通道试探、界面截图
// 都靠标志文件触发（`open --args` 传参不可靠）

import Cocoa
import IOBluetooth


// MARK: - SDP 诊断（--sdp-dump）

final class SDPQueryProbe: NSObject {
    var done = false
    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) { done = true }
}

final class OpenChannelProbe: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var status: IOReturn?
    var channel: IOBluetoothRFCOMMChannel?
    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        status = error
        channel = ch
    }
}

func mibudsDumpSDP() {
    var out = "MiBuds SDP 诊断 \(Date())\n"
    let devs = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
    out += "配对设备 \(devs.count) 个\n"

    func pump(_ seconds: Double, until: () -> Bool) {
        let dl = Date().addingTimeInterval(seconds)
        while !until() && Date() < dl {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
    }

    for d in devs {
        let name = d.name ?? "(无名)"
        let up = name.uppercased()
        let interesting = up.contains("REDMI") || up.contains("XIAOMI") || up.contains("BUDS")
        out += "\n== \(name)  \(d.addressString ?? "?")  已连接=\(d.isConnected())\(interesting ? "" : "  [跳过]") ==\n"
        guard interesting else { continue }

        let q = SDPQueryProbe()
        let r = d.performSDPQuery(q)
        pump(8) { q.done }
        out += "SDP 查询：同步返回 0x\(String(r, radix: 16))，完成=\(q.done)\n"

        let recs = (d.services ?? []).compactMap { $0 as? IOBluetoothSDPServiceRecord }
        out += "服务记录 \(recs.count) 条\n"
        var channels: [BluetoothRFCOMMChannelID] = []

        for rec in recs {
            var ch: BluetoothRFCOMMChannelID = 0
            var psm: BluetoothL2CAPPSM = 0
            let rc = rec.getRFCOMMChannelID(&ch)
            let rp = rec.getL2CAPPSM(&psm)
            var uuids: [String] = []
            if let attrs = rec.attributes {
                for (k, v) in attrs where (k as? NSNumber)?.intValue == 1 {
                    if let de = v as? IOBluetoothSDPDataElement,
                       let arr = de.getArrayValue() as? [IOBluetoothSDPDataElement] {
                        for e in arr { if let u = e.getUUIDValue() { uuids.append("\(u)") } }
                    }
                }
            }
            let chText = rc == kIOReturnSuccess ? "\(ch)" : "—"
            if rc == kIOReturnSuccess { channels.append(ch) }
            out += "  「\(rec.getServiceName() ?? "无名")」 rfcomm=\(chText) "
                + "psm=\(rp == kIOReturnSuccess ? "\(psm)" : "—")  uuid=\(uuids.joined(separator: ","))\n"
        }

        var probe = Set(channels)
        probe.insert(28)
        out += "试开通道：\n"
        for ch in probe.sorted() {
            let p = OpenChannelProbe()
            var chan: IOBluetoothRFCOMMChannel? = nil
            let open = d.openRFCOMMChannelAsync(&chan, withChannelID: ch, delegate: p)
            var verdict = "同步返回 0x\(String(open, radix: 16))"
            if open == kIOReturnSuccess {
                pump(4) { p.status != nil }
                if let s = p.status {
                    if s == kIOReturnSuccess {
                        verdict = "打开成功"
                        p.channel?.close()
                    } else {
                        verdict = "回调错误 0x\(String(s, radix: 16))"
                    }
                } else {
                    verdict = "4s 无回调（典型：被别的设备占着）"
                    chan?.close()
                }
            }
            out += "  ch\(ch): \(verdict)\n"
        }
    }

    try? out.write(toFile: "/tmp/mibuds_sdp.txt", atomically: true, encoding: .utf8)
}

// MARK: - 通道试探（诊断：某机型到底用哪条通道、说什么话）

final class ListenProbe: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var status: IOReturn?
    var channel: IOBluetoothRFCOMMChannel?
    var rx: [UInt8] = []
    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        status = error
        channel = ch
    }
    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data p: UnsafeMutableRawPointer!, length n: Int) {
        rx += [UInt8](UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: n))
    }
}

func mibudsHex(_ b: [UInt8]) -> String {
    b.map { String(format: "%02X", $0) }.joined(separator: " ")
}

/// 请求文件格式：`<MAC> <channel,channel,...> <监听秒数> <send|quiet>`
func mibudsProbeChannels() {
    let reqPath = "/tmp/mibuds_probe.request"
    guard let req = try? String(contentsOfFile: reqPath, encoding: .utf8) else { return }
    try? FileManager.default.removeItem(atPath: reqPath)
    let f = req.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    guard f.count >= 3 else { return }
    let mac = f[0]
    let chans = f[1].split(separator: ",").compactMap { BluetoothRFCOMMChannelID($0) }
    let seconds = Double(f[2]) ?? 5
    let sendMiwear = f.count > 3 && f[3] == "send"

    func pump(_ s: Double, until: () -> Bool) {
        let dl = Date().addingTimeInterval(s)
        while !until() && Date() < dl {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    var out = "通道试探 \(Date())  mac=\(mac) chans=\(chans) 时长=\(seconds)s sendMiwear=\(sendMiwear)\n"
    guard let all = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice],
          let d = all.first(where: { ($0.addressString ?? "").caseInsensitiveCompare(mac) == .orderedSame }) else {
        out += "找不到设备\n"
        try? out.write(toFile: "/tmp/mibuds_probe.txt", atomically: true, encoding: .utf8)
        return
    }
    out += "设备 \(d.name ?? "?")  已连接=\(d.isConnected())\n"

    for ch in chans {
        let p = ListenProbe()
        var chan: IOBluetoothRFCOMMChannel? = nil
        let r = d.openRFCOMMChannelAsync(&chan, withChannelID: ch, delegate: p)
        out += "\n--- ch\(ch) 打开返回 0x\(String(r, radix: 16))\n"
        if r == kIOReturnSuccess {
            pump(3) { p.status != nil }
            guard let st = p.status, st == kIOReturnSuccess else {
                out += "  打开失败：\(p.status.map { "0x" + String($0, radix: 16) } ?? "3s 无回调")\n"
                chan?.close()
                continue
            }
            out += "  已打开，先静听 1.5s…\n"
            pump(1.5) { false }
            if p.rx.isEmpty { out += "  静听期间无数据\n" } else { out += "  静听收到：\(mibudsHex(p.rx))\n" }
            if sendMiwear {
                var ch16 = [UInt8](); for _ in 0..<16 { ch16.append(UInt8.random(in: 0...255)) }
                let pkt = Pkt(opcode: Op.authCheck.rawValue, isCommand: true, expectsResponse: true,
                              seq: 0, status: 0, data: [0x01] + ch16).encode()
                out += "  发送 miwear authCheck：\(mibudsHex(pkt))\n"
                p.rx.removeAll()
                _ = pkt.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> IOReturn in
                    p.channel?.writeAsync(UnsafeMutableRawPointer(mutating: raw.baseAddress),
                                          length: UInt16(pkt.count), refcon: nil) ?? kIOReturnError
                }
                pump(seconds) { false }
                out += p.rx.isEmpty ? "  无回应\n" : "  回应：\(mibudsHex(p.rx))\n"
            } else {
                pump(seconds) { false }
                out += p.rx.isEmpty ? "  \(Int(seconds))s 内无主动数据\n" : "  收到：\(mibudsHex(p.rx))\n"
            }
            p.channel?.close()
        } else {
            chan?.close()
        }
    }
    try? out.write(toFile: "/tmp/mibuds_probe.txt", atomically: true, encoding: .utf8)
}

// MARK: - 界面截图（README 用）

/// 把弹窗内容渲染成 PNG。背景自己画成圆角色块：真实弹窗用的是
/// NSVisualEffectView 材质，离屏渲染拿不到材质，画出来会是透明/灰块。
func mibudsRenderScreenshots(into dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    struct Shot {
        let file: String
        let name: String
        let firmware: String
        let left: Batt
        let right: Batt
        let box: Batt
        let mode: NoiseMode
        let state: LinkState
        let system: Int?
    }

    let shots: [Shot] = [
        Shot(file: "panel-ready", name: "REDMI Buds 8", firmware: "1.2.1.8",
             left: Batt(level: 84, charging: false), right: Batt(level: 82, charging: false),
             box: Batt(level: 100, charging: true), mode: .anc, state: .ready, system: nil),
        Shot(file: "panel-blocked", name: "Redmi Buds 5 Pro Gaming", firmware: "1.0.0",
             left: .unknown, right: .unknown, box: .unknown,
             mode: .off, state: .blocked, system: 76),
    ]

    let size = NSSize(width: PanelView.width, height: PanelView.height)
    let scale: CGFloat = 2

    for s in shots {
        for dark in [false, true] {
            let link = BudsLink()
            link.seedForPreview(name: s.name, firmware: s.firmware, left: s.left, right: s.right,
                                caseB: s.box, mode: s.mode, state: s.state, systemLevel: s.system)

            let card = PanelView()
            card.frame = NSRect(origin: .zero, size: size)
            card.layoutSubtreeIfNeeded()
            card.reload(link: link, launchAtLogin: true)

            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            // 动态色（labelColor 之类）是按视图自身的 effectiveAppearance 解析的，
            // 子视图必须在绘制前就把外观设好，否则深色底上会画出一片黑字
            card.appearance = appearance
            let fill = dark
                ? NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1)
                : NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1)

            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                             pixelsWide: Int(size.width * scale),
                                             pixelsHigh: Int(size.height * scale),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                             isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            // size 必须在建 context 之前设好：context 按 pixels/points 的比例做缩放，
            // 设晚了就是 1x 绘制，图会缩在左下角
            rep.size = size
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { continue }

            // 自己拼一张图：圆角底板 → 裁剪后画内容 → 补一圈描边。
            // 不依赖 cacheDisplay，因为它会连窗口底色一起抓，圆角外永远是实心的
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            appearance.performAsCurrentDrawingAppearance {
                let rect = NSRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
                let clip = NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18)
                fill.setFill()
                clip.fill()

                NSGraphicsContext.saveGraphicsState()
                clip.addClip()
                card.displayIgnoringOpacity(card.bounds, in: ctx)
                NSGraphicsContext.restoreGraphicsState()

                NSColor.separatorColor.setStroke()
                clip.lineWidth = 1
                clip.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()

            let path = "\(dir)/\(s.file)\(dark ? "-dark" : "").png"
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}
