#if os(macOS)
import Foundation
import AppKit

final class FleetBarModule: ExactModule {
    private let collector = SystemMetricsCollector()
    private lazy var peerServer = TailscalePeerServer(collector: collector)

    private weak var popoverWindow: NSWindow?
    private weak var pageScrollView: NSScrollView?
    private weak var observedRootView: NSView?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var becomeKeyObserver: NSObjectProtocol?
    private var subviewsKVO: NSKeyValueObservation?
    private var documentFrameObserver: NSObjectProtocol?
    private var rootFrameObserver: NSObjectProtocol?
    private var heightSyncScheduled = false
    private var lastHideAt: TimeInterval = 0
    private var configured = false

    required init(context: ExactModuleContext) {
        super.init(context: context)
        if !context.agent {
            peerServer.configure(port: 9472, token: "")
            configured = true
        }
    }

    override func window(_ window: ExactWindow) {
        guard let nsWindow = window.window else { return }
        popoverWindow = nsWindow
        nsWindow.contentMinSize = NSSize(width: 320, height: 180)
        installContentHeightSync(for: nsWindow)
        if !context.agent {
            styleAsMenuBarPopover(nsWindow)
            installDismissMonitors(for: nsWindow)
        }
    }

    override func windowEnded(_ window: ExactWindow) {
        removeMonitors()
        removeHeightObservers()
        pageScrollView = nil
        popoverWindow = nil
    }

    override func willQuit(done: @escaping () -> Void) {
        removeMonitors()
        removeHeightObservers()
        peerServer.stopServer()
        done()
    }

    override func destroy() {
        removeMonitors()
        removeHeightObservers()
        peerServer.stopServer()
    }

