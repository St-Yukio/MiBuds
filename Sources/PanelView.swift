// MiBuds — 弹窗卡片：电量环 / 模式胶囊 / 面板布局

import Cocoa
import Carbon.HIToolbox
import ServiceManagement

// MARK: - 绘图工具

/// 按“屏幕视觉角度”画弧：0°=正右，90°=正上，角度增大为逆时针（视图已翻转，故 y 取反）
func visualArc(center: NSPoint, radius: CGFloat, from: CGFloat, to: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let steps = max(4, Int(abs(to - from) / 3))
    for i in 0...steps {
        let deg = from + (to - from) * CGFloat(i) / CGFloat(steps)
        let a = deg * .pi / 180
        let pt = NSPoint(x: center.x + radius * cos(a), y: center.y - radius * sin(a))
        if i == 0 { path.move(to: pt) } else { path.line(to: pt) }
    }
    return path
}

// MARK: - 电量环

final class BatteryRing: NSView {
    var caption = "" { didSet { needsDisplay = true } }
    var batt = Batt.unknown { didSet { needsDisplay = true; syncWave() } }
    var compact = false { didSet { needsDisplay = true } }
    /// 降级合并电量时用更大的数字
    var large = false { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    /// 电量配色：沿弧线在 绿→黄→红 之间连续插值，弧线末端（当前电量点）颜色随电量下降越来越红
    private func levelColor(_ level: CGFloat) -> NSColor {
        let l = min(max(level, 0), 100) / 100
        if l <= 0.5 {
            return NSColor.systemRed.blended(withFraction: l / 0.5, of: .systemYellow) ?? .systemRed
        }
        return NSColor.systemYellow.blended(withFraction: (l - 0.5) / 0.5, of: .systemGreen) ?? .systemGreen
    }

    /// 环内数字固定用前景色（深浅自适应），只保证可读；颜色语义全部交给弧线
    private var tint: NSColor {
        batt.level == nil ? .tertiaryLabelColor : .labelColor
    }

    // MARK: 充电呼吸

    private var waveTimer: Timer?
    private var wavePhase: CGFloat = 0     // 0→1 循环，驱动亮度呼吸

    private func syncWave() {
        let need = batt.charging && batt.level != nil
        if need, waveTimer == nil {
            waveTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                let sec = Date().timeIntervalSinceReferenceDate
                self.wavePhase = CGFloat(sec.truncatingRemainder(dividingBy: 2.2) / 2.2)
                if self.window?.isVisible == true { self.needsDisplay = true }
            }
            RunLoop.main.add(waveTimer!, forMode: .common)
        } else if !need, let t = waveTimer {
            t.invalidate()
            waveTimer = nil
            wavePhase = 0
            needsDisplay = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncWave()
    }

    private func arcPoint(_ center: NSPoint, _ radius: CGFloat, _ deg: CGFloat) -> NSPoint {
        let a = deg * .pi / 180
        return NSPoint(x: center.x + radius * cos(a), y: center.y - radius * sin(a))
    }

    /// 分段描边：每小段取该处对应的电量色。
    /// 首尾同色——弧线两端都落在当前电量色上，中段略微提亮，闭合出一条对称的柔和渐变
    private func strokeGradient(center: NSPoint, radius: CGFloat, from: CGFloat, to: CGFloat,
                                lineWidth lw: CGFloat, level: CGFloat) {
        let span = abs(to - from)
        let steps = max(16, Int(span / 2.5))
        let spread: CGFloat = 26          // 中段比两端“多出”多少电量，决定渐变幅度
        for i in 0..<steps {
            let t0 = CGFloat(i) / CGFloat(steps)
            let t1 = CGFloat(i + 1) / CGFloat(steps)
            let p = NSBezierPath()
            p.move(to: arcPoint(center, radius, from + (to - from) * t0))
            p.line(to: arcPoint(center, radius, from + (to - from) * t1))
            p.lineWidth = lw
            p.lineCapStyle = .round
            let tm = (t0 + t1) / 2
            let v = level + sin(.pi * tm) * spread
            levelColor(min(100, v)).setStroke()
            p.stroke()
        }
    }

    /// 充电标记 B（当前未启用，保留以便切回）：厚度波——弧线粗细沿弧线流动
    private func strokeThicknessWave(center: NSPoint, radius: CGFloat, from: CGFloat, to: CGFloat,
                                     lineWidth lw: CGFloat, phase: CGFloat, level: CGFloat) {
        let span = abs(to - from)
        let steps = max(32, Int(span / 1.5))
        let spread: CGFloat = 26           // 与 strokeGradient 一致：两端同色、中段提亮
        // 短弧上起伏会显得像“鼓包”，按弧长收敛振幅
        let amp: CGFloat = 0.22 * min(1, span / 170)
        for i in 0..<steps {
            let t0 = CGFloat(i) / CGFloat(steps)
            let t1 = CGFloat(i + 1) / CGFloat(steps)
            let tm = (t0 + t1) / 2
            let p = NSBezierPath()
            p.move(to: arcPoint(center, radius, from + (to - from) * t0))
            p.line(to: arcPoint(center, radius, from + (to - from) * t1))
            // 一道正弦“鼓包”沿弧线推进：位置越靠后、时间越推进，粗细随之起伏
            let wave = sin(2 * .pi * (tm * 1.8 - phase * 2))
            p.lineWidth = lw * (1 + amp * wave)
            p.lineCapStyle = .round
            levelColor(min(100, level + sin(.pi * tm) * spread)).setStroke()
            p.stroke()
        }
    }

    /// 充电标记 C：电量终点挂一颗呼吸的亮点（外淡晕 + 白亮芯），弧线颜色仍归电量
    private func drawChargeTip(center: NSPoint, radius: CGFloat, deg: CGFloat,
                               phase: CGFloat, level: CGFloat) {
        let breath = 0.5 - 0.5 * cos(2 * .pi * phase)      // 0 → 1 → 0，平滑进出
        let p = arcPoint(center, radius, deg)
        let core: CGFloat = (compact ? 2.0 : 2.7) * (0.88 + 0.26 * breath)

        let haloR = core + (compact ? 1.5 : 2.1) + 1.1 * breath
        let halo = NSBezierPath(ovalIn: NSRect(x: p.x - haloR, y: p.y - haloR,
                                               width: haloR * 2, height: haloR * 2))
        levelColor(level).withAlphaComponent(0.18 + 0.22 * breath).setFill()
        halo.fill()

        let bead = NSBezierPath(ovalIn: NSRect(x: p.x - core, y: p.y - core,
                                               width: core * 2, height: core * 2))
        NSColor.white.withAlphaComponent(0.82 + 0.18 * breath).setFill()
        bead.fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let captionH: CGFloat = caption.isEmpty ? 0 : 14
        let d = min(bounds.width, bounds.height - captionH)
        let center = NSPoint(x: bounds.midX, y: d / 2)
        let radius = d / 2 - (compact ? 2.0 : 3.5)
        let lw: CGFloat = compact ? 3.5 : 5

        let track = visualArc(center: center, radius: radius, from: 0, to: 359.99)
        track.lineWidth = lw
        NSColor.labelColor.withAlphaComponent(0.14).setStroke()
        track.stroke()

        if let lv = batt.level, lv > 0 {
            let start: CGFloat = 90
            let end = 90 - 360 * CGFloat(min(lv, 100)) / 100
            // 弧线颜色只表达电量（两端同色、中段提亮）
            strokeGradient(center: center, radius: radius, from: start, to: end,
                           lineWidth: lw, level: CGFloat(lv))
            // 充电中：电量终点挂一颗呼吸的亮点
            if batt.charging {
                drawChargeTip(center: center, radius: radius, deg: end,
                              phase: wavePhase, level: CGFloat(lv))
            }
        }

        let fs: CGFloat = large ? 19 : (compact ? 11 : 15)
        let s = NSMutableAttributedString()
        if let lv = batt.level {
            s.append(NSAttributedString(string: "\(lv)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fs, weight: .semibold),
                .foregroundColor: tint,
            ]))
            // 百分号缩到 55%，与菜单栏一样贴在同一基线上，数值本身仍是主角
            s.append(NSAttributedString(string: "%", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fs * 0.55, weight: .medium),
                .foregroundColor: tint.withAlphaComponent(0.55),
            ]))
        } else {
            s.append(NSAttributedString(string: "–", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fs, weight: .semibold),
                .foregroundColor: tint,
            ]))
        }
        // 让「数字 + %」作为一个整体水平居中，% 的宽度也参与计算
        let ns = s.size()

        // 充电中：在环内数字下方补一行小字，两块作为一个整体垂直居中
        let isCharging = batt.charging && batt.level != nil
        let tag = NSAttributedString(string: "充电中", attributes: [
            .font: NSFont.systemFont(ofSize: compact ? 7 : 8, weight: .semibold),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(0.60),
        ])
        let tagSize = isCharging ? tag.size() : .zero
        let gap: CGFloat = compact ? 1 : 1.5
        // 数字只上移一点点，保证充电环与不充电环的数字基本在同一条线上
        let shift: CGFloat = isCharging ? (compact ? 2.5 : 3) : 0
        let top = center.y - ns.height / 2 - shift

        s.draw(at: NSPoint(x: center.x - ns.width / 2, y: top))
        if isCharging {
            tag.draw(at: NSPoint(x: center.x - tagSize.width / 2, y: top + ns.height + gap))
        }

        if !caption.isEmpty {
            let c = NSAttributedString(string: caption, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor.labelColor.withAlphaComponent(compact ? 0.70 : 0.58),
            ])
            let cs = c.size()
            c.draw(at: NSPoint(x: bounds.midX - cs.width / 2, y: d + 1))
        }
    }
}

