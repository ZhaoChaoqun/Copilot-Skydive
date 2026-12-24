import AppKit
import Carbon
import Combine
import Foundation

/// Manages the native macOS menu bar status item, dropdown actions, and global/local hotkeys.
public final class MenuBarController: NSObject {
    private let state: AppState
    private let config: EnvConfig
    private let onToggleComposer: () -> Void
    private let onFocusText: () -> Void

    public var voiceHotkey: VoiceHotkeySpec { config.voiceHotkey }

    private var statusItem: NSStatusItem?
    private var statusHeaderItem: NSMenuItem?
    private var voiceMenuItem: NSMenuItem?
    private var interruptMenuItem: NSMenuItem?
    private var cursorSpeedItems: [CursorSpeedPreset: NSMenuItem] = [:]
    private var clickEffectSubmenu: NSMenu?
    private var clickEffectItems: [ClickEffectStyle: NSMenuItem] = [:]
    private var previewClickEffectMenuItem: NSMenuItem?
    private var displaySubmenu: NSMenu?
    private var followsDisplaysMenuItem: NSMenuItem?
    private var autoMultiDisplayMenuItem: NSMenuItem?
    private var lockedDisplayItems: [CGDirectDisplayID: NSMenuItem] = [:]
    private var fallbackLockedDisplayItem: NSMenuItem?
    private var lastBuiltDisplays: [DisplayDescriptor] = []
    private var cancellables: Set<AnyCancellable> = []
    private var activePulseTimer: Timer?
    private var activePulsePhase: CGFloat = 0.0

    internal var onlineDisplaysProvider: () -> [DisplayDescriptor] = {
        DisplayDescriptor.currentOnlineDisplays()
    }

    @MainActor
    public var voiceMenuTitle: String? { voiceMenuItem?.title }

    @MainActor
    public var voiceMenuState: NSControl.StateValue? { voiceMenuItem?.state }

    @MainActor
    public var followsDisplaysMenuState: NSControl.StateValue? { followsDisplaysMenuItem?.state }

    @MainActor
    public var autoMultiDisplayMenuState: NSControl.StateValue? { autoMultiDisplayMenuItem?.state }

    @MainActor
    public func lockedDisplayMenuState(for displayID: CGDirectDisplayID) -> NSControl.StateValue? {
        lockedDisplayItems[displayID]?.state
    }

    @MainActor
    internal var displaySubmenuForTesting: NSMenu? { displaySubmenu }

    @MainActor
    public func clickEffectMenuState(for style: ClickEffectStyle) -> NSControl.StateValue? {
        clickEffectItems[style]?.state
    }

    @MainActor
    internal var clickEffectSubmenuForTesting: NSMenu? { clickEffectSubmenu }

    @MainActor
    internal var previewClickEffectMenuItemForTesting: NSMenuItem? { previewClickEffectMenuItem }

    // Global hotkeys (CGEventTap primary + Carbon fallback) & local AppKit Escape monitor
    private let voiceHotKeyID: UInt32 = 1
    private let textHotKeyID: UInt32 = 2
    private var hotKeyManager: GlobalHotKeyManager?
    private var localKeyMonitor: Any?

    @MainActor
    public init(
        state: AppState,
        config: EnvConfig = .shared,
        onToggleComposer: @escaping () -> Void,
        onFocusText: @escaping () -> Void
    ) {
        self.state = state
        self.config = config
        self.onToggleComposer = onToggleComposer
        self.onFocusText = onFocusText
        super.init()

        setupStatusItem()
        observeState()
        setupHotKeyManager()
        installLocalKeyMonitor()
    }

    deinit {
        activePulseTimer?.invalidate()
        activePulseTimer = nil
        hotKeyManager?.stop()
        hotKeyManager = nil
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        cancellables.removeAll()
    }

