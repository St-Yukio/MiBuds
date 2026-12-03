// MiBuds — 菜单栏项、弹窗交互、开机自启

import Cocoa
import Carbon.HIToolbox
import ServiceManagement

// MARK: - 应用

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    let link = BudsLink()
    /// 只有在耳机连着时才创建这个状态栏项；没耳机时整个项都不存在
    private var statusItem: NSStatusItem?
    private let panelView = PanelView()
    private var popover: NSPopover?
    private var hotKeyRef: EventHotKeyRef?
    private var lastAuthed = false
    private var lastMode: NoiseMode = .off
    private var connectedAt = Date.distantPast
    private var lastBlockedHint = Date.distantPast
    /// 未连接时图标默认隐藏；用户手动打开 App 时临时唤出（超时或关掉弹窗就收回）
    private var revealed = false
    private var revealTimer: Timer?
    /// 菜单栏是否正显示着图标（状态栏项是否存在）
    private var barShown = false

    func applicationDidFinishLaunching(_ n: Notification) {
        _ = preparePopover()

        // 清掉旧版本用 statusItem.isVisible = false 留下的「隐藏」记录：
        // 系统会把它写进偏好（NSStatusItem Visible <名字> = 0），
        // 之后新建的同名状态栏项一创建就是不可见的，表现是「连上了也没有图标」
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Visible MiBudsStatusItem")
        UserDefaults.standard.removeObject(forKey: "NSStatusItem Visible Item-0")

        // 状态栏项建好就一直在（宽度随状态折叠/展开）：
        // 运行过程中反复 removeStatusItem 再新建，新项会被挪进不可见区，图标就再也不出现
        statusItem = makeStatusItem()
        statusItem?.length = 0
        barShown = false

        panelView.onMode = { [weak self] m in self?.link.setMode(m) }
        panelView.onRefresh = { [weak self] in self?.manualRefresh(showHUD: false) }
        panelView.onQuit = { NSApp.terminate(nil) }
        panelView.onLogin = { [weak self] on in self?.setLogin(on) }

        link.onChange = { [weak self] in self?.refresh() }
        refresh()
        link.start()
        registerHotKey()

        // 启动时没连耳机 → 图标是隐藏的，先说明一句，免得以为 App 没起来
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.budsAttached, !self.revealed else { return }
            HUD.shared.showNote("等待耳机连接", sub: "连上后菜单栏才出现图标", symbol: "airpods")
        }

        NotificationCenter.default.addObserver(forName: .mibudsCycle, object: nil, queue: .main) { _ in
            self.cycleMode()
        }

    }

    private func budsIcon() -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .regular)
        guard let base = NSImage(systemSymbolName: "airpods", accessibilityDescription: "小米耳机"),
              let img = base.withSymbolConfiguration(cfg) else { return nil }
        img.isTemplate = true
        return img
    }

    private func barTitle() -> String {
        // 紧凑排版：前后与中间都用窄空格（U+2009），避免菜单栏被撑宽
        let thin = "\u{2009}"
        switch link.state {
        case .ready:
            let l = link.left.level.map { "\($0)%" } ?? "–"
            let r = link.right.level.map { "\($0)%" } ?? "–"
            return thin + "L\(l)" + thin + thin + "R\(r)"
        case .blocked:
            // 降级：分不出左右，只显示系统给的合并电量
            if let s = link.systemLevel { return thin + "\(s)%" }
            return thin + "已连接"
        case .linking:
            return thin + "连接中"
        case .offline:
            return thin + "未连接"
        }
    }

    private func barTip() -> String {
        switch link.state {
        case .ready:
            let l = link.left.level.map { "\($0)%" } ?? "—"
            let r = link.right.level.map { "\($0)%" } ?? "—"
            let c = link.caseB.level.map { "\($0)%" } ?? "—"
            return "\(link.displayName)\n左 \(l)   右 \(r)   盒 \(c)\n当前：\(link.mode.title)"
        case .blocked:
            let base = link.systemLevel.map { "\(link.displayName)\n电量 \($0)%（系统读数，分不出左右）" }
                ?? "\(link.displayName)\n电量暂不可用"
            return base + "\n控制通道被其他设备占用，降噪暂不可调"
        case .linking:
            return "\(link.displayName)\n正在连接…"
        case .offline:
            return "MiBuds · 耳机未连接"
        }
    }

    /// 手动刷新：按钮进入「刷新中…」，拿到链路应答后再落成「已刷新 / 没刷成」。
    /// 右键菜单那条路径看不到按钮，就用 HUD 说一句。
    private func manualRefresh(showHUD: Bool) {
        panelView.setRefreshing()
        let done: (Bool) -> Void = { [weak self] ok in
            guard let self else { return }
            self.panelView.finishRefreshing(ok: ok)
            guard showHUD else { return }
            if ok {
                HUD.shared.showNote("已刷新", sub: self.batterySummary(), symbol: "arrow.clockwise")
            } else {
                let sub = self.link.state == .offline ? "耳机未连接" : "耳机没有应答，稍后再试"
                HUD.shared.showNote("没刷成", sub: sub, symbol: "exclamationmark.triangle")
            }
        }
        if link.authed { link.refreshNow(onDone: done) } else { link.reconnect(onDone: done) }
    }

    private func batterySummary() -> String {
        switch link.state {
        case .ready:
            let l = link.left.level.map { "\($0)%" } ?? "—"
            let r = link.right.level.map { "\($0)%" } ?? "—"
            let c = link.caseB.level.map { "\($0)%" } ?? "—"
            return "左 \(l) · 右 \(r) · 盒 \(c)"
        case .blocked:
            return link.systemLevel.map { "系统读数 \($0)%" } ?? "电量暂不可用"
        case .linking:
            return "正在连接…"
        case .offline:
            return "耳机未连接"
        }
    }

    private func refresh() {
        // 耳机真连上了就不再需要「临时显示」，否则拔掉后图标会赖着不走
        if budsAttached, revealed {
            revealed = false
            revealTimer?.invalidate()
            revealTimer = nil
        }
        syncStatusItemVisibility()
        // 一级菜单栏不自己指定颜色：交给系统随菜单栏明暗自适应（写死颜色会在浅色壁纸下变黑/失配）
        statusItem?.button?.title = barTitle()
        statusItem?.button?.toolTip = barTip()
        panelView.reload(link: link, launchAtLogin: launchAtLogin)

        if link.authed && !lastAuthed {
            connectedAt = Date()
            // 等首个设备信息回来再弹，否则横幅上的电量是空的
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                HUD.shared.showConnect(self.link)
            }
        } else if link.authed && lastMode != link.mode,
                  Date().timeIntervalSince(connectedAt) > 5 {
            HUD.shared.showMode(link.mode, name: link.name)
        }
        lastAuthed = link.authed
        lastMode = link.mode
    }

    // MARK: 菜单栏图标的显示时机

    /// 只有「已配对且蓝牙真的连上这台 Mac」时才占用菜单位。
    /// ready（功能齐全）和 blocked（控制被手机占用、但蓝牙连着）都算连着；
    /// offline / linking 一律不显示——没耳机时菜单栏不留空档。
    private var budsAttached: Bool {
        link.state == .ready || link.state == .blocked
    }

    private func syncStatusItemVisibility() {
        guard let item = statusItem else { return }
        let shouldShow = budsAttached || revealed
        guard barShown != shouldShow else { return }
        barShown = shouldShow
        if shouldShow {
            // 先给内容再给宽度，避免先闪一下空白
            item.button?.title = barTitle()
            item.button?.toolTip = barTip()
            item.length = NSStatusItem.variableLength
            log(budsAttached ? "耳机已连接，显示菜单栏图标" : "临时唤出菜单栏图标")
        } else {
            // 只折叠宽度，绝不 removeStatusItem / isVisible：
            // 这两条路都会让状态栏项被系统（或 Ice 之类的菜单栏管理器）
            // 挪到屏幕外的「隐藏区」，之后再想让它回来就没戏了。
            // 宽度 0 时既不占位、也不改变窗口归属，恢复时原位回来。
            item.length = 0
            item.button?.title = ""
            popover?.performClose(nil)
            log("耳机未连接，隐藏菜单栏图标")
        }
    }

    private func preparePopover() -> NSPopover {
        if let p = popover { return p }
        let vc = NSViewController()
        vc.view = panelView
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        popover = pop
        return pop
    }

    /// 新建一个菜单栏项（每次「有耳机」时重建，位置由系统安排）
    private func makeStatusItem() -> NSStatusItem {
        // 不用 autosaveName：它同时会带上系统记的「可见性」，
        // 之前误用 isVisible 隐藏后，新项会一直继承「隐藏」而永不出现
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let button = item.button
        button?.image = budsIcon()
        button?.imagePosition = .imageLeading
        button?.imageScaling = .scaleProportionallyDown
        // 数字用小一号等宽字形，滚动更新时不跳动；颜色仍由菜单栏自适应
        button?.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        button?.title = barTitle()
        button?.toolTip = barTip()
        button?.target = self
        button?.action = #selector(statusClicked)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        return item
    }

    /// 未连接时用户又打开了一次 App（Finder / 启动台）：临时把图标放出来 12 秒，
    /// 这样「没耳机时不占地方」和「还能退出 / 设开机自启」两件事不冲突。
    /// 不要自动弹窗——非用户点击触发的 transient 弹窗会被系统立刻关掉，反而一闪就没。
    private func revealTemporarily() {
        guard !budsAttached else { openPopover(); return }
        revealed = true
        syncStatusItemVisibility()
        HUD.shared.showNote("耳机未连接", sub: "菜单栏图标已临时显示，点开可退出", symbol: "airpods")
        startRevealCountdown()
    }

    /// 超时收回；用户正开着弹窗时先不收，等弹窗关掉
    private func startRevealCountdown() {
        revealTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            guard let self, !self.budsAttached else { return }
            if self.popover?.isShown == true { self.startRevealCountdown(); return }
            self.revealed = false
            self.syncStatusItemVisibility()
        }
        RunLoop.main.add(t, forMode: .common)
        revealTimer = t
    }

    func popoverDidClose(_ notification: Notification) {
        guard revealed, !budsAttached else { return }
        revealed = false
        revealTimer?.invalidate()
        revealTimer = nil
        syncStatusItemVisibility()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if budsAttached { openPopover() } else { revealTemporarily() }
        return false
    }

    // MARK: 交互

    @objc private func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        guard let pop = popover else { return }
        if pop.isShown { pop.performClose(nil); return }
        openPopover()
    }

    private func openPopover() {
        guard let button = statusItem?.button else { return }
        let pop = preparePopover()
        panelView.reload(link: link, launchAtLogin: launchAtLogin)
        NSApp.activate(ignoringOtherApps: true)
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()
    }

    @objc private func showContextMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let re = NSMenuItem(title: link.state == .ready ? "刷新" : "重新连接",
                            action: #selector(doRefreshItem), keyEquivalent: "")
        re.target = self
        menu.addItem(re)
        let login = NSMenuItem(title: "开机自启", action: #selector(doLoginItem), keyEquivalent: "")
        login.target = self
        login.state = launchAtLogin ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 MiBuds",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func doRefreshItem() { manualRefresh(showHUD: true) }
    @objc private func doLoginItem() { setLogin(!launchAtLogin) }

    private func cycleMode() {
        guard link.state == .ready else {
            if link.state == .blocked, Date().timeIntervalSince(lastBlockedHint) > 8 {
                lastBlockedHint = Date()
                HUD.shared.showNote("暂不可调", sub: "控制被其他设备占用", symbol: "lock.fill")
            }
            return
        }
        let order: [NoiseMode] = [.off, .anc, .transparency]
        guard let i = order.firstIndex(of: link.mode) else { return }
        link.setMode(order[(i + 1) % order.count])
    }

    // MARK: 全局快捷键 ⌥⌘B

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            NotificationCenter.default.post(name: .mibudsCycle, object: nil)
            return noErr
        }, 1, &spec, nil, nil)

        let id = EventHotKeyID(signature: OSType(0x4D494255), id: 1)
        let r = RegisterEventHotKey(UInt32(kVK_ANSI_B),
                                    UInt32(optionKey | cmdKey),
                                    id, GetApplicationEventTarget(), 0, &hotKeyRef)
        log(r == noErr ? "快捷键 ⌥⌘B 已注册（循环切换降噪）" : "快捷键注册失败 \(r)")
    }

    // MARK: 开机自启

    private var launchAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func setLogin(_ on: Bool) {
        let svc = SMAppService.mainApp
        do {
            if on {
                if svc.status != .enabled { try svc.register() }
                log("已开启开机自启")
            } else {
                if svc.status == .enabled { try svc.unregister() }
                log("已关闭开机自启")
            }
        } catch {
            log("设置开机自启失败：\(error.localizedDescription)")
        }
        panelView.reload(link: link, launchAtLogin: launchAtLogin)
    }
}