// MARK: - 胶囊按钮

final class PillButton: NSButton {
    var selected = false { didSet { needsDisplay = true } }
    private var hovering = false { didSet { needsDisplay = true } }

    init(pill title: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        focusRingType = .none
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self))
    }
    override func mouseEntered(with e: NSEvent) { if isEnabled { hovering = true } }
    override func mouseExited(with e: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = 0.5
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let p = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)

        // 不用系统强调蓝：选中态交给中性填充 + 描边，和 AirPods 弹窗一个调子
        if selected {
            NSColor.labelColor.withAlphaComponent(0.16).setFill()
            p.fill()
            NSColor.labelColor.withAlphaComponent(0.30).setStroke()
            p.lineWidth = 1
            p.stroke()
        } else {
            NSColor.labelColor.withAlphaComponent(hovering && isEnabled ? 0.09 : 0.05).setFill()
            p.fill()
        }

        var color: NSColor = .labelColor
        if !isEnabled { color = color.withAlphaComponent(0.32) }
        let s = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .regular),
            .foregroundColor: color,
        ])
        let ts = s.size()
        s.draw(at: NSPoint(x: (bounds.width - ts.width) / 2,
                           y: (bounds.height - ts.height) / 2))
    }
}

// MARK: - 卡片（展开内容）

