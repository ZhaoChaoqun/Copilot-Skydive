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
        let symbolName: String
        let statusLabel: String
        switch phase {
        case .idle:
            symbolName = "sparkles"
            statusLabel = "就绪"
        case .listening:
            symbolName = "waveform.circle.fill"
            statusLabel = "正在聆听"
        case .composing:
            symbolName = "sparkles"
            statusLabel = "键入指令"
        case .thinking:
            symbolName = "sparkles"
            statusLabel = "思考中"
        case .working:
            symbolName = "waveform.circle.fill"
            statusLabel = "执行中"
        case .responding:
            symbolName = "waveform.circle.fill"
            statusLabel = "正在回复"
        case .muted:
            symbolName = "sparkles"
            statusLabel = "已静音"
        }

        if let button = statusItem?.button {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Copilot Skydive")?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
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
        let canInterrupt = (phase == .listening || phase == .thinking || phase == .working || phase == .responding)
        interruptMenuItem?.isEnabled = canInterrupt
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
