import AppKit
import Carbon
import Combine
import Foundation

/// Manages the native macOS menu bar status item, dropdown actions, and global/local hotkeys.
public final class MenuBarController: NSObject {
    private let state: AppState
    private let onToggleComposer: () -> Void
    private let onFocusText: () -> Void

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
        onToggleComposer: @escaping () -> Void,
        onFocusText: @escaping () -> Void
    ) {
        self.state = state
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
            title: "语音输入：已关闭 (⌥Space)",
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
        if state.isVoiceActive {
            voiceMenuItem?.state = .on
            voiceMenuItem?.title = state.isMuted ? "语音输入：已开启·静音 (⌥Space)" : "语音输入：已开启 (⌥Space)"
        } else {
            voiceMenuItem?.state = .off
            voiceMenuItem?.title = "语音输入：已关闭 (⌥Space)"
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
        let timer = Timer(timeInterval: 0.14, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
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
        }
        RunLoop.main.add(timer, forMode: .common)
        activePulseTimer = timer
    }

    @MainActor
    private func stopActivePulseTimer() {
        activePulseTimer?.invalidate()
        activePulseTimer = nil
    }

    /// Procedural 18×18pt macOS template vector emblem echoing the Liquid Glass AppIcon:
    /// an airy rounded glass ring paired with a sculpted pointer-spark glyph.
    /// `isTemplate = true` lets AppKit render crisp black on light menu bars and crisp white on dark menu bars.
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
                // Muted variant: softened glass ring + central spark crossed by a crisp diagonal slash
                let ring = NSBezierPath(ovalIn: NSRect(x: 2.5, y: 2.5, width: 13.0, height: 13.0))
                ring.lineWidth = 1.3
                NSColor.black.withAlphaComponent(0.55).setStroke()
                ring.stroke()

                let spark = Self.makePointerSparkPath(center: NSPoint(x: 8.8, y: 8.8), radius: 3.4)
                NSColor.black.withAlphaComponent(0.45).setFill()
                spark.fill()

                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 3.2, y: 3.2))
                slash.line(to: NSPoint(x: 14.8, y: 14.8))
                slash.lineWidth = 1.45
                slash.lineCapStyle = .round
                NSColor.black.setStroke()
                slash.stroke()
                return true
            }

            if isActive {
                // Active variant: crisp filled glass lens with knocked-out pointer-spark (even-odd winding)
                // framed by gently pulsing orbital resonance arcs.
                let lensRadius: CGFloat = 5.6
                let lensPath = NSBezierPath(
                    ovalIn: NSRect(
                        x: center.x - lensRadius,
                        y: center.y - lensRadius,
                        width: lensRadius * 2.0,
                        height: lensRadius * 2.0
                    )
                )
                let cutoutSpark = Self.makePointerSparkPath(center: NSPoint(x: 8.85, y: 8.85), radius: 3.85)
                lensPath.append(cutoutSpark)
                lensPath.windingRule = .evenOdd
                NSColor.black.setFill()
                lensPath.fill()

                // Dual orbital signal arcs softly breathing with active pulse phase
                let pulseWave = 0.5 + 0.5 * sin(pulsePhase)
                let arcAlpha = 0.52 + 0.44 * pulseWave
                let arcSweepOffset = 10.0 * sin(pulsePhase)
                let arcRadius: CGFloat = 7.7

                let topRightArc = NSBezierPath()
                topRightArc.appendArc(
                    withCenter: center,
                    radius: arcRadius,
                    startAngle: 16.0 + arcSweepOffset,
                    endAngle: 74.0 + arcSweepOffset,
                    clockwise: false
                )
                topRightArc.lineWidth = 1.25
                topRightArc.lineCapStyle = .round
                NSColor.black.withAlphaComponent(arcAlpha).setStroke()
                topRightArc.stroke()

                let bottomLeftArc = NSBezierPath()
                bottomLeftArc.appendArc(
                    withCenter: center,
                    radius: arcRadius,
                    startAngle: 196.0 + arcSweepOffset,
                    endAngle: 254.0 + arcSweepOffset,
                    clockwise: false
                )
                bottomLeftArc.lineWidth = 1.25
                bottomLeftArc.lineCapStyle = .round
                NSColor.black.withAlphaComponent(arcAlpha).setStroke()
                bottomLeftArc.stroke()

                return true
            }

            // Idle / Composing variant: airy rounded glass ring with top-right aperture,
            // delicate inner specular arc, sculpted pointer-spark core, and orbital satellite glint.
            let outerRing = NSBezierPath()
            outerRing.appendArc(
                withCenter: center,
                radius: 6.55,
                startAngle: 68.0,
                endAngle: 392.0,
                clockwise: false
            )
            outerRing.lineWidth = 1.35
            outerRing.lineCapStyle = .round
            NSColor.black.withAlphaComponent(0.94).setStroke()
            outerRing.stroke()

            // Whisper-thin inner glass refraction rim on upper-left quadrant
            let innerReflection = NSBezierPath()
            innerReflection.appendArc(
                withCenter: center,
                radius: 4.85,
                startAngle: 132.0,
                endAngle: 206.0,
                clockwise: false
            )
            innerReflection.lineWidth = 0.75
            innerReflection.lineCapStyle = .round
            NSColor.black.withAlphaComponent(0.32).setStroke()
            innerReflection.stroke()

            // Sculpted four-point pointer-spark emblem gently reaching toward the top-right aperture
            let spark = Self.makePointerSparkPath(center: NSPoint(x: 8.65, y: 8.65), radius: 3.75)
            NSColor.black.setFill()
            spark.fill()

            // Orbital satellite glint poised cleanly inside the top-right ring gap
            let glintDiameter: CGFloat = 2.05
            let glintRect = NSRect(
                x: 13.75 - glintDiameter * 0.5,
                y: 13.75 - glintDiameter * 0.5,
                width: glintDiameter,
                height: glintDiameter
            )
            let glint = NSBezierPath(ovalIn: glintRect)
            NSColor.black.setFill()
            glint.fill()

            return true
        }

        image.isTemplate = true
        image.accessibilityDescription = "Copilot Skydive"
        return image
    }

    /// Builds a sculpted, slightly top-right-weighted 4-point pointer-spark vector silhouette.
    private static func makePointerSparkPath(center c: NSPoint, radius r: CGFloat) -> NSBezierPath {
        let top = NSPoint(x: c.x + r * 0.12, y: c.y + r * 1.05)
        let right = NSPoint(x: c.x + r * 1.05, y: c.y + r * 0.12)
        let bottom = NSPoint(x: c.x - r * 0.08, y: c.y - r * 0.92)
        let left = NSPoint(x: c.x - r * 0.92, y: c.y - r * 0.08)

        let waist: CGFloat = r * 0.23
        let path = NSBezierPath()
        path.move(to: top)
        path.curve(
            to: right,
            controlPoint1: NSPoint(x: c.x + waist, y: c.y + waist * 1.25),
            controlPoint2: NSPoint(x: c.x + waist * 1.25, y: c.y + waist)
        )
        path.curve(
            to: bottom,
            controlPoint1: NSPoint(x: c.x + waist * 0.95, y: c.y - waist * 0.85),
            controlPoint2: NSPoint(x: c.x + waist * 0.70, y: c.y - waist * 1.05)
        )
        path.curve(
            to: left,
            controlPoint1: NSPoint(x: c.x - waist * 0.95, y: c.y - waist * 0.95),
            controlPoint2: NSPoint(x: c.x - waist * 1.05, y: c.y - waist * 0.70)
        )
        path.curve(
            to: top,
            controlPoint1: NSPoint(x: c.x - waist * 0.85, y: c.y + waist * 0.95),
            controlPoint2: NSPoint(x: c.x - waist * 0.65, y: c.y + waist * 1.15)
        )
        path.close()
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

        // Option + Space (keyCode 49) -> Toggle Voice
        let voiceID = EventHotKeyID(signature: hotKeySignature, id: voiceHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            voiceID,
            GetApplicationEventTarget(),
            0,
            &voiceHotKeyRef
        )

        // Option + K (keyCode 40) -> Focus Text Composer
        let textID = EventHotKeyID(signature: hotKeySignature, id: textHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_ANSI_K),
            UInt32(optionKey),
            textID,
            GetApplicationEventTarget(),
            0,
            &textHotKeyRef
        )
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
