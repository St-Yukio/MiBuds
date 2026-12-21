// MiBuds — RFCOMM 链路：抢通道、SAFER+ 认证、心跳轮询、降级判断
// 一副耳机一个控制端，通道号按机型不同（见 ControlChannelQuery）

import Cocoa
import IOBluetooth

// MARK: - 链路

final class BudsLink: NSObject, IOBluetoothRFCOMMChannelDelegate {
    /// 可用环境变量强制指定设备：MIBUDS_MAC=aa-bb-cc-dd-ee-ff
    static let overrideMAC = ProcessInfo.processInfo.environment["MIBUDS_MAC"]

    /// 轮换池的准入条件是「三件事同时成立」：
    /// 1. 在系统里配对过；2. 是本 App 支持的小米/红米（别的品牌走不通这套私有协议）；
    /// 3. **此刻确实和这台 Mac 连着**（`isConnected()`）。
    ///
    /// 只满足前两条、但没连上的设备一律不进池：对它们开 RFCOMM 只会一直超时
    /// （每次白等 8 秒），还会在蓝牙栈里堆挂起的打开请求，慢慢把整机蓝牙拖慢。
    /// 它们等自己连上之后，下一轮 tick 自然会进池。
    static func candidates() -> [IOBluetoothDevice] {
        var pool: [IOBluetoothDevice] = []
        func admit(_ d: IOBluetoothDevice) {
            guard d.isConnected() else { return }
            guard !pool.contains(where: { $0.addressString == d.addressString }) else { return }
            pool.append(d)
        }
        if let m = overrideMAC, let d = IOBluetoothDevice(addressString: m) { admit(d) }
        if let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for d in paired {
                let n = (d.name ?? "").uppercased()
                guard n.contains("REDMI") || n.contains("XIAOMI") else { continue }
                admit(d)
            }
        }
        return pool
    }

    private(set) var connected = false
    private(set) var authed = false
    private(set) var name = ""
    /// 未识别时不写死型号：这类 App 支持的不止一副耳机
    var displayName: String { name.isEmpty ? "未识别耳机" : name }
    private(set) var firmware = ""
    private(set) var left = Batt.unknown
    private(set) var right = Batt.unknown
    private(set) var caseB = Batt.unknown
    private(set) var mode: NoiseMode = .off
    private(set) var state: LinkState = .offline
    /// 系统蓝牙层给出的合并电量（分不出左右/盒），控制通道被占用时用它兜底
    private(set) var systemLevel: Int?
    var onChange: (() -> Void)?

    /// 手动刷新的一次性回调：界面要靠它告诉用户「刷完了 / 没刷成」。
    /// 之前点刷新只是把请求丢出去，没有任何完成信号，看起来就像按了个死按钮
    private var refreshDone: ((Bool) -> Void)?
    private var refreshDeadline: Date?

    /// 仅供截图 / 界面预览：不碰蓝牙，直接把界面要显示的那几个字段灌进去
    func seedForPreview(name: String, firmware: String = "", left: Batt = .unknown,
                        right: Batt = .unknown, caseB: Batt = .unknown,
                        mode: NoiseMode = .off, state: LinkState = .ready,
                        systemLevel: Int? = nil) {
        self.name = name
        self.firmware = firmware
        self.left = left
        self.right = right
        self.caseB = caseB
        self.mode = mode
        self.state = state
        self.systemLevel = systemLevel
    }

    /// 充电盒电量记忆：合盖后耳机报 0/未知，用最近一次有效读数兜底（仅在连接期间生效）
    private static let caseKey = "MiBuds.lastCaseLevel"

    /// 各机型的控制通道号缓存（MAC -> RFCOMM channel），只在首次连接时查一次 SDP
    private static var channelCache: [String: BluetoothRFCOMMChannelID] = [:]
    private var channelQueries: [ControlChannelQuery] = []
    private var channelResolving = false

    /// 系统级蓝牙连接事件：任意设备连上时回调，用来在耳机上线的瞬间触发探测，
    /// 不必等 4 秒一次的轮询（轮询保留作兜底）
    private var connectNote: IOBluetoothUserNotification?
    /// 当前设备的断连事件：蓝牙链路一断就收尾，不必等 30 秒一次的连接复查兜底
    private var disconnectNote: IOBluetoothUserNotification?
    /// 同一次连接可能连发多条事件（各 profile 各一条），1 秒内只探测一次
    private var lastConnectKick = Date.distantPast

    override init() {
        super.init()
        // 启动时不回填记忆值：未连接状态不该显示上一次的电量
    }

    private var channel: IOBluetoothRFCOMMChannel?
    private var device: IOBluetoothDevice?
    private var buf: [UInt8] = []
    private var seq: UInt8 = 0
    private var myChallenge: [UInt8] = []
    private var retryTimer: Timer?
    private var pollTimer: Timer?
    private var openDeadline: Date?
    private var attemptAt: Date?
    private var fails = 0
    private var candidateIndex = 0
    private var loggedCandidate = -1
    private var lastSysPoll = Date.distantPast
    private var lastLinkCheck = Date.distantPast
    private var lastPoke = Date.distantPast
    private var enumerating = false
    private var timeouts = 0
    private var lastTickAt = Date()
    private var showLinking = false

    func start() {
        fputs("", fopen(LOG_PATH, "w"))   // 清空日志
        log("=== MiBuds 启动 ===")
        registerConnectEvent()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(retryTimer!, forMode: .common)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.authed {
                self.request(.getInfo, [0xFF, 0xFF, 0xFF, 0xFF])
                self.request(.runInfo, [0xFF, 0xFF, 0xFF, 0xFF])
            } else {
                // 降级态：只读本进程缓存（便宜）——子进程实时读交给 60/30 秒轮询控制
                let before = self.systemLevel
                self.refreshSystemLevel()
                if before != self.systemLevel { self.onChange?() }
            }
        }
        RunLoop.main.add(pollTimer!, forMode: .common)
        showLinking = true
        tick()
    }

    // MARK: 连接事件（系统通知）

    /// 注册「任意蓝牙设备已连接」的事件通知。
    /// 类方法版本对所有设备生效，回调接收两个参数：通知对象与刚连上的设备。
    /// 收到后先按设备名过滤，再立即触发一次探测；回调线程不保证，统一派回主队列处理。
    private func registerConnectEvent() {
        connectNote = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(bluetoothDeviceConnected(_:_:)))
        if connectNote != nil {
            log("已注册蓝牙连接事件（耳机连上即探测）")
        } else {
            log("蓝牙连接事件注册失败，退回 4s 轮询")
        }
    }

    @objc private func bluetoothDeviceConnected(_ note: IOBluetoothUserNotification?,
                                                _ device: IOBluetoothDevice?) {
        guard let device else { return }
        let n = (device.name ?? "").uppercased()
        guard n.contains("REDMI") || n.contains("XIAOMI") else { return }
        log("蓝牙连接事件：\(device.name ?? "?")，准备立即探测")
        // 事件偶尔早于 isConnected() 状态刷新到达，先稍等，再最多补两次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.kickAfterConnect(device, attempt: 0)
        }
    }

    private func kickAfterConnect(_ device: IOBluetoothDevice, attempt: Int) {
        guard state != .ready, state != .blocked else { return }
        guard device.isConnected() else {
            if attempt < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.kickAfterConnect(device, attempt: attempt + 1)
                }
            }
            return
        }
        // 同一次连接会按 profile 连发多条事件，1 秒内只处理一次
        guard Date().timeIntervalSince(lastConnectKick) > 1.0 else { return }
        lastConnectKick = Date()
        log("\(device.name ?? "?") 已连接，跳过等待立即探测")
        openDeadline = nil          // 清掉退避等待
        lastTickAt = Date()         // 防止下一轮轮询误报主线程卡顿
        tick()
    }

    /// 给当前设备登记断连事件。蓝牙链路一断就立即收尾，
    /// 2 秒一次的连接复查保留作兜底（事件不保证每次都送达）。
    private func registerDisconnectEvent(_ dev: IOBluetoothDevice) {
        disconnectNote?.unregister()
        disconnectNote = dev.register(
            forDisconnectNotification: self,
            selector: #selector(bluetoothDeviceDisconnected(_:_:)))
    }

    @objc private func bluetoothDeviceDisconnected(_ note: IOBluetoothUserNotification?,
                                                   _ device: IOBluetoothDevice?) {
        guard let device else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let cur = self.device, cur.addressString == device.addressString else { return }
            // 可能只是某条 profile 断开（如 A2DP），ACL 还在就交给连接复查处理
            guard !device.isConnected() else { return }
            log("蓝牙断开事件：\(device.name ?? "?")，立即收尾")
            self.teardown()
        }
    }

    func reconnect(onDone: ((Bool) -> Void)? = nil) {
        // 耳机本身还连着的时候（降级态点「刷新」最常见）只重开控制通道：
        // 不 teardown，否则状态变 offline、名字和电量被清空、菜单栏图标收起又弹出，
        // 看起来就像 App 重启了一次
        if let d = device, d.isConnected() {
            log("手动刷新（设备仍在线，只重开控制通道）")
            softReopen()
            armRefresh(onDone, within: 12)
            return
        }
        log("手动重连")
        teardown()
        openDeadline = nil
        showLinking = true
        armRefresh(onDone, within: 12)
        tick()
    }

    // MARK: 手动刷新的完成信号

    /// 记下一次手动刷新，`seconds` 内没拿到应答就算失败（否则按钮会永远停在「刷新中」）
    private func armRefresh(_ cb: ((Bool) -> Void)?, within seconds: TimeInterval) {
        guard let cb else { return }
        refreshDone = cb
        refreshDeadline = Date().addingTimeInterval(seconds)
    }

    /// 一次性收尾：回调只走一次，之后清空，避免后续心跳串台报「已刷新」
    private func finishRefresh(_ ok: Bool) {
        guard let cb = refreshDone else { return }
        refreshDone = nil
        refreshDeadline = nil
        log("手动刷新结束 \(ok ? "成功" : "失败")")
        DispatchQueue.main.async { cb(ok) }
    }

    /// 保留界面状态，只把控制通道拆掉重新抢一次
    private func softReopen() {        channel?.close()
        channel = nil
        buf.removeAll()
        connected = false
        authed = false
        attemptAt = nil
        openDeadline = nil
        tick()
    }

    private func tick() {
        // 定时器本该 4 秒一跳；错过好几拍说明主线程被 IOBluetooth 之类卡住过
        let now = Date()
        let gap = now.timeIntervalSince(lastTickAt)
        lastTickAt = now
        if gap > 12 { log("主线程卡顿约 \(Int(gap))s（定时器被阻塞）") }

        // 断开兜底：正常由系统断连事件立即收尾，这里只做低频复查，
        // 防止事件丢失后界面一直挂着上一次的电量
        if state == .ready || state == .blocked, Date().timeIntervalSince(lastLinkCheck) > 30 {
            lastLinkCheck = Date()
            verifyLinkAlive()
        }

        // 手动刷新的兜底超时：放在 `guard !connected` 之前，
        // 否则 ready 态（通道占着、tick 早退）永远等不到收尾
        if let d = refreshDeadline, Date() > d {
            log("手动刷新超时未收到应答")
            finishRefresh(false)
        }

        guard !connected else { return }

        // 降级态下，系统电量也会变（耳机在放歌/充电），按需悄悄对齐：
        // 有读数时 60 秒一次（省电、少打扰蓝牙栈），读不到时 30 秒一次（尽快补上）
        if state == .blocked { pollSystemLevelIfDue() }

        // 正在打开通道：给 8 秒宽限。手机独占 miwear 时 openRFCOMMChannelAsync
        // 既不返回错误也不回调，只能靠超时判定「被占用」
        if let a = attemptAt {
            let waited = Date().timeIntervalSince(a)
            if waited < 8 { return }
            attemptAt = nil
            timeouts += 1
            let dev = device
            let linkUp = dev?.isConnected() ?? false
            log("打开通道超时 \(Int(waited))s，判定为被占用")
            // 这里只读本进程缓存，不额外起子进程：节奏统一交给 60/30 秒的轮询
            let before = systemLevel
            refreshSystemLevel()
            if before != systemLevel { onChange?() }
            setState(linkUp ? .blocked : .offline)
            // 通道抢不到时，贴着系统读数也算「刷新过了」：降级态本来就是看这个数
            if refreshDone != nil {
                if linkUp { syncSystemLevel() }
                finishRefresh(linkUp)
            }
            if let d = dev { scheduleRetry(d) }
            return
        }

        if let d = openDeadline, Date() < d { return }

        // 设备枚举放在后台：IOBluetooth 的 pairedDevices 在蓝牙栈忙时会卡住几秒，
        // 这段要是跑在主线程，菜单栏点击就没反应了（表现为「假死」）
        guard !enumerating else { return }
        enumerating = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = Self.candidates()
            DispatchQueue.main.async {
                guard let self else { return }
                self.enumerating = false
                self.attemptOpen(list)
            }
        }
    }

    private func attemptOpen(_ list: [IOBluetoothDevice]) {
        guard !connected, attemptAt == nil else { return }
        guard !list.isEmpty else {
            if state != .offline {
                setState(.offline)
                log("没有已连接的小米/红米耳机（配对了但没连上的不算），等待连接")
            }
            return
        }
        let dev = list[candidateIndex % list.count]
        // 池子是在后台线程枚举出来的，回到主线程这一瞬设备可能已经掉了。
        // 对已断开的设备开通道必然等满 8 秒超时，所以这里再确认一次连接态。
        guard dev.isConnected() else {
            candidateIndex += 1
            log("\(dev.name ?? "?") 已断开，跳过（未连接不进轮换池）")
            return
        }
        if loggedCandidate != candidateIndex {
            loggedCandidate = candidateIndex
            log("候选设备：\(dev.name ?? "?") (\(dev.addressString ?? "?"))")
        }
        device = dev
        registerDisconnectEvent(dev)
        if let n = dev.name, !n.isEmpty { name = n }
        // 只有首次启动 / 手动点重连时才显示「正在连接」；
        // 后台自动重试保持静默，否则界面会每十几秒在「连接中」和「未连接」之间跳一次
        if showLinking {
            showLinking = false
            setState(.linking)
        }
        // 控制通道号不是所有机型都一样的：REDMI Buds 8 的 miwear 服务在 ch28，
        // Redmi Buds 5 Pro Gaming 把同一个协议挂在 ch24（SDP 里叫 xiaoai）。
        // 写死 28 的后果是对着不存在的通道干等 8 秒，然后被误判成「被手机占用」——
        // 手机蓝牙关掉也照样打不开。所以按 SDP 记录现查现用。
        guard !channelResolving else { return }
        channelResolving = true
        controlChannel(for: dev) { [weak self] chid in
            guard let self else { return }
            self.channelResolving = false
            // 查询期间设备可能已经走了，或者已被别的路径接管
            guard self.device?.addressString == dev.addressString, dev.isConnected() else { return }
            self.attemptAt = Date()
            var rf: IOBluetoothRFCOMMChannel?
            let r = dev.openRFCOMMChannelAsync(&rf, withChannelID: chid, delegate: self)
            if r != kIOReturnSuccess {
                self.attemptAt = nil
                self.scheduleRetry(dev)
            }
        }
    }

    /// 查这副耳机的 miwear 控制通道号（按 MAC 缓存，只在首次连接时查一次 SDP）
    private func controlChannel(for dev: IOBluetoothDevice,
                                then: @escaping (BluetoothRFCOMMChannelID) -> Void) {
        let mac = dev.addressString ?? ""
        if let c = Self.channelCache[mac] { then(c); return }
        var query: ControlChannelQuery!
        query = ControlChannelQuery(device: dev) { [weak self] found in
            guard let self else { return }
            self.channelQueries.removeAll { $0 === query }
            if let found {
                Self.channelCache[mac] = found
                log("\(dev.name ?? "?") 控制通道 = ch\(found)（来自 SDP）")
            } else {
                log("\(dev.name ?? "?") 的 SDP 里没找到 miwear/xiaoai，退回 ch28 试一次")
            }
            then(found ?? 28)
        }
        channelQueries.append(query)
        let r = dev.performSDPQuery(query)
        if r != kIOReturnSuccess { query.finish(nil) }
        // SDP 偶尔不回调：3 秒后按「没查到」处理，退回默认通道
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { query.finish(nil) }
    }

    /// 连接状态复查：一次判死不算数，半秒后再确认一次才拆界面
    private func verifyLinkAlive() {
        guard device?.isConnected() == false else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.state == .ready || self.state == .blocked else { return }
            guard self.device?.isConnected() == false else { return }
            log("设备已断开（连接状态复查）")
            self.teardown()
        }
    }

    private func setState(_ s: LinkState) {
        guard state != s else { return }
        state = s
        if s == .ready { systemLevel = nil }
        log("状态 -> \(s)")
        DispatchQueue.main.async { self.onChange?() }
    }

    /// 读系统蓝牙层的合并电量（batteryPercentSingle，UInt8，0 视为未知）。
    /// 控制通道被占用时，这是唯一还能拿到的电量。
    /// 直接从某个 IOBluetoothDevice 实例上抠 batteryPercentSingle 的原始值（0 表示没有）
    func rawBattery(_ d: IOBluetoothDevice?) -> Int {
        guard let d else { return -1 }
        let sel = NSSelectorFromString("batteryPercentSingle")
        guard let m = class_getInstanceMethod(IOBluetoothDevice.self, sel),
              let encPtr = method_getTypeEncoding(m) else { return -1 }
        let enc = String(cString: encPtr)
        let imp = method_getImplementation(m)
        if enc.hasPrefix("C") {
            return Int(unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> UInt8).self)(d, sel))
        } else if enc.hasPrefix("d") {
            return Int(unsafeBitCast(imp, to: (@convention(c) (AnyObject, Selector) -> Double).self)(d, sel))
        }
        return -1
    }

    /// 收下一个读数：0/异常值不动已有值（蓝牙守护进程补报告要几十秒）
    private func applyBattery(_ v: Int) {
        guard (1...100).contains(v) else { return }
        if systemLevel != v { log("系统电量 -> \(v)%") }
        systemLevel = v
    }

    /// 读一次系统电量（同步、复用当前对象）——只在确实需要立刻拿值的地方用
    func refreshSystemLevel() {
        guard device != nil else { systemLevel = nil; return }
        applyBattery(rawBattery(device))
    }

    /// 降级态取电量：**每次都新建一个 IOBluetoothDevice 再读**。
    /// 一直复用启动时那个对象，读数会冻在第一次拿到的值上（系统面板变了也不变），
    /// 这正是「只有重启 App 才会更新」的原因。新建对象/重新枚举才会重新问系统。
    func refreshSystemLevelFresh() {
        guard let addr = device?.addressString else { systemLevel = nil; return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            // 优先让子进程读（新进程 = 实时值），失败再退回本进程缓存
            let v = mibudsBatteryFromChild(mac: addr) ?? self.rawBattery(self.device)
            DispatchQueue.main.async {
                let before = self.systemLevel
                self.applyBattery(v)
                if before != self.systemLevel { self.onChange?() }
            }
        }
    }

    /// 降级态下的电量轮询节奏：已经有读数就 60 秒一次，一直没有就 30 秒一次。
    /// 只读系统缓存，不动链路，所以缓存本身就是唯一来源——节奏要跟着「有没有读数」变。
    private var sysPollInterval: TimeInterval { systemLevel == nil ? 30 : 60 }

    private func pollSystemLevelIfDue() {
        guard Date().timeIntervalSince(lastSysPoll) > sysPollInterval else { return }
        lastSysPoll = Date()
        syncSystemLevel()
    }

    /// 取一次系统电量：先让蓝牙守护进程去问耳机，再读缓存。
    /// 顺序很关键——`batteryPercentSingle` 读的是设备对象里缓存的报告，
    /// 只有「要过一次」才会更新；只读不要的话，数字会永远停在第一次拿到的值
    /// （表现就是「系统电量变了，App 不动」）。
    private func syncSystemLevel() {
        pokeBattery()
        refreshSystemLevelFresh()
    }

    /// 敲一下蓝牙守护进程，让它去问耳机要电量。
    /// batteryPercentSingle 读的是缓存，刚连上/被手机占用时经常是 0，
    /// 调用这个私有方法后系统才会补一次报告（不碰音频链路）。
    private func pokeBattery() {
        guard Date().timeIntervalSince(lastPoke) > 20, let d = device else { return }
        lastPoke = Date()
        let sel = NSSelectorFromString("batteryLevel:")
        guard let m = class_getInstanceMethod(IOBluetoothDevice.self, sel) else { return }
        typealias CB = @convention(block) (UnsafeRawPointer?) -> Void
        let blk: CB = { _ in }
        typealias F = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(d, sel, blk as AnyObject)
        log("已请求系统刷新电量")
    }

    /// 退避重试：链路还在（在放歌）时绝不断开，只在完全没连上时才重置基带
    private func scheduleRetry(_ dev: IOBluetoothDevice) {
        attemptAt = nil
        fails += 1
        if fails % 2 == 0 { candidateIndex += 1 }
        // 被占用时没必要频繁试探；真连上后 4s 一档就够
        // 连续超时说明这把椅子一直有人坐，别每十几秒就去敲一次门——
        // 每次超时都会在蓝牙栈里留下一个挂起的打开请求，堆多了会让整机蓝牙变慢
        let wait: Double
        if dev.isConnected() {
            wait = timeouts >= 3 ? 45.0 : min(12.0 * Double(fails), 20.0)
        } else {
            wait = min(4.0 * Double(fails), 30.0)
        }
        openDeadline = Date().addingTimeInterval(wait)
        if dev.isConnected() {
            refreshSystemLevel()
            setState(.blocked)
            log("miwear 被占用（手机\u{300C}小米耳机\u{300D}在跑？），\(Int(wait))s 后重试，不打断音频")
        } else {
            setState(.offline)
            log("耳机未连接（第 \(fails) 次），\(Int(wait))s 后重试")
            // 不再主动 closeConnection/openConnection 去「叫醒」：
            // 这两个都是同步阻塞调用，会卡住主线程，也会把耳机从手机上抢下来；
            // 而且现在只有「已连接」的设备才会进入轮询，没连上就安静等它自己连过来
        }
        DispatchQueue.main.async { self.onChange?() }
    }

    private func teardown() {
        disconnectNote?.unregister()
        disconnectNote = nil
        channel?.close()
        channel = nil
        buf.removeAll()
        connected = false
        authed = false
        attemptAt = nil
        systemLevel = nil
        // 断开后不再持有设备引用：省得后续重试/读电量还盯着一个已经不在线的设备
        device = nil
        // 电量与型号都是「连上才知道」的信息，未连接时不该继续显示上一次的
        left = .unknown
        right = .unknown
        caseB = .unknown
        name = ""
        state = .offline
        finishRefresh(false)
        DispatchQueue.main.async { self.onChange?() }
    }

    // MARK: 发送
    private func nextSeq() -> UInt8 { defer { seq &+= 1 }; return seq }

    private func write(_ p: Pkt) {
        guard let ch = channel else { return }
        let bytes = p.encode()
        let n = bytes.count
        _ = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> IOReturn in
            ch.writeAsync(UnsafeMutableRawPointer(mutating: raw.baseAddress), length: UInt16(n), refcon: nil)
        }
    }

    private func request(_ op: Op, _ data: [UInt8]) {
        write(Pkt(opcode: op.rawValue, isCommand: true, expectsResponse: true,
                  seq: nextSeq(), status: 0, data: data))
    }

    private func reply(_ p: Pkt, _ data: [UInt8] = [], status: UInt8 = 0) {
        write(Pkt(opcode: p.opcode, isCommand: false, expectsResponse: false,
                  seq: p.seq, status: status, data: data))
    }

    // MARK: 对外操作
    func setMode(_ m: NoiseMode) {
        guard authed else { log("未认证，忽略切换"); return }
        log("设置降噪模式 -> \(m.title)")
        let cfg: [UInt8] = [0x04, 0x00, 0x0B, m.rawValue, m.level]   // len=4, type=11
        request(.setConfig, cfg)
        mode = m
        log("模式已请求 -> \(m.title)")
        DispatchQueue.main.async { self.onChange?() }
    }

    func refreshNow(onDone: ((Bool) -> Void)? = nil) {
        guard authed else {
            // 认证还没过：请求发不出去，直接当作这一次没刷成
            if let cb = onDone { DispatchQueue.main.async { cb(false) } }
            return
        }
        armRefresh(onDone, within: 4)
        request(.getInfo, [0xFF, 0xFF, 0xFF, 0xFF])
        request(.runInfo, [0xFF, 0xFF, 0xFF, 0xFF])
        request(.getConfig, [0x00, 0x0B])
    }

    // MARK: RFCOMM 回调
    func rfcommChannelOpenComplete(_ ch: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        guard error == kIOReturnSuccess else {
            log("通道打开失败 \(error)")
            if let d = device { scheduleRetry(d) }
            return
        }
        log("通道已打开，开始认证")
        attemptAt = nil
        fails = 0
        timeouts = 0
        channel = ch
        buf.removeAll()
        connected = true
        seq = 0
        openDeadline = nil
        myChallenge = (0..<16).map { _ in UInt8.random(in: 0...255) }
        request(.authCheck, [0x01] + myChallenge)
        DispatchQueue.main.async { self.onChange?() }
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data p: UnsafeMutableRawPointer!, length n: Int) {
        let b = [UInt8](UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: n))
        buf += b
        parse()
    }

    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        log("通道断开")
        teardown()
    }

    private func parse() {
        while true {
            guard let start = buf.firstIndex(of: 0xFE) else { buf.removeAll(); return }
            if start > 0 { buf.removeFirst(start) }
            guard buf.count >= 7 else { return }
            guard buf[1] == 0xDC, buf[2] == 0xBA else { buf.removeFirst(); continue }
            let len = Int(buf[5]) << 8 | Int(buf[6])
            let end = 7 + len
            guard buf.count >= end + 1 else { return }
            guard buf[end] == TAIL else { buf.removeFirst(); continue }
            let f = Array(buf[3..<end])
            buf.removeFirst(end + 1)
            handle(f)
        }
    }

    private func handle(_ f: [UInt8]) {
        let flags = f[0], opcode = f[1]
        let len = Int(f[2]) << 8 | Int(f[3])
        let body = Array(f[4..<(4 + len)])
        var p = Pkt(opcode: opcode, isCommand: (flags & 0x80) != 0,
                    expectsResponse: (flags & 0x40) != 0, seq: 0, status: 0, data: [])
        if !body.isEmpty {
            if p.isCommand { p.seq = body[0]; p.data = Array(body.dropFirst()) }
            else {
                p.status = body[0]
                p.seq = body.count > 1 ? body[1] : 0
                p.data = body.count > 2 ? Array(body.dropFirst(2)) : []
            }
        }

        switch (p.opcode, p.isCommand) {
        case (Op.authCheck.rawValue, false):
            let expect = Safer.e21(myChallenge)
            let got = Array(p.data.dropFirst())
            log("认证校验 \(got == expect ? "MATCH" : "MISMATCH")")
            write(Pkt(opcode: Op.authCalc.rawValue, isCommand: true, expectsResponse: true,
                      seq: nextSeq(), status: 0, data: [0x01, 0x00]))

        case (Op.authCheck.rawValue, true):
            let challenge = Array(p.data.dropFirst())
            reply(p, [0x01] + Safer.e21(challenge))

        case (Op.authCalc.rawValue, true), (Op.authCalc.rawValue, false):
            reply(p)
            if !authed {
                authed = true
                log("认证完成")
                DispatchQueue.main.async {
                    self.setState(.ready)
                    self.onChange?()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.refreshNow() }
            }

        case (Op.getInfo.rawValue, false):
            for (t, v) in tlvs(p.data) {
                if t == 0 { name = String(decoding: v, as: UTF8.self) }
                if t == 1, v.count >= 2 {
                    firmware = "\(v[0] >> 4).\(v[0] & 15).\(v[1] >> 4).\(v[1] & 15)"
                }
                if t == 7 { applyBatteries(v) }
            }
            // 电量应答到了 = 这一次刷新拿到了新数据（手动刷新靠这个收尾）
            finishRefresh(true)
            DispatchQueue.main.async { self.onChange?() }

        case (Op.runInfo.rawValue, false):
            for (t, v) in tlvs(p.data) where t == 9 {
                if let m = NoiseMode(rawValue: v.first ?? 0) { mode = m }
            }
            DispatchQueue.main.async { self.onChange?() }

        case (Op.getConfig.rawValue, false):
            for (t, v) in configs(p.data) where t == 11 {
                if let m = NoiseMode(rawValue: v.first ?? 0) { mode = m }
            }
            DispatchQueue.main.async { self.onChange?() }

        case (Op.notifyConfig.rawValue, true):
            for (t, v) in configs(p.data) {
                if t == 11, let m = NoiseMode(rawValue: v.first ?? 0) {
                    log("耳机上报降噪模式 \(m.title)")
                    mode = m
                }
            }
            reply(p)
            DispatchQueue.main.async { self.onChange?() }

        case (Op.report.rawValue, true):
            for (t, v) in tlvs(p.data) where t == 0 { applyBatteries(v) }
            reply(p)
            DispatchQueue.main.async { self.onChange?() }

        default:
            if p.isCommand && p.expectsResponse { reply(p) }
        }
    }

    private func applyBatteries(_ v: [UInt8]) {
        func parse(_ b: UInt8) -> Batt {
            b == 0xFF ? .unknown : Batt(level: Int(b & 0x7F), charging: b & 0x80 != 0)
        }
        if v.count > 0 { left = parse(v[0]) }
        if v.count > 1 { right = parse(v[1]) }
        if v.count > 2 {
            let now = parse(v[2])
            // 合盖后耳机会把充电盒报成 0 / 未知，此时沿用最近一次的有效读数，避免显示 0%
            if let lv = now.level, lv > 0 {
                caseB = now
                UserDefaults.standard.set(lv, forKey: Self.caseKey)
            } else {
                let saved = UserDefaults.standard.integer(forKey: Self.caseKey)
                // 旧值只保留电量，不再声称「充电中」——那是上一次连接时的状态
                caseB = saved > 0 ? Batt(level: saved, charging: false) : now
            }
        }
        log("电量 左=\(left.level.map(String.init) ?? "-") 右=\(right.level.map(String.init) ?? "-") 盒=\(caseB.level.map(String.init) ?? "-")\(caseB.charging ? "(充)" : "")")
    }

    private func tlvs(_ d: [UInt8]) -> [(UInt8, [UInt8])] {
        var out: [(UInt8, [UInt8])] = []; var i = 0
        while i + 1 < d.count {
            let n = Int(d[i])
            if n == 0 || i + 1 + n > d.count { break }
            out.append((d[i + 1], Array(d[(i + 2)..<(i + 1 + n)])))
            i += 1 + n
        }
        return out
    }

    private func configs(_ d: [UInt8]) -> [(Int, [UInt8])] {
        var out: [(Int, [UInt8])] = []; var i = 0
        while i < d.count {
            let n = Int(d[i])
            if n < 2 || i + 1 + n > d.count { break }
            out.append((Int(d[i + 1]) << 8 | Int(d[i + 2]), Array(d[(i + 3)..<(i + 1 + n)])))
            i += 1 + n
        }
        return out
    }
}