    override func call(_ request: [String: Any]) throws -> [String: Any] {
        let op = request["op"] as? String ?? ""
        switch op {
        case "togglePopover":
            if context.agent { return ["visible": true] }
            return ["visible": togglePopoverWindow()]
        case "hidePopover":
            if !context.agent { hidePopoverWindow() }
            return ["visible": false]
        case "copyText":
            let text = request["text"] as? String ?? ""
            if !context.agent && !text.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            return ["ok": true]
        case "quitApp":
            if !context.agent {
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return ["ok": true]
        default:
            throw ExactNativeRefusal("FleetBarModule unknown call op: \(op)")
        }
    }

    override func later(_ request: [String: Any], reply: ExactReply) {
        let op = request["op"] as? String ?? ""
        let port = request["port"] as? Int ?? 9472
        let token = request["token"] as? String ?? ""
        let includeOffline = request["includeOffline"] as? Bool ?? true

        if context.agent {
            switch op {
            case "pollFleet", "refreshFleet":
                reply.send(Self.agentFixture(port: port, includeOffline: includeOffline))
            case "configure":
                reply.send(["ok": true, "port": port])
            default:
                reply.fail("FleetBarModule unknown later op: \(op)")
            }
            return
        }

        switch op {
        case "configure":
            peerServer.configure(port: port, token: token)
            configured = true
            reply.send(["ok": true, "port": port])
        case "pollFleet", "refreshFleet":
            if !configured {
                peerServer.configure(port: port, token: token)
                configured = true
            }
            peerServer.pollFleet(forceTailscale: op == "refreshFleet", includeOffline: includeOffline) { payload in
                reply.send(payload)
            }
        default:
            reply.fail("FleetBarModule unknown later op: \(op)")
        }
    }

    // MARK: - CodexBar-style translucent floating menu bar popover window

    private func styleAsMenuBarPopover(_ window: NSWindow) {
        window.styleMask = [.borderless, .fullSizeContentView]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        if let content = window.contentView {
            content.wantsLayer = true
            content.layer?.cornerRadius = 16
            content.layer?.masksToBounds = true
            if content.subviews.first(where: { $0.identifier?.rawValue == "FleetBarBackdrop" }) == nil {
                let backdrop = NSVisualEffectView(frame: content.bounds)
                backdrop.identifier = NSUserInterfaceItemIdentifier("FleetBarBackdrop")
                backdrop.autoresizingMask = [.width, .height]
                backdrop.material = .popover
                backdrop.blendingMode = .behindWindow
                backdrop.state = .active
                content.addSubview(backdrop, positioned: .below, relativeTo: content.subviews.first)
            }
        }
    }

    private func installDismissMonitors(for window: NSWindow) {
        removeMonitors()
        becomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, let win = self.popoverWindow else { return }
            self.positionBelowStatusBarClick(win)
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.hidePopoverWindow()
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, let win = self.popoverWindow, win.isVisible else { return }
            let loc = NSEvent.mouseLocation
            if !win.frame.contains(loc) {
                self.hidePopoverWindow()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.hidePopoverWindow()
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let o = resignObserver { NotificationCenter.default.removeObserver(o); resignObserver = nil }
        if let o = becomeKeyObserver { NotificationCenter.default.removeObserver(o); becomeKeyObserver = nil }
    }

    // MARK: - Content-adaptive popover height (no scrollbars, top-anchored)

    private func removeHeightObservers() {
        subviewsKVO?.invalidate()
        subviewsKVO = nil
        if let o = documentFrameObserver { NotificationCenter.default.removeObserver(o); documentFrameObserver = nil }
        if let o = rootFrameObserver { NotificationCenter.default.removeObserver(o); rootFrameObserver = nil }
        observedRootView = nil
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func installContentHeightSync(for window: NSWindow, attempt: Int = 0) {
        removeHeightObservers()
        guard let content = window.contentView,
              let scrollView = findScrollView(in: content),
              let docView = scrollView.documentView else {
            guard attempt < 20 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak window] in
                guard let self, let window, self.popoverWindow === window else { return }
                self.installContentHeightSync(for: window, attempt: attempt + 1)
            }
            return
        }
        pageScrollView = scrollView
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none

        docView.postsFrameChangedNotifications = true
        documentFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: docView,
            queue: .main
        ) { [weak self] _ in
            self?.attachRootViewObserver()
            self?.scheduleHeightSync()
        }

        subviewsKVO = docView.observe(\.subviews, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.attachRootViewObserver()
                self?.scheduleHeightSync()
            }
        }
        attachRootViewObserver(attempt: 0)
        scheduleHeightSync()
    }

    private func attachRootViewObserver(attempt: Int = 20) {
        guard let docView = pageScrollView?.documentView else { return }
        guard let rootView = docView.subviews.first(where: { !$0.isHidden }) ?? docView.subviews.first else {
            guard attempt < 20 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.attachRootViewObserver(attempt: attempt + 1)
                self?.scheduleHeightSync()
            }
            return
        }
        if observedRootView === rootView { return }
        if let o = rootFrameObserver { NotificationCenter.default.removeObserver(o); rootFrameObserver = nil }
        observedRootView = rootView
        rootView.postsFrameChangedNotifications = true
        rootFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: rootView,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleHeightSync()
        }
    }

    private func scheduleHeightSync() {
        guard !heightSyncScheduled else { return }
        heightSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightSyncScheduled = false
            self.syncWindowHeightToContent()
        }
    }

    private func syncWindowHeightToContent() {
        guard let window = popoverWindow,
              let scrollView = pageScrollView,
              let docView = scrollView.documentView else { return }
        attachRootViewObserver()
        var maxY: CGFloat = 0
        for sub in docView.subviews where !sub.isHidden {
            maxY = max(maxY, sub.frame.maxY)
        }
        let contentHeight = ceil(maxY)
        guard contentHeight >= 140 else { return }

        let screen = window.screen ?? NSScreen.main
        let maxAllowed: CGFloat = context.agent
            ? 1400
            : max(320, (screen?.visibleFrame.height ?? 860) - 24)
        let targetContentHeight = min(maxAllowed, contentHeight)
        let needsScroll = contentHeight > maxAllowed
        if scrollView.hasVerticalScroller != needsScroll {
            scrollView.hasVerticalScroller = needsScroll
            scrollView.verticalScrollElasticity = needsScroll ? .automatic : .none
        }

        let chromeHeight = window.frame.height - window.contentLayoutRect.height
        let targetFrameHeight = targetContentHeight + chromeHeight
        let frame = window.frame
        if abs(frame.height - targetFrameHeight) < 1 { return }

        // Keep top edge anchored right under the menu bar so the popover grows/shrinks downward.
        let newOriginY = frame.maxY - targetFrameHeight
        let nextFrame = NSRect(x: frame.minX, y: newOriginY.rounded(), width: frame.width, height: targetFrameHeight)
        window.setFrame(nextFrame, display: true, animate: false)
        if !needsScroll {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func togglePopoverWindow() -> Bool {
        guard let window = popoverWindow else { return false }
        let now = Date().timeIntervalSince1970
        // If clicking the status item dismissed the window via resignKey moments earlier, keep it closed.
        if (now - lastHideAt) < 0.22 {
            window.orderOut(nil)
            return false
        }
        if window.isVisible {
            syncWindowHeightToContent()
            positionBelowStatusBarClick(window)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return true
        }
        return false
    }

    private func hidePopoverWindow() {
        guard let window = popoverWindow, window.isVisible else { return }
        lastHideAt = Date().timeIntervalSince1970
        window.orderOut(nil)
    }

    private func positionBelowStatusBarClick(_ window: NSWindow) {
        syncWindowHeightToContent()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = window.frame.size
        let margin: CGFloat = 8
        let targetX = min(max(mouse.x - size.width / 2, visible.minX + margin), visible.maxX - size.width - margin)
        let targetY = visible.maxY - size.height - 6
        window.setFrameOrigin(NSPoint(x: targetX.rounded(), y: targetY.rounded()))
    }

    // MARK: - Deterministic fixture for headless Exact agent & tests

    private static func agentFixture(port: Int, includeOffline: Bool) -> [String: Any] {
        let mini2: [String: Any] = [
            "version": 1,
            "id": "node-mini2",
            "name": "Mac Mini #2",
            "shortName": "Mini #2",
            "hostname": "Nate's Mac Mini #2",
            "dnsName": "mac-mini-2.example.ts.net",
            "tailscaleIp": "100.64.0.10",
            "os": "macOS",
            "isLocal": true,
            "online": true,
            "agentReachable": true,
            "linkType": "local",
            "relayRegion": "",
            "latencyMs": 0,
            "chip": "Apple M5 Pro",
            "cpuCores": 15,
            "memoryTotalBytes": 25_769_803_776.0,
            "uptimeSec": 273_600,
            "cpu": ["totalPct": 28.4, "userPct": 19.6, "systemPct": 8.8, "idlePct": 71.6, "load1": 2.45, "load5": 2.18, "load15": 1.92],
            "memory": ["usedBytes": 18_253_611_008.0, "totalBytes": 25_769_803_776.0, "activeBytes": 9_800_000_000.0, "wiredBytes": 3_420_000_000.0, "compressedBytes": 5_033_611_008.0, "freeBytes": 7_516_192_768.0, "swapUsedBytes": 536_870_912.0, "swapTotalBytes": 2_147_483_648.0, "usedPct": 70.8, "pressure": "nominal"],
            "thermal": [
                "maxTempC": 60.9,
                "avgTempC": 56.2,
                "thermalState": "nominal",
                "fanRpm": 1700,
                "sensors": [
                    ["name": "PMU tdie1", "tempC": 60.9],
                    ["name": "PMU tdie8", "tempC": 59.5],
                    ["name": "PMU tdie10", "tempC": 55.6],
                    ["name": "PMU tdie14", "tempC": 55.2],
                    ["name": "PMU tdie9", "tempC": 54.9],
                    ["name": "PMU tdie13", "tempC": 54.8],
                ],
            ],
            "gpu": ["devicePct": 24.0, "rendererPct": 23.0, "memoryUsedBytes": 1_240_000_000.0],
            "disks": [
                ["mount": "/", "name": "Macintosh HD", "usedBytes": 312_000_000_000.0, "totalBytes": 500_000_000_000.0, "freeBytes": 188_000_000_000.0, "usedPct": 62.4, "external": false],
                ["mount": "/Volumes/ExternalSSD", "name": "ExternalSSD", "usedBytes": 1_660_000_000_000.0, "totalBytes": 2_000_000_000_000.0, "freeBytes": 340_000_000_000.0, "usedPct": 83.0, "external": true],
            ],
            "network": ["rxBytesPerSec": 14_200_000.0, "txBytesPerSec": 3_450_000.0, "interfaceName": "en0"],
            "battery": ["present": false, "pct": 0, "charging": false, "pluggedIn": true],
            "topProcesses": [
                ["pid": 4120, "name": "rustc", "cpuPct": 112.4, "memoryBytes": 2_450_000_000.0],
                ["pid": 1842, "name": "swift-frontend", "cpuPct": 48.2, "memoryBytes": 1_890_000_000.0],
                ["pid": 904, "name": "Simulator", "cpuPct": 18.6, "memoryBytes": 3_120_000_000.0],
                ["pid": 512, "name": "t3-code", "cpuPct": 9.4, "memoryBytes": 980_000_000.0],
            ],
            "history": [
                ["cpuPct": 18.0, "memPct": 66.0, "tempC": 53.0],
                ["cpuPct": 22.0, "memPct": 67.5, "tempC": 54.5],
                ["cpuPct": 31.0, "memPct": 69.0, "tempC": 57.2],
                ["cpuPct": 42.0, "memPct": 70.1, "tempC": 62.1],
                ["cpuPct": 35.0, "memPct": 70.4, "tempC": 61.4],
                ["cpuPct": 28.4, "memPct": 70.8, "tempC": 60.9],
            ],
            "sampledAtMs": 1_796_417_400_000.0,
            "error": "",
        ]

        let mbp: [String: Any] = [
            "version": 1,
            "id": "node-mbp",
            "name": "MacBook Pro",
            "shortName": "MBP",
            "hostname": "macbook-pro",
            "dnsName": "macbook-pro.example.ts.net",
            "tailscaleIp": "100.64.0.11",
            "os": "macOS",
            "isLocal": false,
            "online": true,
            "agentReachable": true,
            "linkType": "direct",
            "relayRegion": "",
            "latencyMs": 2,
            "chip": "Apple M5 Max",
            "cpuCores": 18,
            "memoryTotalBytes": 51_539_607_552.0,
            "uptimeSec": 518_400,
            "cpu": ["totalPct": 16.2, "userPct": 11.4, "systemPct": 4.8, "idlePct": 83.8, "load1": 1.62, "load5": 1.84, "load15": 1.75],
            "memory": ["usedBytes": 28_950_000_000.0, "totalBytes": 51_539_607_552.0, "activeBytes": 16_200_000_000.0, "wiredBytes": 5_900_000_000.0, "compressedBytes": 6_850_000_000.0, "freeBytes": 22_589_607_552.0, "swapUsedBytes": 0.0, "swapTotalBytes": 0.0, "usedPct": 56.2, "pressure": "nominal"],
            "thermal": [
                "maxTempC": 52.3,
                "avgTempC": 49.1,
                "thermalState": "nominal",
                "fanRpm": 0,
                "sensors": [
                    ["name": "PMU tdie1", "tempC": 52.3],
                    ["name": "PMU tdie4", "tempC": 50.8],
                    ["name": "SOC MTR Temp0", "tempC": 48.2],
                ],
            ],
            "gpu": ["devicePct": 11.0, "rendererPct": 9.0, "memoryUsedBytes": 890_000_000.0],
            "disks": [
                ["mount": "/", "name": "Macintosh HD", "usedBytes": 612_000_000_000.0, "totalBytes": 1_000_000_000_000.0, "freeBytes": 388_000_000_000.0, "usedPct": 61.2, "external": false],
            ],
            "network": ["rxBytesPerSec": 4_100_000.0, "txBytesPerSec": 1_200_000.0, "interfaceName": "en0"],
            "battery": ["present": true, "pct": 88, "charging": true, "pluggedIn": true],
            "topProcesses": [
                ["pid": 712, "name": "T3 Code", "cpuPct": 14.8, "memoryBytes": 1_620_000_000.0],
                ["pid": 391, "name": "WindowServer", "cpuPct": 8.2, "memoryBytes": 740_000_000.0],
            ],
            "history": [
                ["cpuPct": 14.0, "memPct": 54.0, "tempC": 48.0],
                ["cpuPct": 19.0, "memPct": 55.1, "tempC": 50.2],
                ["cpuPct": 15.0, "memPct": 55.8, "tempC": 51.0],
                ["cpuPct": 16.2, "memPct": 56.2, "tempC": 52.3],
            ],
            "sampledAtMs": 1_796_417_400_000.0,
            "error": "",
        ]

        let mini1: [String: Any] = [
            "version": 1,
            "id": "node-mini1",
            "name": "Mac Mini #1",
            "shortName": "Mini #1",
            "hostname": "mac-mini-1",
            "dnsName": "mac-mini-1.example.ts.net",
            "tailscaleIp": "100.64.0.12",
            "os": "macOS",
            "isLocal": false,
            "online": true,
            "agentReachable": true,
            "linkType": "direct",
            "relayRegion": "",
            "latencyMs": 3,
            "chip": "Apple M4 Pro",
            "cpuCores": 12,
            "memoryTotalBytes": 25_769_803_776.0,
            "uptimeSec": 842_100,
            "cpu": ["totalPct": 78.6, "userPct": 62.1, "systemPct": 16.5, "idlePct": 21.4, "load1": 7.42, "load5": 6.18, "load15": 4.95],
            "memory": ["usedBytes": 22_419_729_285.0, "totalBytes": 25_769_803_776.0, "activeBytes": 11_400_000_000.0, "wiredBytes": 4_120_000_000.0, "compressedBytes": 6_899_729_285.0, "freeBytes": 3_350_074_491.0, "swapUsedBytes": 1_932_735_283.0, "swapTotalBytes": 3_221_225_472.0, "usedPct": 87.0, "pressure": "warn"],
            "thermal": [
                "maxTempC": 84.2,
                "avgTempC": 78.9,
                "thermalState": "fair",
                "fanRpm": 3420,
                "sensors": [
                    ["name": "PMU tdie1", "tempC": 84.2],
                    ["name": "PMU tdie2", "tempC": 82.6],
                    ["name": "PMU tdie6", "tempC": 79.4],
                    ["name": "NAND CH0 temp", "tempC": 49.1],
                ],
            ],
            "gpu": ["devicePct": 41.0, "rendererPct": 38.0, "memoryUsedBytes": 2_100_000_000.0],
            "disks": [
                ["mount": "/", "name": "Macintosh HD", "usedBytes": 388_000_000_000.0, "totalBytes": 500_000_000_000.0, "freeBytes": 112_000_000_000.0, "usedPct": 77.6, "external": false],
                ["mount": "/Volumes/ExternalSSD", "name": "ExternalSSD", "usedBytes": 1_420_000_000_000.0, "totalBytes": 2_000_000_000_000.0, "freeBytes": 580_000_000_000.0, "usedPct": 71.0, "external": true],
            ],
            "network": ["rxBytesPerSec": 28_900_000.0, "txBytesPerSec": 8_200_000.0, "interfaceName": "en0"],
            "battery": ["present": false, "pct": 0, "charging": false, "pluggedIn": true],
            "topProcesses": [
                ["pid": 9102, "name": "cargo", "cpuPct": 240.5, "memoryBytes": 4_200_000_000.0],
                ["pid": 8841, "name": "xcodebuild", "cpuPct": 165.0, "memoryBytes": 3_480_000_000.0],
                ["pid": 1405, "name": "bun", "cpuPct": 24.2, "memoryBytes": 890_000_000.0],
            ],
            "history": [
                ["cpuPct": 52.0, "memPct": 80.0, "tempC": 71.0],
                ["cpuPct": 64.0, "memPct": 83.0, "tempC": 76.5],
                ["cpuPct": 72.0, "memPct": 85.2, "tempC": 81.0],
                ["cpuPct": 78.6, "memPct": 87.0, "tempC": 84.2],
            ],
            "sampledAtMs": 1_796_417_400_000.0,
            "error": "",
        ]

        let offlineServer: [String: Any] = [
            "version": 1,
            "id": "node-linux",
            "name": "linux-server",
            "shortName": "Server",
            "hostname": "linux-server",
            "dnsName": "linux-server.example.ts.net",
            "tailscaleIp": "100.64.0.20",
            "os": "linux",
            "isLocal": false,
            "online": false,
            "agentReachable": false,
            "linkType": "offline",
            "relayRegion": "",
            "latencyMs": 0,
            "chip": "linux",
            "cpuCores": 0,
            "memoryTotalBytes": 0.0,
            "uptimeSec": 0,
            "cpu": ["totalPct": 0.0, "userPct": 0.0, "systemPct": 0.0, "idlePct": 0.0, "load1": 0.0, "load5": 0.0, "load15": 0.0],
            "memory": ["usedBytes": 0.0, "totalBytes": 0.0, "activeBytes": 0.0, "wiredBytes": 0.0, "compressedBytes": 0.0, "freeBytes": 0.0, "swapUsedBytes": 0.0, "swapTotalBytes": 0.0, "usedPct": 0.0, "pressure": "nominal"],
            "thermal": ["maxTempC": 0.0, "avgTempC": 0.0, "thermalState": "nominal", "fanRpm": 0, "sensors": []],
            "gpu": ["devicePct": 0.0, "rendererPct": 0.0, "memoryUsedBytes": 0.0],
            "disks": [],
            "network": ["rxBytesPerSec": 0.0, "txBytesPerSec": 0.0, "interfaceName": ""],
            "battery": ["present": false, "pct": 0, "charging": false, "pluggedIn": true],
            "topProcesses": [],
            "history": [],
            "sampledAtMs": 1_796_417_400_000.0,
            "error": "",
        ]

        let machines = includeOffline ? [mini2, mbp, mini1, offlineServer] : [mini2, mbp, mini1]
        return [
            "tailscaleAvailable": true,
            "tailnetName": "schroedernathan.github",
            "magicDnsSuffix": "example.ts.net",
            "tailscaleError": "",
            "serverListening": true,
            "serverPort": port,
            "serverError": "",
            "localId": "node-mini2",
            "onlineCount": 3,
            "reachableCount": 3,
            "totalCount": machines.count,
            "sampledAtMs": 1_796_417_400_000.0,
            "machines": machines,
        ]
    }
}

let exactModule: ExactModule.Type = FleetBarModule.self
#endif
