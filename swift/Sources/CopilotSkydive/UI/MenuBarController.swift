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
    private var voiceModeSubmenu: NSMenu?
    private var voiceModeItems: [VoiceInteractionMode: NSMenuItem] = [:]
    private var clearSpeakerProfilesMenuItem: NSMenuItem?
    private var interruptMenuItem: NSMenuItem?
    private var clearDesktopAnnotationsMenuItem: NSMenuItem?
    private var cursorSpeedItems: [CursorSpeedPreset: NSMenuItem] = [:]
    private var clickEffectSubmenu: NSMenu?
    private var clickEffectItems: [ClickEffectStyle: NSMenuItem] = [:]
    private var previewClickEffectMenuItem: NSMenuItem?
    private var displaySubmenu: NSMenu?
    private var supportSubmenu: NSMenu?
    private var endpointDiagnosticMenuItem: NSMenuItem?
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
    internal var confirmResetTCCPrompt: @MainActor () -> Bool = {
        if !isRunningUnderXCTest {
            NSApp.activate(ignoringOtherApps: true)
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "重置引导与系统权限（TCC）？"
        alert.informativeText = "将重置 Copilot Skydive 的首次引导状态，并通过 macOS tccutil 清除当前应用的所有系统权限记录，随后自动重新打开应用以重新授权。"
        alert.addButton(withTitle: "取消")
        let resetButton = alert.addButton(withTitle: "重置并重启")
        resetButton.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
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
    internal var supportSubmenuForTesting: NSMenu? { supportSubmenu }

    @MainActor
    internal var endpointDiagnosticMenuTitleForTesting: String? { endpointDiagnosticMenuItem?.title }

    @MainActor
    public func refreshHotKeyTapIfNeeded() {
        hotKeyManager?.refreshTapIfNeeded()
    }

    @MainActor
    public func clickEffectMenuState(for style: ClickEffectStyle) -> NSControl.StateValue? {
        clickEffectItems[style]?.state
    }

    @MainActor
    internal var clickEffectSubmenuForTesting: NSMenu? { clickEffectSubmenu }

    @MainActor
    internal var previewClickEffectMenuItemForTesting: NSMenuItem? { previewClickEffectMenuItem }

    @MainActor
    internal var clearDesktopAnnotationsMenuItemForTesting: NSMenuItem? { clearDesktopAnnotationsMenuItem }

    @MainActor
    public func voiceInteractionModeMenuState(for mode: VoiceInteractionMode) -> NSControl.StateValue? {
        voiceModeItems[mode]?.state
    }

    @MainActor
    internal var voiceModeSubmenuForTesting: NSMenu? { voiceModeSubmenu }

    @MainActor
    internal var clearSpeakerProfilesMenuItemForTesting: NSMenuItem? { clearSpeakerProfilesMenuItem }

    @MainActor
    internal var hotKeyManagerForTesting: GlobalHotKeyManager? { hotKeyManager }

    @MainActor
    internal var statusMenuForTesting: NSMenu? { statusItem?.menu }

    // Global hotkeys (CGEventTap primary + Carbon fallback) & Double-Escape monitors
    public static let doubleEscapeWindowSeconds: CFAbsoluteTime = 0.65
    internal static let escapeEchoSuppressWindowSeconds: CFAbsoluteTime = 0.15
    private let voiceHotKeyID: UInt32 = 1
    private let textHotKeyID: UInt32 = 2
    private var hotKeyManager: GlobalHotKeyManager?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private let shortcutDoubleEscapeDetector = DoubleEscapeDetector(
        windowSeconds: MenuBarController.doubleEscapeWindowSeconds
    )
    private var lastSuppressedEscapeTimestamp: CFAbsoluteTime? = nil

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
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        PhysicalInputMonitor.shared.setOwnMenuActive(false)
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
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
        SkydiveOwnWindowRegistry.shared.unregisterAll(for: ObjectIdentifier(self))
        PhysicalInputMonitor.shared.setOwnMenuActive(false)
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

        let voiceModeRootItem = NSMenuItem(title: "语音交互模式", action: nil, keyEquivalent: "")
        let voiceModeMenu = NSMenu(title: "语音交互模式")
        voiceModeMenu.autoenablesItems = false
        for mode in VoiceInteractionMode.allCases {
            let modeItem = NSMenuItem(
                title: mode.menuTitle,
                action: #selector(handleSelectVoiceInteractionMode(_:)),
                keyEquivalent: ""
            )
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.state = (state.voiceInteractionMode == mode) ? .on : .off
            voiceModeItems[mode] = modeItem
            voiceModeMenu.addItem(modeItem)
        }
        voiceModeMenu.addItem(NSMenuItem.separator())
        let clearProfilesItem = NSMenuItem(
            title: "清除本机声纹",
            action: #selector(handleClearSpeakerProfiles),
            keyEquivalent: ""
        )
        clearProfilesItem.target = self
        clearSpeakerProfilesMenuItem = clearProfilesItem
        voiceModeMenu.addItem(clearProfilesItem)
        voiceModeSubmenu = voiceModeMenu
        voiceModeRootItem.submenu = voiceModeMenu
        menu.addItem(voiceModeRootItem)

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

        let clearAnnotationsItem = NSMenuItem(
            title: "清空全部桌面标注",
            action: #selector(handleClearDesktopAnnotations),
            keyEquivalent: ""
        )
        clearAnnotationsItem.target = self
        clearDesktopAnnotationsMenuItem = clearAnnotationsItem
        menu.addItem(clearAnnotationsItem)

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
            title: "权限设置…",
            action: #selector(handleOpenPermissions),
            keyEquivalent: ""
        )
        permsItem.target = self
        menu.addItem(permsItem)

        let supportRootItem = NSMenuItem(title: "引导与支持", action: nil, keyEquivalent: "")
        let supportMenu = NSMenu(title: "引导与支持")
        supportMenu.autoenablesItems = false

        let resetOnboardingItem = NSMenuItem(
            title: "重置首次引导",
            action: #selector(handleResetOnboarding),
            keyEquivalent: ""
        )
        resetOnboardingItem.target = self
        supportMenu.addItem(resetOnboardingItem)

        let resetTCCItem = NSMenuItem(
            title: "重置引导与系统权限（TCC）",
            action: #selector(handleResetOnboardingAndTCC),
            keyEquivalent: ""
        )
        resetTCCItem.target = self
        supportMenu.addItem(resetTCCItem)

        supportMenu.addItem(NSMenuItem.separator())

        let endpointDisplay = config.resolvedEndpointHost ?? "未配置"
        let endpointItem = NSMenuItem(
            title: "服务端点：\(endpointDisplay)",
            action: nil,
            keyEquivalent: ""
        )
        endpointItem.isEnabled = false
        endpointDiagnosticMenuItem = endpointItem
        supportMenu.addItem(endpointItem)

        supportSubmenu = supportMenu
        supportRootItem.submenu = supportMenu
        menu.addItem(supportRootItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: "退出 Copilot Skydive",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        registerStatusItemOwnWindow()
        installOwnMenuTrackingObservers()
        updateStatusItem(for: state.phase)
    }

    @MainActor
    private func registerStatusItemOwnWindow() {
        guard let win = statusItem?.button?.window, win.windowNumber > 0 else { return }
        let frameCG = appKitRectToCG(win.frame)
        SkydiveOwnWindowRegistry.shared.setWindows(
            [.init(windowNumber: win.windowNumber, screenRectCG: frameCG)],
            for: ObjectIdentifier(self)
        )
    }

    @MainActor
    private func isOwnStatusMenu(_ menu: NSMenu?) -> Bool {
        guard let root = statusItem?.menu, var cur = menu else { return false }
        while true {
            if cur === root { return true }
            guard let parent = cur.supermenu else { return false }
            cur = parent
        }
    }

    @MainActor
    private func installOwnMenuTrackingObservers() {
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                let menu = note.object as? NSMenu
                MainActor.assumeIsolated {
                    guard let self, self.isOwnStatusMenu(menu) else { return }
                    self.registerStatusItemOwnWindow()
                    PhysicalInputMonitor.shared.setOwnMenuActive(true)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                let menu = note.object as? NSMenu
                MainActor.assumeIsolated {
                    guard let self, self.isOwnStatusMenu(menu) else { return }
                    PhysicalInputMonitor.shared.setOwnMenuActive(false)
                }
            }
            .store(in: &cancellables)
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

        state.$voiceInteractionMode
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                MainActor.assumeIsolated {
                    self?.updateVoiceInteractionModeMenuCheckmarks(for: mode)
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

        state.$isTextComposing
            .removeDuplicates()
            .sink { composing in
                PhysicalInputMonitor.shared.setTextComposing(composing)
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
                pulsePhase: activePulsePhase,
                mark: Self.menuBarMark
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
                pulsePhase: self.activePulsePhase,
                mark: Self.menuBarMark
            )
        }
    }

    @MainActor
    private func stopActivePulseTimer() {
        activePulseTimer?.invalidate()
        activePulseTimer = nil
    }

    // Keep the mark separate from the full-color app tile. AppKit tints its alpha mask.
    @MainActor private static let menuBarMark: NSImage = {
        if let url = Bundle.main.url(forResource: "BrandIcon", withExtension: "png"),
           let mark = NSImage(contentsOf: url) {
            return mark
        }
        // An unpackaged SwiftPM executable has no app resources.
        return NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil) ?? NSCursor.arrow.image
    }()

    static func makeMenuBarIcon(
        for phase: AgentPhase,
        isMuted: Bool,
        pulsePhase: CGFloat,
        mark: NSImage
    ) -> NSImage {
        let active = isActivePhase(phase)
        let muted = isMuted && !active
        let pulse = active ? 0.5 + 0.5 * sin(pulsePhase) : 0
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            let inset = 1 - pulse * 0.75
            mark.draw(in: bounds.insetBy(dx: inset, dy: inset), from: .zero,
                      operation: .sourceOver, fraction: muted ? 0.5 : 1,
                      respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            if muted, let context = NSGraphicsContext.current?.cgContext {
                // Cut a transparent gutter around the slash so it stays legible in either appearance.
                context.saveGState()
                context.setLineCap(.round)
                let slash = [CGPoint(x: 2, y: 2), CGPoint(x: 16, y: 16)]
                context.setBlendMode(.clear)
                context.setLineWidth(3.5)
                context.strokeLineSegments(between: slash)
                context.setBlendMode(.normal)
                context.setStrokeColor(NSColor.black.cgColor)
                context.setLineWidth(1.5)
                context.strokeLineSegments(between: slash)
                context.restoreGState()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Copilot Skydive"
        return image
    }

    // MARK: - Menu Actions

    @MainActor
    @objc private func handleToggleVoice() {
        state.onToggleVoice?()
    }

    @MainActor
    private func updateVoiceInteractionModeMenuCheckmarks(for mode: VoiceInteractionMode) {
        for (key, item) in voiceModeItems {
            item.state = (key == mode) ? .on : .off
        }
    }

    @MainActor
    @objc private func handleSelectVoiceInteractionMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let mode = VoiceInteractionMode.parse(raw)
        state.setVoiceInteractionMode(mode, persist: true)
        updateVoiceInteractionModeMenuCheckmarks(for: mode)
    }

    @MainActor
    @objc private func handleClearSpeakerProfiles() {
        state.onClearSpeakerProfiles?()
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
    @objc private func handleClearDesktopAnnotations() {
        state.requestClearDesktopAnnotations()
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
    @objc private func handleResetOnboarding() {
        state.onResetOnboarding?()
    }

    @MainActor
    @objc private func handleResetOnboardingAndTCC() {
        guard confirmResetTCCPrompt() else { return }
        state.onResetOnboardingAndTCC?()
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

        let reviewKeyInterceptor = state.reviewKeyInterceptor
        let doubleEscapeDetector = shortcutDoubleEscapeDetector
        reviewKeyInterceptor.setOnConsumedEscape {
            doubleEscapeDetector.reset()
        }
        let manager = GlobalHotKeyManager(
            bindings: bindings,
            keyDownInterceptor: { keyCode, flags, isAutoRepeat, isSynthetic in
                reviewKeyInterceptor.handleKeyDown(
                    keyCode: keyCode,
                    flags: flags,
                    isAutoRepeat: isAutoRepeat,
                    isSynthetic: isSynthetic
                )
            },
            keyUpInterceptor: { keyCode, isSynthetic in
                reviewKeyInterceptor.handleKeyUp(keyCode: keyCode, isSynthetic: isSynthetic)
            },
            physicalMonitor: .shared,
            onPassThroughKeyDown: { [weak self] keyCode, flags, isAutoRepeat, isSynthetic, timestamp in
                self?.handleObservedKeyDown(
                    keyCode: keyCode,
                    flags: flags,
                    isAutoRepeat: isAutoRepeat,
                    isSynthetic: isSynthetic,
                    timestamp: timestamp
                )
            },
            onRelease: { [weak self] releasedID in
                self?.dispatchHotKeyRelease(id: releasedID)
            },
            onTrigger: { [weak self] firedID in
                self?.dispatchHotKey(id: firedID)
            }
        )
        hotKeyManager = manager
        manager.start()
    }

    @MainActor
    private func dispatchHotKey(id: UInt32) {
        switch id {
        case voiceHotKeyID:
            if state.voiceInteractionMode == .pushToTalk {
                if !state.isVoiceActive {
                    state.onToggleVoice?()
                }
                state.onPushToTalkStateChanged?(true)
            } else {
                state.onToggleVoice?()
            }
        case textHotKeyID:
            onFocusText()
        default:
            break
        }
    }

    @MainActor
    private func dispatchHotKeyRelease(id: UInt32) {
        guard id == voiceHotKeyID, state.voiceInteractionMode == .pushToTalk else { return }
        state.onPushToTalkStateChanged?(false)
    }

    @MainActor
    @discardableResult
    internal func handleObservedKeyDown(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        isSynthetic: Bool = false,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        guard !isAutoRepeat, !isSynthetic else { return false }
        let relevantMods = flags.intersection(GlobalHotKeyMatcher.relevantModifiers)
        if keyCode == DoubleEscapeDetector.escapeKeyCode && !relevantMods.isEmpty {
            shortcutDoubleEscapeDetector.reset()
            return false
        }
        if state.isTextComposing {
            shortcutDoubleEscapeDetector.reset()
            return false
        }
        // Suppress async EventTap echoes of an Escape keypress already consumed locally (busy interrupt or composing exit).
        if keyCode == DoubleEscapeDetector.escapeKeyCode,
           let lastSuppressed = lastSuppressedEscapeTimestamp,
           abs(timestamp - lastSuppressed) <= Self.escapeEchoSuppressWindowSeconds {
            shortcutDoubleEscapeDetector.reset()
            return false
        }
        guard shortcutDoubleEscapeDetector.recordKeyDown(keyCode: keyCode, timestamp: timestamp) else {
            return false
        }
        shortcutDoubleEscapeDetector.reset()
        let wasBusyBeforeTrigger = NativeHUDInteraction.isBusyPhase(state.phase)
        if let onDoubleEscape = state.onDoubleEscape {
            onDoubleEscape()
        } else if wasBusyBeforeTrigger {
            state.onInterrupt?()
        } else if state.hasDesktopAnnotations {
            state.requestClearDesktopAnnotations()
        }
        if wasBusyBeforeTrigger {
            lastSuppressedEscapeTimestamp = timestamp
        }
        return true
    }

    @MainActor
    @discardableResult
    internal func handleLocalKeyDown(
        keyCode: CGKeyCode,
        flags: CGEventFlags = [],
        isAutoRepeat: Bool = false,
        isSynthetic: Bool = false,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        guard !isSynthetic else { return false }
        if state.reviewKeyInterceptor.handleKeyDown(
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            isSynthetic: isSynthetic
        ) {
            shortcutDoubleEscapeDetector.reset()
            if keyCode == DoubleEscapeDetector.escapeKeyCode {
                lastSuppressedEscapeTimestamp = timestamp
            }
            return true
        }
        if state.isTextComposing {
            shortcutDoubleEscapeDetector.reset()
            if keyCode == DoubleEscapeDetector.escapeKeyCode {
                lastSuppressedEscapeTimestamp = timestamp
            }
            return false
        }
        // Single Escape while Copilot Skydive itself is focused & busy interrupts immediately.
        if keyCode == DoubleEscapeDetector.escapeKeyCode, !isAutoRepeat {
            let relevantMods = flags.intersection(GlobalHotKeyMatcher.relevantModifiers)
            let phase = state.phase
            if relevantMods.isEmpty && (phase == .thinking || phase == .working || phase == .responding) {
                shortcutDoubleEscapeDetector.reset()
                lastSuppressedEscapeTimestamp = timestamp
                state.onInterrupt?()
                return true
            }
        }
        // Fallback local Double-Escape when CGEventTap is unavailable so single Esc is never double-counted.
        if !(hotKeyManager?.isCGEventTapActive ?? false) {
            _ = handleObservedKeyDown(
                keyCode: keyCode,
                flags: flags,
                isAutoRepeat: isAutoRepeat,
                isSynthetic: isSynthetic,
                timestamp: timestamp
            )
        }
        return false
    }

    @MainActor
    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            let isSynthetic = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData
            let keyCode = CGKeyCode(event.keyCode)
            if event.type == .keyUp {
                let swallowed = self.state.reviewKeyInterceptor.handleKeyUp(keyCode: keyCode, isSynthetic: isSynthetic)
                return swallowed ? nil : event
            }
            let flags = event.cgEvent?.flags ?? []
            let isRepeat = event.isARepeat
            let now = CFAbsoluteTimeGetCurrent()
            let intercepted = MainActor.assumeIsolated { () -> Bool in
                self.handleLocalKeyDown(
                    keyCode: keyCode,
                    flags: flags,
                    isAutoRepeat: isRepeat,
                    isSynthetic: isSynthetic,
                    timestamp: now
                )
            }
            return intercepted ? nil : event
        }
        // Passive global fallback for Double-Escape when CGEventTap is unavailable (e.g. prior to Accessibility grant).
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            let isSynthetic = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == VirtualInput.syntheticEventUserData
            let flags = event.cgEvent?.flags ?? []
            let isRepeat = event.isARepeat
            let keyCode = CGKeyCode(event.keyCode)
            let now = CFAbsoluteTimeGetCurrent()
            Task { @MainActor [weak self] in
                guard let self, !(self.hotKeyManager?.isCGEventTapActive ?? false) else { return }
                _ = self.handleObservedKeyDown(
                    keyCode: keyCode,
                    flags: flags,
                    isAutoRepeat: isRepeat,
                    isSynthetic: isSynthetic,
                    timestamp: now
                )
            }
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