// MARK: - SDP 查控制通道

/// 异步做一次 SDP 查询，从服务记录里挑出 miwear 系（miwear / xiaoai）的 RFCOMM 通道。
/// 各机型把同一条协议挂在不同的通道上，所以这个号只能问设备本身，不能写死。
final class ControlChannelQuery: NSObject {
    private let dev: IOBluetoothDevice
    private let done: (BluetoothRFCOMMChannelID?) -> Void
    private var fired = false

    init(device: IOBluetoothDevice, done: @escaping (BluetoothRFCOMMChannelID?) -> Void) {
        self.dev = device
        self.done = done
        super.init()
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        finish(Self.channel(in: device ?? dev))
    }

    static func channel(in d: IOBluetoothDevice) -> BluetoothRFCOMMChannelID? {
        let recs = (d.services ?? []).compactMap { $0 as? IOBluetoothSDPServiceRecord }
        var byName: [String: BluetoothRFCOMMChannelID] = [:]
        for rec in recs {
            var ch: BluetoothRFCOMMChannelID = 0
            guard rec.getRFCOMMChannelID(&ch) == kIOReturnSuccess else { continue }
            byName[(rec.getServiceName() ?? "").lowercased()] = ch
        }
        return byName["miwear"] ?? byName["xiaoai"]
    }

    func finish(_ ch: BluetoothRFCOMMChannelID?) {
        guard !fired else { return }
        fired = true
        DispatchQueue.main.async { self.done(ch) }
    }
}