final class PanelView: NSView {
    static let width: CGFloat = 300
    static let height: CGFloat = 244

    /// 统一边距
    private let pad: CGFloat = 16

    var onMode: ((NoiseMode) -> Void)?
    var onRefresh: (() -> Void)?
    var onQuit: (() -> Void)?
    var onLogin: ((Bool) -> Void)?

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "未识别耳机")
    private let statusLabel = NSTextField(labelWithString: "")
    private let rings: [BatteryRing] = (0..<3).map { _ in BatteryRing() }
    private var pills: [PillButton] = []
    private let sep = NSBox()
    private let modeLabel = NSTextField(labelWithString: "")
    private var degraded = false
    private let loginButton = NSButton()
    private let refreshButton = NSButton()
    private let quitButton = NSButton()

    private let modes: [NoiseMode] = [.off, .transparency, .anc]
    private var loginOn = false
    /// 「刷新中…」的兜底复位：万一回调没来，也不能让按钮永远卡在禁用态
    private var refreshReset: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.width, height: Self.height) }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height))
        setup()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setup() {
        iconView.image = NSImage(systemSymbolName: "airpods", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
        iconView.contentTintColor = .secondaryLabelColor
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)

        statusLabel.font = .systemFont(ofSize: 10)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        for (i, r) in rings.enumerated() {
            r.caption = ["左耳", "右耳", "充电盒"][i]
            addSubview(r)
        }

        for m in modes {
            let b = PillButton(pill: m.title, target: self, action: #selector(pillTapped(_:)))
            b.tag = Int(m.rawValue)
            addSubview(b)
            pills.append(b)
        }

        sep.boxType = .separator
        addSubview(sep)

        modeLabel.font = .systemFont(ofSize: 10)
        modeLabel.textColor = .tertiaryLabelColor
        addSubview(modeLabel)

        for (b, t, a) in [(refreshButton, "刷新", #selector(doRefresh)),
                          (loginButton, "开机自启", #selector(doLogin)),
                          (quitButton, "退出", #selector(doQuit))] {
            b.isBordered = false
            b.focusRingType = .none
            b.target = self
            b.action = a
            b.title = t
            styleFooter(b, t, .secondaryLabelColor)
            addSubview(b)
        }
    }

    private func styleFooter(_ b: NSButton, _ t: String, _ color: NSColor) {
        b.attributedTitle = NSAttributedString(string: t, attributes: [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: color,
        ])
        b.sizeToFit()
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let inner = w - pad * 2

        // 头部：图标 + 名称 + 状态
        iconView.frame = NSRect(x: pad, y: pad, width: 20, height: 20)
        nameLabel.frame = NSRect(x: pad + 28, y: pad, width: inner - 28, height: 18)
        statusLabel.frame = NSRect(x: pad + 28, y: pad + 21, width: inner - 28, height: 13)

        // 电量环
        let ringTop: CGFloat = 60
        let ringH: CGFloat = 84
        if degraded {
            let oneW: CGFloat = 132
            rings[0].frame = NSRect(x: (w - oneW) / 2, y: ringTop, width: oneW, height: ringH)
        } else {
            let rw = inner / 3
            for (i, r) in rings.enumerated() {
                r.frame = NSRect(x: pad + rw * CGFloat(i), y: ringTop, width: rw, height: ringH)
            }
        }

        // 模式胶囊
        let gap: CGFloat = 8
        let pillTop: CGFloat = ringTop + ringH + 12
        let pillH: CGFloat = 32
        let pw = (inner - gap * 2) / 3
        for (i, p) in pills.enumerated() {
            p.frame = NSRect(x: pad + (pw + gap) * CGFloat(i), y: pillTop, width: pw, height: pillH)
        }

        // 页脚
        let sepTop = pillTop + pillH + 14
        sep.frame = NSRect(x: pad, y: sepTop, width: inner, height: 1)

        let footerTop = sepTop + 10
        modeLabel.frame = NSRect(x: pad, y: footerTop + 2, width: 120, height: 14)

        var x = w - pad
        for b in [quitButton, loginButton, refreshButton] {
            let tw = ceil(b.attributedTitle.size().width) + 10
            b.frame = NSRect(x: x - tw, y: footerTop, width: tw, height: 18)
            x -= tw + 6
        }
    }

    func reload(link: BudsLink, launchAtLogin: Bool) {
        // 降级且有系统合并电量时，收成一个环；否则维持左/右/盒三个环
        let merged: Int? = link.state == .blocked ? link.systemLevel : nil
        degraded = merged != nil
        rings[0].large = degraded
        rings[0].caption = degraded ? "电量" : "左耳"
        rings[1].caption = "右耳"
        rings[2].caption = "充电盒"
        rings[1].isHidden = degraded
        rings[2].isHidden = degraded
        if let m = merged {
            rings[0].batt = Batt(level: m, charging: false)
            rings[1].batt = .unknown
            rings[2].batt = .unknown
        } else {
            rings[0].batt = link.left
            rings[1].batt = link.right
            rings[2].batt = link.caseB
        }

        switch link.state {
        case .ready:
            nameLabel.stringValue = link.displayName
            let fw = link.firmware.isEmpty ? "—" : link.firmware
            // 充电状态不再在这里汇总——由每个电量环下方各自标注
            statusLabel.stringValue = "已连接 · 固件 \(fw)"
            modeLabel.stringValue = "当前：\(link.mode.title)"
        case .blocked:
            // 降级：耳机连着这台 Mac，但 miwear 被别的设备（多半是手机）独占
            nameLabel.stringValue = link.displayName
            if let s = link.systemLevel {
                statusLabel.stringValue = "已连接 · 电量 \(s)%"
                modeLabel.stringValue = "控制被其他设备占用"
            } else {
                statusLabel.stringValue = "已连接 · 控制不可用"
                modeLabel.stringValue = "控制被其他设备占用"
            }
        case .linking:
            nameLabel.stringValue = link.displayName
            statusLabel.stringValue = "正在连接…"
            modeLabel.stringValue = ""
        case .offline:
            nameLabel.stringValue = "未识别耳机"
            statusLabel.stringValue = "未连接 · 等待耳机"
            modeLabel.stringValue = ""
        }

        for p in pills {
            p.isEnabled = link.state == .ready
            p.selected = link.state == .ready && Int(link.mode.rawValue) == p.tag
        }

        loginOn = launchAtLogin
        styleFooter(loginButton, launchAtLogin ? "已开机自启" : "开机自启",
                    launchAtLogin ? .labelColor : .secondaryLabelColor)
        needsLayout = true
        needsDisplay = true
    }

    @objc private func pillTapped(_ sender: PillButton) {
        guard let m = NoiseMode(rawValue: UInt8(sender.tag)) else { return }
        for p in pills { p.selected = (p == sender) }
        onMode?(m)
    }
    @objc private func doRefresh() { onRefresh?() }
    @objc private func doQuit() { onQuit?() }
    @objc private func doLogin() { onLogin?(!loginOn) }

    // MARK: 刷新按钮的状态反馈
    //
    // 这个按钮点下去只是往耳机发几个请求，界面上的电量和刚才一模一样，
    // 于是看起来「完全没反应」。让它自己出声：进 → 刷新中…，出 → 已刷新/未完成，
    // 2 秒后回到常态。

    func setRefreshing() {
        refreshReset?.cancel()
        refreshButton.isEnabled = false
        styleFooter(refreshButton, "刷新中…", .tertiaryLabelColor)
        // 纯保险丝：正常结果都由链路回调落定（重连最长 12s + 一拍定时器）。
        // 这里只把按钮救回可用状态，不冒充结果，免得和真回调打架出现两次「未完成」
        let w = DispatchWorkItem { [weak self] in self?.resetRefreshButton() }
        refreshReset = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 18, execute: w)
        needsLayout = true
    }

    func finishRefreshing(ok: Bool) {
        refreshReset?.cancel()
        refreshButton.isEnabled = true
        styleFooter(refreshButton, ok ? "已刷新" : "未完成",
                    ok ? .labelColor : .systemRed)
        needsLayout = true

        // 「已刷新」留 2 秒：面板还开着的话，眼睛扫回来时字还在
        let reset = DispatchWorkItem { [weak self] in self?.resetRefreshButton() }
        refreshReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: reset)
    }

    private func resetRefreshButton() {
        refreshReset = nil
        refreshButton.isEnabled = true
        styleFooter(refreshButton, "刷新", .secondaryLabelColor)
        needsLayout = true
    }
}
