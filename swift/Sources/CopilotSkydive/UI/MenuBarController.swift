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
    private var cancellables: Set<AnyCancellable> = []
    private var activePulseTimer: Timer?
    private var activePulsePhase: CGFloat = 0.0

    @MainActor
    public var voiceMenuTitle: String? { voiceMenuItem?.title }

    @MainActor
    public var voiceMenuState: NSControl.StateValue? { voiceMenuItem?.state }

    // Carbon global hotkeys & local AppKit Escape monitor
    private let hotKeySignature: OSType = 0x534B5944 // 'SKYD'
    private let voiceHotKeyID: UInt32 = 1
    private let textHotKeyID: UInt32 = 2
    private var eventHandlerRef: EventHandlerRef?
    private var voiceHotKeyRef: EventHotKeyRef?
    private var textHotKeyRef: EventHotKeyRef?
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
        registerHotKeys()
        installLocalKeyMonitor()
    }

    deinit {
        activePulseTimer?.invalidate()
        activePulseTimer = nil
        unregisterHotKeysSync()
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
        unregisterHotKeysSync()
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
            title: "中断当前任务 (Esc)",
            action: #selector(handleInterrupt),
            keyEquivalent: ""
        )
        interruptItem.target = self
        interruptMenuItem = interruptItem
        menu.addItem(interruptItem)

        menu.addItem(NSMenuItem.separator())

        let notesItem = NSMenuItem(
            title: "历史笔记与摘要",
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

    // MARK: - Global Carbon Hotkeys & Local Monitors

    private func registerHotKeys() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }

            let controller = Unmanaged<MenuBarController>.fromOpaque(userData).takeUnretainedValue()
            let firedID = hotKeyID.id
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    controller.dispatchHotKey(id: firedID)
                }
            }
            return noErr
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        // Configurable Voice summon hotkey (default Option + Shift + Space / ⌥⇧Space) -> Toggle Voice
        let hotkey = config.voiceHotkey
        let voiceID = EventHotKeyID(signature: hotKeySignature, id: voiceHotKeyID)
        let voiceStatus = RegisterEventHotKey(
            hotkey.keyCode,
            hotkey.carbonModifiers,
            voiceID,
            GetApplicationEventTarget(),
            0,
            &voiceHotKeyRef
        )
        if voiceStatus != noErr {
            NSLog(
                "[CopilotSkydive] Warning: RegisterEventHotKey failed for voice hotkey %@ (keyCode=%u, mods=0x%X, OSStatus=%d)",
                hotkey.displayLabel,
                hotkey.keyCode,
                hotkey.carbonModifiers,
                Int(voiceStatus)
            )
        }

        // Option + K (keyCode 40) -> Focus Text Composer
        let textID = EventHotKeyID(signature: hotKeySignature, id: textHotKeyID)
        let textStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_K),
            UInt32(optionKey),
            textID,
            GetApplicationEventTarget(),
            0,
            &textHotKeyRef
        )
        if textStatus != noErr {
            NSLog(
                "[CopilotSkydive] Warning: RegisterEventHotKey failed for text hotkey ⌥K (OSStatus=%d)",
                Int(textStatus)
            )
        }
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

    private func unregisterHotKeysSync() {
        if let ref = voiceHotKeyRef {
            UnregisterEventHotKey(ref)
            voiceHotKeyRef = nil
        }
        if let ref = textHotKeyRef {
            UnregisterEventHotKey(ref)
            textHotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    @MainActor
    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Escape (keyCode 53) interrupts busy agent phases
            if event.keyCode == 53 {
                let intercepted = MainActor.assumeIsolated { () -> Bool in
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
