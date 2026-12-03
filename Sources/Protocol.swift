// MiBuds — 协议层：miwear 帧格式 / SAFER+ 认证 / 数据模型
// 帧结构见 docs/PROTOCOL.md

import Cocoa
import IOBluetooth
import ObjectiveC.runtime

let LOG_PATH = NSString(string: "~/Library/Logs/MiBuds.log").expandingTildeInPath
func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    let line = "[\(f.string(from: Date()))] \(s)\n"
    if let h = FileHandle(forWritingAtPath: LOG_PATH) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        try? line.write(toFile: LOG_PATH, atomically: true, encoding: .utf8)
    }
}

// MARK: - SAFER+ E21

enum Safer {
    static let exp: [Int] = {
        var e = [Int](repeating: 0, count: 256); var v = 1
        for i in 0..<256 { e[i] = v & 0xFF; v = (v * 45) % 257 }
        return e
    }()
    static let logT: [Int] = {
        var l = [Int](repeating: 0, count: 256)
        for i in 0..<256 { l[exp[i]] = i }
        return l
    }()
    static let xorPos: [Bool] = (0..<16).map { [0, 3, 4, 7, 8, 11, 12, 15].contains($0) }
    static let shuffle = [8, 11, 12, 15, 2, 1, 6, 5, 10, 9, 14, 13, 0, 7, 4, 3]

    static func keySchedule(_ key: [UInt8]) -> [[Int]] {
        var k = key.map { Int($0) }
        k.append(0)
        for b in key { k[16] ^= Int(b) }
        var sk: [[Int]] = [key.map { Int($0) }]
        for p in 2...17 {
            k = k.map { (($0 << 3) | ($0 >> 5)) & 0xFF }
            var sub = [Int](repeating: 0, count: 16)
            for i in 0..<16 {
                sub[i] = (k[(p - 1 + i) % 17] + exp[exp[(17 * p + i + 1) & 0xFF]]) & 0xFF
            }
            sk.append(sub)
        }
        return sk
    }
    static func mix(_ x: inout [Int], _ k: [Int], _ xorFirst: Bool) {
        for i in 0..<16 {
            if xorPos[i] == xorFirst { x[i] ^= k[i] } else { x[i] = (x[i] + k[i]) & 0xFF }
        }
    }
    static func pht(_ x: [Int]) -> [Int] {
        var out = [Int](repeating: 0, count: 16); var i = 0
        while i < 16 {
            let a = x[i], b = x[i + 1]
            out[i] = (2 * a + b) & 0xFF; out[i + 1] = (a + b) & 0xFF; i += 2
        }
        return out
    }
    static func ar(_ key: [UInt8], _ data: [UInt8], prime: Bool) -> [UInt8] {
        let sk = keySchedule(key)
        var x = data.map { Int($0) }
        let original = x
        for r in 0..<8 {
            if prime && r == 2 { mix(&x, original, true) }
            mix(&x, sk[2 * r], true)
            for i in 0..<16 { x[i] = xorPos[i] ? exp[x[i]] : logT[x[i]] }
            mix(&x, sk[2 * r + 1], false)
            x = pht(x)
            for _ in 0..<3 { x = pht(shuffle.map { x[$0] }) }
        }
        mix(&x, sk[16], true)
        return x.map { UInt8($0 & 0xFF) }
    }
    static func e21(_ rand: [UInt8]) -> [UInt8] {
        var key = rand; key[15] ^= 6
        let addr: [UInt8] = [0x11, 0x22, 0x33, 0x33, 0x22, 0x11]
        return ar(key, (0..<16).map { addr[$0 % 6] }, prime: true)
    }
}

// MARK: - 帧

let HEAD: [UInt8] = [0xFE, 0xDC, 0xBA]
let TAIL: UInt8 = 0xEF

struct Pkt {
    var opcode: UInt8
    var isCommand: Bool
    var expectsResponse: Bool
    var seq: UInt8
    var status: UInt8
    var data: [UInt8]

    func encode() -> [UInt8] {
        var flags: UInt8 = isCommand ? 0x80 : 0
        if expectsResponse { flags |= 0x40 }
        flags |= 4                                   // role = earbuds app
        var body: [UInt8] = isCommand ? [seq] : [status, seq]
        body += data
        var f = HEAD
        f += [flags, opcode, UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)]
        f += body
        f.append(TAIL)
        return f
    }
}

enum Op: UInt8 {
    case getInfo = 0x02, setTarget = 0x08, runInfo = 0x09
    case report = 0x0E, authCheck = 0x50, authCalc = 0x51
    case setConfig = 0xF2, getConfig = 0xF3, notifyConfig = 0xF4
}

enum NoiseMode: UInt8 {
    case off = 0, anc = 1, transparency = 2
    var title: String {
        switch self {
        case .off: return "关闭"
        case .anc: return "降噪"
        case .transparency: return "通透"
        }
    }
    // 写入时第二字节：降噪档位=2，其余=0
    var level: UInt8 { self == .anc ? 2 : 0 }
}

struct Batt {
    var level: Int?
    var charging: Bool
    static let unknown = Batt(level: nil, charging: false)
}

/// 链路状态。耳机同时连手机和 Mac 时，miwear 控制通道会被手机独占，
/// 此时只能降级为「已连接但控制不可用」，不能当作未连接。
enum LinkState {
    case offline      // 这台 Mac 上没有可用的耳机
    case linking      // 通道已发起到认证完成之前
    case blocked      // 蓝牙连着，但控制通道被别的设备占用
    case ready        // 认证完成，功能齐全
}
