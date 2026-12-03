// MiBuds — 顶部浮层：连接提示 / 模式切换提示

import Cocoa

// MARK: - 顶部浮层（连接提示 / 模式提示）

final class HUD {
    static let shared = HUD()
    private var panel: NSPanel?
    private var work: DispatchWorkItem?

    private func makePanel(width: CGFloat, height: CGFloat) -> NSPanel {
        if let p = panel { return p }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        // 阴影自己画（见 present 里的 shadowHost）：窗口自带的 hasShadow 会沿着
        // 圆角轮廓压出一圈 1px 的硬边，浅色桌面上看就像卡片外面套了个边框
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel = p
        return p
    }

    /// 圆角遮罩：给 NSVisualEffectView 用 maskImage 裁形状，是 AppKit 里唯一不会
    /// 在边缘叠出亮线/直角残影的做法（cornerRadius + masksToBounds 会二次抗锯齿）
    private func roundedMask(size: NSSize, radius: CGFloat) -> NSImage {
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor.black.setFill()
        // 往里收 0.5pt：材质自带的 1px 高光描边正好落在遮罩之外
        let r = NSRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
        NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
        img.unlockFocus()
        return img
    }

    private func present(_ content: NSView, width: CGFloat, height: CGFloat, dwell: Double) {
        work?.cancel()
        let p = makePanel(width: width, height: height)

        let radius: CGFloat = 18
        // 窗口要比卡片大一圈：投影是画在窗口里的，窗口若和卡片同尺寸，
        // 阴影会被窗口边界切掉，只剩卡片四个"直角三角形"里的一块暗影，
        // 看起来就是「直角部分和圆角之间有间隔」
        let pad: CGFloat = 24
        let bounds = NSRect(x: 0, y: 0, width: width + pad * 2, height: height + pad * 2)
        let card = bounds.insetBy(dx: pad, dy: pad)

        // 阴影外层：只负责投影，不裁剪（裁剪会把投影一起切掉）
        let shadowHost = NSView(frame: bounds)
        shadowHost.wantsLayer = true
        shadowHost.autoresizingMask = [.width, .height]
        if let l = shadowHost.layer {
            l.shadowColor = NSColor.black.cgColor
            l.shadowOpacity = 0.22
            l.shadowRadius = 14
            l.shadowOffset = CGSize(width: 0, height: -4)
            l.shadowPath = CGPath(roundedRect: card, cornerWidth: radius,
                                  cornerHeight: radius, transform: nil)
        }

        // 毛玻璃本体：形状完全交给 maskImage，不用 cornerRadius 裁剪、也不外扩。
        // 之前外扩 3pt 想盖住材质描边，结果那圈是方的，四个角就露出直角痕迹。
        let bg = NSVisualEffectView(frame: card)
        bg.material = .popover
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.maskImage = roundedMask(size: card.size, radius: radius)
        bg.autoresizingMask = [.width, .height]
        shadowHost.addSubview(bg)

        p.contentView = shadowHost
        p.setContentSize(bounds.size)
        shadowHost.frame = bounds
        bg.frame = card

        content.frame = NSRect(origin: .zero, size: card.size)
        content.autoresizingMask = [.width, .height]
        bg.addSubview(content)

        if let screen = NSScreen.main {
            let top = screen.visibleFrame.maxY
            // pad 让投影有地方画，卡片本身仍贴着屏幕顶部 6pt
            p.setFrameOrigin(NSPoint(x: screen.frame.midX - bounds.width / 2,
                                     y: top - height - 6 - pad))
        }
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.16
            p.animator().alphaValue = 1
        }
        let w = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = 0.3
                self?.panel?.animator().alphaValue = 0
            }, completionHandler: { self?.panel?.orderOut(nil) })
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + dwell, execute: w)
    }

    /// 耳机连上时的横幅（只留设备名 + 电量，不写固件等元信息）
    func showConnect(_ link: BudsLink) {
        let w: CGFloat = 300, h: CGFloat = 128
        let v = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))

        let icon = NSImageView(frame: NSRect(x: 16, y: 88, width: 26, height: 26))
        icon.image = NSImage(systemSymbolName: "airpods", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 21, weight: .regular))
        icon.contentTintColor = .labelColor
        v.addSubview(icon)

        let name = NSTextField(labelWithString: link.name)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        name.textColor = .labelColor
        name.frame = NSRect(x: 50, y: 92, width: w - 66, height: 18)
        v.addSubview(name)

        let items: [(String, Batt)] = [("左耳", link.left), ("右耳", link.right), ("充电盒", link.caseB)]
        let slot = (w - 32) / 3
        for (i, it) in items.enumerated() {
            let ring = BatteryRing(frame: NSRect(x: 16 + slot * CGFloat(i), y: 12, width: slot, height: 64))
            ring.compact = true
            ring.caption = it.0
            ring.batt = it.1
            v.addSubview(ring)
        }

        present(v, width: w, height: h, dwell: 4.0)
    }

    /// 切换降噪时的小提示
    func showMode(_ m: NoiseMode, name: String) {
        let w: CGFloat = 250, h: CGFloat = 62
        let v = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))

        let icon = NSImageView(frame: NSRect(x: 20, y: 17, width: 28, height: 28))
        icon.image = NSImage(systemSymbolName: modeSymbol(m), accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
        icon.contentTintColor = .labelColor
        v.addSubview(icon)

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 10)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.frame = NSRect(x: 62, y: 36, width: w - 82, height: 13)
        v.addSubview(nameLabel)

        let title = NSTextField(labelWithString: modeTitle(m))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 62, y: 16, width: w - 82, height: 20)
        v.addSubview(title)

        present(v, width: w, height: h, dwell: 1.8)
    }

    /// 无法操作时的说明（如控制通道被别的设备占用）
    func showNote(_ title: String, sub: String, symbol: String) {
        let w: CGFloat = 268, h: CGFloat = 62
        let v = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))

        let icon = NSImageView(frame: NSRect(x: 20, y: 17, width: 28, height: 28))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
        icon.contentTintColor = .labelColor
        v.addSubview(icon)

        let subLabel = NSTextField(labelWithString: sub)
        subLabel.font = .systemFont(ofSize: 10)
        subLabel.textColor = .secondaryLabelColor
        subLabel.frame = NSRect(x: 62, y: 36, width: w - 82, height: 13)
        v.addSubview(subLabel)

        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 15, weight: .semibold)
        t.textColor = .labelColor
        t.frame = NSRect(x: 62, y: 16, width: w - 82, height: 20)
        v.addSubview(t)

        present(v, width: w, height: h, dwell: 2.0)
    }

    func modeTitle(_ m: NoiseMode) -> String {
        switch m {
        case .off: return "降噪关闭"
        case .anc: return "降噪"
        case .transparency: return "通透模式"
        }
    }

    func modeSymbol(_ m: NoiseMode) -> String {
        switch m {
        case .off: return "ear"
        case .anc: return "ear.badge.waveform"
        case .transparency: return "ear.and.waveform"
        }
    }
}

extension Notification.Name {
    static let mibudsCycle = Notification.Name("mibuds.cycle")
}