    /// Cleanly tears down status item, hotkeys, and event monitors.
    @MainActor
    public func stop() {
        stopActivePulseTimer()
        hotKeyManager?.stop()
        hotKeyManager = nil
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        cancellables.removeAll()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    // MARK: - Status Item & Menu

    @MainActor
    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        let menu = NSMenu()
        menu.autoenablesItems = false

        let header = NSMenuItem(title: "Copilot Skydive · 就绪", action: nil, keyEquivalent: "")
        header.isEnabled = false
        statusHeaderItem = header
        menu.addItem(header)

        menu.addItem(NSMenuItem.separator())

        let voiceItem = NSMenuItem(
            title: "语音输入：已关闭 (\(config.voiceHotkeyDisplayLabel))",
            action: #selector(handleToggleVoice),
            keyEquivalent: ""
        )
        voiceItem.target = self
        voiceItem.state = .off
        voiceMenuItem = voiceItem
        menu.addItem(voiceItem)

        let textItem = NSMenuItem(
            title: "键入指令 (⌥K)",
            action: #selector(handleFocusText),
            keyEquivalent: ""
        )
        textItem.target = self
        menu.addItem(textItem)

        let composerItem = NSMenuItem(
            title: "显示 / 隐藏悬浮胶囊",
            action: #selector(handleToggleComposer),
            keyEquivalent: ""
        )
        composerItem.target = self
        menu.addItem(composerItem)

        let interruptItem = NSMenuItem(
            title: "中断当前任务 (双击 Esc)",
            action: #selector(handleInterrupt),
            keyEquivalent: ""
        )
        interruptItem.target = self
        interruptMenuItem = interruptItem
        menu.addItem(interruptItem)

        menu.addItem(NSMenuItem.separator())

        let speedRootItem = NSMenuItem(title: "指针移动速度", action: nil, keyEquivalent: "")
        let speedSubmenu = NSMenu()
        speedSubmenu.autoenablesItems = false
        for preset in CursorSpeedPreset.allCases {
            let presetItem = NSMenuItem(
                title: preset.menuTitle,
                action: #selector(handleSelectCursorSpeed(_:)),
                keyEquivalent: ""
            )
            presetItem.target = self
            presetItem.representedObject = preset.rawValue
            presetItem.state = (state.cursorSpeedPreset == preset) ? .on : .off
            cursorSpeedItems[preset] = presetItem
            speedSubmenu.addItem(presetItem)
        }
        speedRootItem.submenu = speedSubmenu
        menu.addItem(speedRootItem)

        let clickEffectRootItem = NSMenuItem(title: "点击动效", action: nil, keyEquivalent: "")
        let clickEffectMenu = NSMenu(title: "点击动效")
        clickEffectMenu.autoenablesItems = false
        for style in ClickEffectStyle.allCases {
            let styleItem = NSMenuItem(
                title: style.menuTitle,
                action: #selector(handleSelectClickEffectStyle(_:)),
                keyEquivalent: ""
            )
            styleItem.target = self
            styleItem.representedObject = style.rawValue
            styleItem.state = (state.clickEffectStyle == style) ? .on : .off
            clickEffectItems[style] = styleItem
            clickEffectMenu.addItem(styleItem)
        }
        clickEffectMenu.addItem(NSMenuItem.separator())
        let previewItem = NSMenuItem(
            title: "预览点击动效",
            action: #selector(handlePreviewClickEffect),
            keyEquivalent: ""
        )
        previewItem.target = self
        previewItem.isEnabled = (state.clickEffectStyle != .off)
        previewClickEffectMenuItem = previewItem
        clickEffectMenu.addItem(previewItem)
        clickEffectSubmenu = clickEffectMenu
        clickEffectRootItem.submenu = clickEffectMenu
        menu.addItem(clickEffectRootItem)

        let displayRootItem = NSMenuItem(title: "多屏显示", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu(title: "多屏显示")
        displayMenu.autoenablesItems = false
        displayMenu.delegate = self
        self.displaySubmenu = displayMenu
        rebuildDisplaySubmenu()
        displayRootItem.submenu = displayMenu
        menu.addItem(displayRootItem)

        let notesItem = NSMenuItem(
            title: "历史记录与长期记忆",
            action: #selector(handleOpenNotes),
            keyEquivalent: ""
        )
        notesItem.target = self
        menu.addItem(notesItem)

        let permsItem = NSMenuItem(
            title: "系统权限检查…",
            action: #selector(handleOpenPermissions),
            keyEquivalent: ""
        )
        permsItem.target = self
        menu.addItem(permsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: "退出 Copilot Skydive",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        updateStatusItem(for: state.phase)
    }

    @MainActor
    private func observeState() {
        Publishers.MergeMany(
            state.$phase.map { _ in () }.eraseToAnyPublisher(),
            state.$isVoiceActive.map { _ in () }.eraseToAnyPublisher(),
            state.$isMuted.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateStatusItem(for: self.state.phase)
            }
        }
        .store(in: &cancellables)

        state.$cursorSpeedPreset
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] preset in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (key, item) in self.cursorSpeedItems {
                        item.state = (key == preset) ? .on : .off
                    }
                }
            }
            .store(in: &cancellables)

        state.$clickEffectStyle
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] style in
                MainActor.assumeIsolated {
                    self?.updateClickEffectMenuCheckmarks(for: style)
                }
            }
            .store(in: &cancellables)

        Publishers.MergeMany(
            state.$followsDisplays.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$singleDisplayMode.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            state.$selectedDisplayID.removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            MainActor.assumeIsolated {
                self?.updateDisplayMenuCheckmarks()
            }
        }
        .store(in: &cancellables)

        state.$permissions
            .map(\.accessibility)
            .removeDuplicates()
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.hotKeyManager?.refreshTapIfNeeded()
            }
            .store(in: &cancellables)
    }

    @MainActor
    private func updateStatusItem(for phase: AgentPhase) {
        let statusLabel: String
        switch phase {
        case .idle:
            statusLabel = "就绪"
        case .listening:
            statusLabel = "正在聆听"
        case .composing:
            statusLabel = "键入指令"
        case .thinking:
            statusLabel = "思考中"
        case .working:
            statusLabel = "执行中"
        case .responding:
            statusLabel = "正在回复"
        case .muted:
            statusLabel = "已静音"
        }

        let isActive = Self.isActivePhase(phase)
        if isActive {
            startActivePulseTimerIfNeeded()
        } else {
            stopActivePulseTimer()
            activePulsePhase = 0.0
        }

        if let button = statusItem?.button {
            button.image = Self.makeMenuBarIcon(
                for: phase,
                isMuted: state.isMuted || phase == .muted,
                pulsePhase: activePulsePhase
            )
            button.toolTip = "Copilot Skydive · \(statusLabel)"
        }

        statusHeaderItem?.title = "Copilot Skydive · \(statusLabel)"
        let hotkeyLabel = config.voiceHotkeyDisplayLabel
        if state.isVoiceActive {
            voiceMenuItem?.state = .on
            voiceMenuItem?.title = state.isMuted ? "语音输入：已开启·静音 (\(hotkeyLabel))" : "语音输入：已开启 (\(hotkeyLabel))"
        } else {
            voiceMenuItem?.state = .off
            voiceMenuItem?.title = "语音输入：已关闭 (\(hotkeyLabel))"
        }
        interruptMenuItem?.isEnabled = isActive
    }

    private static func isActivePhase(_ phase: AgentPhase) -> Bool {
        switch phase {
        case .listening, .thinking, .working, .responding:
            return true
        case .idle, .composing, .muted:
            return false
        }
    }

    @MainActor
    private func startActivePulseTimerIfNeeded() {
        guard activePulseTimer == nil else { return }
        let timer = Timer(
            timeInterval: 0.14,
            target: self,
            selector: #selector(handleActivePulseTick(_:)),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        activePulseTimer = timer
    }

    @MainActor
    @objc private func handleActivePulseTick(_ timer: Timer) {
        guard Self.isActivePhase(self.state.phase) else {
            self.stopActivePulseTimer()
            return
        }
        self.activePulsePhase = (self.activePulsePhase + 0.22).truncatingRemainder(dividingBy: .pi * 2.0)
        if let button = self.statusItem?.button {
            button.image = Self.makeMenuBarIcon(
                for: self.state.phase,
                isMuted: self.state.isMuted,
                pulsePhase: self.activePulsePhase
            )
        }
    }

    @MainActor
    private func stopActivePulseTimer() {
        activePulseTimer?.invalidate()
        activePulseTimer = nil
    }

    /// Procedural 18×18pt macOS template vector emblem matching the Copilot Skydive brand mark:
    /// an 8-lobed scalloped cloud outline framing a crisp centered tilted cursor arrow.
    /// `isTemplate = true` lets AppKit render crisp dark ink on light menu bars and white ink on dark menu bars.
    private static func makeMenuBarIcon(
        for phase: AgentPhase,
        isMuted: Bool,
        pulsePhase: CGFloat
    ) -> NSImage {
        let iconSize = NSSize(width: 18, height: 18)
        let isActive = isActivePhase(phase)

        let image = NSImage(size: iconSize, flipped: false) { _ in
            let center = NSPoint(x: 9.0, y: 9.0)

            if isMuted && !isActive {
                // Muted variant: softened 8-lobed scalloped cloud + cursor arrow crossed by a crisp diagonal slash
                let cloud = Self.makeScallopedCloudPath(center: center, outerRadius: 7.2)
                cloud.lineWidth = 1.35
                NSColor.black.withAlphaComponent(0.55).setStroke()
                cloud.stroke()

                let cursor = Self.makeCursorArrowPath(center: center, scale: 6.7)
                NSColor.black.withAlphaComponent(0.45).setFill()
                cursor.fill()

                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 3.0, y: 3.0))
                slash.line(to: NSPoint(x: 15.0, y: 15.0))
                slash.lineWidth = 1.45
                slash.lineCapStyle = .round
                NSColor.black.setStroke()
                slash.stroke()
                return true
            }

            if isActive {
                // Active variant: bold filled 8-lobed scalloped cloud with knocked-out tilted cursor arrow
                // (even-odd winding) framed by a gently breathing outer scalloped resonance outline.
                let pulseWave = 0.5 + 0.5 * sin(pulsePhase)
                let cloudPath = Self.makeScallopedCloudPath(center: center, outerRadius: 6.55)
                let cutoutCursor = Self.makeCursorArrowPath(center: center, scale: 6.6)
                cloudPath.append(cutoutCursor)
                cloudPath.windingRule = .evenOdd
                NSColor.black.setFill()
                cloudPath.fill()

                let haloRadius: CGFloat = 7.85 + 0.30 * pulseWave
                let haloPath = Self.makeScallopedCloudPath(center: center, outerRadius: haloRadius)
                haloPath.lineWidth = 0.9
                NSColor.black.withAlphaComponent(0.30 + 0.45 * pulseWave).setStroke()
                haloPath.stroke()

                return true
            }

            // Idle / Composing variant: crisp 8-lobed scalloped cloud outline + centered tilted cursor arrow
            let cloudOutline = Self.makeScallopedCloudPath(center: center, outerRadius: 7.25)
            cloudOutline.lineWidth = 1.45
            NSColor.black.withAlphaComponent(0.95).setStroke()
            cloudOutline.stroke()

            let cursorArrow = Self.makeCursorArrowPath(center: center, scale: 6.8)
            NSColor.black.setFill()
            cursorArrow.fill()

            return true
        }

        image.isTemplate = true
        image.accessibilityDescription = "Copilot Skydive"
        return image
    }

    /// Builds a symmetrical 8-lobed scalloped cloud silhouette centered at `center` with peak radius `outerRadius`.
    private static func makeScallopedCloudPath(center: NSPoint, outerRadius: CGFloat) -> NSBezierPath {
        let lobeCount = 8
        let ringRadius = outerRadius * (4.80 / 7.25)
        let lobeRadius = outerRadius * (2.45 / 7.25)
        let halfStep = CGFloat.pi / CGFloat(lobeCount)

        let perp = ringRadius * sin(halfStep)
        let valleyRadius = ringRadius * cos(halfStep) + sqrt(max(0.0, lobeRadius * lobeRadius - perp * perp))
        let alphaRad = atan2(valleyRadius * sin(halfStep), valleyRadius * cos(halfStep) - ringRadius)
        let alphaDeg = alphaRad * 180.0 / .pi

        let path = NSBezierPath()
        let stepRad = (2.0 * CGFloat.pi) / CGFloat(lobeCount)

        for index in 0..<lobeCount {
            let thetaRad = CGFloat.pi * 0.5 + CGFloat(index) * stepRad
            let thetaDeg = thetaRad * 180.0 / .pi
            let lobeCenter = NSPoint(
                x: center.x + ringRadius * cos(thetaRad),
                y: center.y + ringRadius * sin(thetaRad)
            )
            path.appendArc(
                withCenter: lobeCenter,
                radius: lobeRadius,
                startAngle: thetaDeg - alphaDeg,
                endAngle: thetaDeg + alphaDeg,
                clockwise: false
            )
        }

        path.close()
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        return path
    }

    /// Builds a crisp upper-left-pointing tilted macOS/Skydive cursor arrow centered optically at `center`.
    private static func makeCursorArrowPath(center: NSPoint, scale: CGFloat) -> NSBezierPath {
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: center.x + x * scale, y: center.y + y * scale)
        }

        let path = NSBezierPath()
        path.move(to: pt(-0.40, 0.49))        // Upper-left arrow tip
        path.line(to: pt(-0.22, -0.40))       // Lower-left barb
        path.line(to: pt(0.01, -0.19))        // Inner-left notch
        path.line(to: pt(0.20, -0.49))        // Stem bottom-left
        path.curve(
            to: pt(0.37, -0.38),              // Stem bottom-right (smoothly rounded stem end)
            controlPoint1: pt(0.232, -0.541),
            controlPoint2: pt(0.402, -0.431)
        )
        path.line(to: pt(0.18, -0.08))        // Inner-right notch
        path.line(to: pt(0.44, 0.02))         // Right barb
        path.close()
        path.lineJoinStyle = .round
        return path
    }

    // MARK: - Menu Actions

    @MainActor
    @objc private func handleToggleVoice() {
        state.onToggleVoice?()
    }

    @MainActor
    @objc private func handleFocusText() {
        onFocusText()
    }

    @MainActor
    @objc private func handleToggleComposer() {
        onToggleComposer()
    }

    @MainActor
    @objc private func handleInterrupt() {
        state.onInterrupt?()
    }

    @MainActor
    @objc private func handleSelectCursorSpeed(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let preset = CursorSpeedPreset(rawValue: raw) else { return }
        state.setCursorSpeedPreset(preset, persist: true)
    }

    @MainActor
    private func updateClickEffectMenuCheckmarks(for style: ClickEffectStyle) {
        for (key, item) in clickEffectItems {
            item.state = (key == style) ? .on : .off
        }
        previewClickEffectMenuItem?.isEnabled = (style != .off)
    }

    @MainActor
    @objc private func handleSelectClickEffectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = ClickEffectStyle(rawValue: raw) else { return }
        state.setClickEffectStyle(style, persist: true)
        updateClickEffectMenuCheckmarks(for: style)
    }

    @MainActor
    @objc private func handlePreviewClickEffect() {
        let center = activeDisplayCenterCG()
        let isDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        state.triggerClickRipple(at: center, targetWindowRect: nil, isDarkBackdrop: isDark)
    }

    @MainActor
    private func activeDisplayCenterCG() -> CGPoint {
        if let screen = ActiveDisplayResolver.currentActiveScreen(),
           let displayID = ActiveDisplayResolver.displayID(for: screen) {
            let bounds = CGDisplayBounds(displayID)
            if bounds.width > 0, bounds.height > 0 {
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
        }
        if state.activeCapturedDisplayID != 0 {
            let bounds = CGDisplayBounds(state.activeCapturedDisplayID)
            if bounds.width > 0, bounds.height > 0 {
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
        }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        if mainBounds.width > 0, mainBounds.height > 0 {
            return CGPoint(x: mainBounds.midX, y: mainBounds.midY)
        }
        return CGPoint(x: 756, y: 491)
    }

    @MainActor
    private func rebuildDisplaySubmenu() {
        guard let menu = displaySubmenu else { return }
        menu.removeAllItems()
        lockedDisplayItems.removeAll()
        fallbackLockedDisplayItem = nil

        let followsItem = NSMenuItem(
            title: "跟随鼠标所在屏幕",
            action: #selector(handleToggleFollowsDisplays),
            keyEquivalent: ""
        )
        followsItem.target = self
        followsDisplaysMenuItem = followsItem
        menu.addItem(followsItem)

        menu.addItem(NSMenuItem.separator())

        let autoItem = NSMenuItem(
            title: "多屏自动模式",
            action: #selector(handleSelectAutoMultiDisplay),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoMultiDisplayMenuItem = autoItem
        menu.addItem(autoItem)

        let displays = onlineDisplaysProvider()
        lastBuiltDisplays = displays
        if displays.isEmpty {
            let fallback = NSMenuItem(
                title: "锁定当前屏幕",
                action: #selector(handleSelectLockedDisplay(_:)),
                keyEquivalent: ""
            )
            fallback.target = self
            fallbackLockedDisplayItem = fallback
            menu.addItem(fallback)
        } else {
            for (idx, display) in displays.enumerated() {
                let displayLabel = display.name.isEmpty ? "显示器 \(idx + 1)" : display.name
                let suffix = display.isMain ? "（主屏幕）" : ""
                let item = NSMenuItem(
                    title: "锁定屏幕：\(displayLabel)\(suffix)",
                    action: #selector(handleSelectLockedDisplay(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NSNumber(value: display.displayID)
                lockedDisplayItems[display.displayID] = item
                menu.addItem(item)
            }
        }

        updateDisplayMenuCheckmarks()
    }

    @MainActor
    private func updateDisplayMenuCheckmarks() {
        followsDisplaysMenuItem?.state = state.followsDisplays ? .on : .off
        autoMultiDisplayMenuItem?.state = state.singleDisplayMode ? .off : .on

        let effectiveSelectedID: CGDirectDisplayID? = {
            if let selected = state.selectedDisplayID, selected != 0 {
                return selected
            }
            return lastBuiltDisplays.first(where: \.isMain)?.displayID ?? lastBuiltDisplays.first?.displayID
        }()
        for (displayID, item) in lockedDisplayItems {
            let isLockedToThisDisplay = state.singleDisplayMode && (displayID == effectiveSelectedID)
            item.state = isLockedToThisDisplay ? .on : .off
        }
        fallbackLockedDisplayItem?.state = state.singleDisplayMode ? .on : .off
    }

    @MainActor
    @objc private func handleToggleFollowsDisplays() {
        state.followsDisplays.toggle()
        updateDisplayMenuCheckmarks()
    }

    @MainActor
    @objc private func handleSelectAutoMultiDisplay() {
        state.singleDisplayMode = false
        state.selectedDisplayID = nil
        updateDisplayMenuCheckmarks()
    }

    @MainActor
    @objc private func handleSelectLockedDisplay(_ sender: NSMenuItem) {
        if let num = sender.representedObject as? NSNumber {
            let displayID = CGDirectDisplayID(num.uint32Value)
            state.selectedDisplayID = (displayID != 0) ? displayID : nil
        }
        state.singleDisplayMode = true
        updateDisplayMenuCheckmarks()
    }

    @MainActor
    @objc private func handleOpenNotes() {
        state.onOpenNotes?()
    }

    @MainActor
    @objc private func handleOpenPermissions() {
        state.onOpenPermissions?()
    }

    @MainActor
    @objc private func handleQuit() {
        if let onQuit = state.onQuit {
            onQuit()
        } else {
            NSApp.terminate(nil)
        }
    }

    // MARK: - Global Hotkeys & Local Monitors

    @MainActor
    private func setupHotKeyManager() {
        let hotkey = config.voiceHotkey
        let bindings: [GlobalHotKeyMatcher.Binding] = [
            // Configurable Voice summon hotkey (default Control + Option + Space / ⌃⌥Space) -> Toggle Voice
            GlobalHotKeyMatcher.Binding(
                id: voiceHotKeyID,
                keyCode: hotkey.keyCode,
                modifiers: hotkey.cgEventModifierFlags,
                label: hotkey.displayLabel
            ),
            // Option + K (keyCode 40) -> Focus Text Composer
            GlobalHotKeyMatcher.Binding(
                id: textHotKeyID,
                keyCode: UInt32(kVK_ANSI_K),
                modifiers: .maskAlternate,
                label: "⌥K"
            )
        ]

        let manager = GlobalHotKeyManager(bindings: bindings) { [weak self] firedID in
            self?.dispatchHotKey(id: firedID)
        }
        hotKeyManager = manager
        manager.start()
    }

    @MainActor
    private func dispatchHotKey(id: UInt32) {
        switch id {
        case voiceHotKeyID:
            state.onToggleVoice?()
        case textHotKeyID:
            onFocusText()
        default:
            break
        }
    }

    @MainActor
    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Escape (keyCode 53) interrupts busy agent phases only when NOT inline text composing
            // (single Escape while composing is handled by FloatingKeyPanel.cancelOperation to dismiss input).
            if event.keyCode == 53 {
                let intercepted = MainActor.assumeIsolated { () -> Bool in
                    guard !self.state.isTextComposing else { return false }
                    let phase = self.state.phase
                    if phase == .thinking || phase == .working || phase == .responding {
                        self.state.onInterrupt?()
                        return true
                    }
                    return false
                }
                if intercepted {
                    return nil
                }
            }
            return event
        }
    }
}

extension MenuBarController: NSMenuDelegate {
    @MainActor
    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === displaySubmenu {
            rebuildDisplaySubmenu()
        }
    }
}
