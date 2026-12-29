import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Session Capture, Multi-Display Topology, Coordinate Space & Spotlight Verification

extension DesktopSession {

    internal struct DisplayTopologyEntry: Equatable {
        let displayID: CGDirectDisplayID
        let bounds: CGRect
    }

    internal enum MultiDisplayCommandRoute {
        case proceed(SkydiveAppEvent.Command)
        case handled(DesktopInput.CompletedCommand)
    }

    // MARK: - Spotlight Window Visibility Verification

    public enum SpotlightWindowSource: Equatable, Sendable {
        case legacySpotlight
        case campoSearchBar
    }

    public struct SpotlightWindowMatch: Equatable, Sendable {
        public let windowID: Int
        public let source: SpotlightWindowSource

        public init(windowID: Int, source: SpotlightWindowSource) {
            self.windowID = windowID
            self.source = source
        }
    }

    public struct SpotlightWindowSnapshot: Equatable, Sendable {
        public let legacySpotlightWindowIDs: Set<Int>
        public let campoOverlayWindowIDs: Set<Int>
        /// Verified editable query field focus inside an active Spotlight/Campo overlay.
        /// A visible Campo window alone with `queryFocus == nil` is classified `.actionOnly`
        /// (e.g. macOS 27.3 App Intent pill) and hard-blocked from receiving trailing `text`.
        public enum QueryFocus: Equatable, Sendable {
            case window(Int)
            case injected
        }
        public var queryFocus: QueryFocus?
        /// Verified visible full-size Spotlight search panel window ID where Spotlight's own AX tree
        /// exposes positive result/query readiness (non-empty query field or focused/selected result
        /// list/row) while `systemWide` is NOT focused on another app's editable field.
        public var resultReadyWindowID: Int?
        /// Red-line flag: `true` when `systemWide` AX explicitly reports an **editable** focused
        /// element belonging to a different app (e.g. WeChat / Notes / Teams `AXTextArea`).
        /// When `true`, `SpotlightInputPolicy.classify` NEVER returns `.queryReady` or `.resultReady`.
        public var externalEditableFocusDetected: Bool
        /// Visible Spotlight/Campo window IDs whose geometry passes `isFullSizeSpotlightSearchPanel`
        /// (populated by live WindowServer probes; `nil` in synthetic fixtures unless explicitly supplied).
        public var fullSizeSearchPanelWindowIDs: Set<Int>?
        public var queryText: String?
        public var resultDigest: String?
        public var visualDigest: String?
        public var queryRevision: UInt64?
        /// Only populated for a single overlay whose owner matches a known Spotlight/Campo PID.
        /// The display-name fallback used for visibility never grants dismissal authority.
        internal var systemOwnerPID: pid_t?

        public var isVisible: Bool {
            !legacySpotlightWindowIDs.isEmpty || !campoOverlayWindowIDs.isEmpty
        }

        public var allVisibleWindowIDs: Set<Int> {
            legacySpotlightWindowIDs.union(campoOverlayWindowIDs)
        }

        public func containsVisibleWindow(id: Int) -> Bool {
            id > 0 && (legacySpotlightWindowIDs.contains(id) || campoOverlayWindowIDs.contains(id))
        }

        public func matchesSpotlightWindowFocus(_ focus: QueryFocus) -> Bool {
            switch focus {
            case .injected:
                return overlayState == .queryReady || overlayState == .resultReady
            case .window(let wid):
                guard containsVisibleWindow(id: wid) else { return false }
                if queryFocus == .window(wid) { return true }
                if resultReadyWindowID == wid { return true }
                return false
            }
        }

        public var overlayState: SpotlightOverlayState {
            SpotlightInputPolicy.classify(self)
        }

        public init(
            legacySpotlightWindowIDs: Set<Int> = [],
            campoOverlayWindowIDs: Set<Int> = [],
            queryFocus: QueryFocus? = nil,
            resultReadyWindowID: Int? = nil,
            externalEditableFocusDetected: Bool = false,
            fullSizeSearchPanelWindowIDs: Set<Int>? = nil,
            queryText: String? = nil,
            resultDigest: String? = nil,
            visualDigest: String? = nil,
            queryRevision: UInt64? = nil
        ) {
            self.legacySpotlightWindowIDs = legacySpotlightWindowIDs
            self.campoOverlayWindowIDs = campoOverlayWindowIDs
            self.queryFocus = queryFocus
            self.resultReadyWindowID = resultReadyWindowID
            self.externalEditableFocusDetected = externalEditableFocusDetected
            self.fullSizeSearchPanelWindowIDs = fullSizeSearchPanelWindowIDs
            self.queryText = queryText
            self.resultDigest = resultDigest
            self.visualDigest = visualDigest
            self.queryRevision = queryRevision
        }
    }

    /// Follow-up keyboard/text commands that must not fire into the foreground app if Spotlight failed to open.
    public nonisolated static let spotlightGuardedFollowUpCommands: Set<SkydiveAppEvent.Command.Kind> = [
        .text, .press, .hold
    ]

    public nonisolated static let spotlightVerificationTimeoutNs: UInt64 = 350_000_000
    public nonisolated static let spotlightVerificationPollIntervalNs: UInt64 = 25_000_000
    public nonisolated static let spotlightCampoCenterTolerancePt: CGFloat = 120.0
    public nonisolated static let spotlightVerificationFailureDiagnostic =
        "Spotlight focus could not be verified; aborted trailing text/key commands to avoid typing into the foreground app."

    /// Thread-safe display frames in CoreGraphics coordinates (whose X / `midX` matches both
    /// `kCGWindowBounds` and `NSScreen.screens.map(\.frame)`).
    public nonisolated static func currentDisplayFramesForSpotlight() -> [CGRect] {
        var displayCount: UInt32 = 0
        if CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 {
            var buffer = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
            var actualCount: UInt32 = 0
            if CGGetOnlineDisplayList(displayCount, &buffer, &actualCount) == .success, actualCount > 0 {
                return buffer.prefix(Int(actualCount)).map { CGDisplayBounds($0) }
            }
        }
        let mainID = CGMainDisplayID()
        if mainID != kCGNullDirectDisplay {
            return [CGDisplayBounds(mainID)]
        }
        return []
    }

    /// Evaluates a `CGWindowListCopyWindowInfo` dictionary against both legacy macOS Spotlight
    /// (`com.apple.Spotlight`, `"Spotlight"` / `"聚焦"`) and macOS 27.3 Siri AI Spotlight
    /// (`com.apple.campo`, `"Siri"` / `"Siri AI"`, with centered wide search-bar geometry guards).
    public nonisolated static func spotlightWindowMatch(
        _ windowInfo: [String: Any],
        spotlightPIDs: Set<pid_t> = [],
        campoPIDs: Set<pid_t> = [],
        screenFrames: [CGRect]? = nil
    ) -> SpotlightWindowMatch? {
        let ownerPID = (windowInfo[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        let ownerName = windowInfo[kCGWindowOwnerName as String] as? String

        let source: SpotlightWindowSource
        if !spotlightPIDs.isEmpty || !campoPIDs.isEmpty {
            if let pid = ownerPID, spotlightPIDs.contains(pid) {
                source = .legacySpotlight
            } else if let pid = ownerPID, campoPIDs.contains(pid) {
                source = .campoSearchBar
            } else {
                return nil
            }
        } else {
            if ownerName == "Spotlight" || ownerName == "聚焦" {
                source = .legacySpotlight
            } else if ownerName == "Siri" || ownerName == "Siri AI" {
                source = .campoSearchBar
            } else {
                return nil
            }
        }

        if let alpha = (windowInfo[kCGWindowAlpha as String] as? NSNumber)?.doubleValue {
            if alpha <= 0.01 {
                return nil
            }
        } else if source == .campoSearchBar {
            return nil
        }

        guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return nil
        }

        switch source {
        case .legacySpotlight:
            if let layer = (windowInfo[kCGWindowLayer as String] as? NSNumber)?.intValue,
               layer < 0 {
                return nil
            }
            // Legacy Spotlight search bar is ~680×56pt+; filter out tiny status-bar / helper windows.
            guard bounds.width >= 200 && bounds.height >= 40 else {
                return nil
            }

        case .campoSearchBar:
            // macOS 27.3 hosts Spotlight inside `com.apple.campo` ("Siri" / "Siri AI") at Layer 23
            // as a centered wide search bar (~640×57pt, alpha=0 when closed). Guard strictly against
            // top-right regular Siri popovers and low-layer helper windows.
            guard let layer = (windowInfo[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer >= 20 else {
                return nil
            }
            guard bounds.width >= 480 && bounds.height >= 40 else {
                return nil
            }
            if let frames = screenFrames, !frames.isEmpty {
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                let isCentered = frames.contains { frame in
                    frame.contains(center) && abs(bounds.midX - frame.midX) <= Self.spotlightCampoCenterTolerancePt
                }
                guard isCentered else {
                    return nil
                }
            }
        }

        let windowID = (windowInfo[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
        return SpotlightWindowMatch(windowID: windowID, source: source)
    }

    /// Returns `true` when a `CGWindowListCopyWindowInfo` dictionary represents a visible Spotlight search overlay.
    public nonisolated static func isSpotlightWindowEntry(
        _ windowInfo: [String: Any],
        spotlightPIDs: Set<pid_t> = [],
        campoPIDs: Set<pid_t> = [],
        screenFrames: [CGRect]? = nil
    ) -> Bool {
        spotlightWindowMatch(
            windowInfo,
            spotlightPIDs: spotlightPIDs,
            campoPIDs: campoPIDs,
            screenFrames: screenFrames
        ) != nil
    }

    /// Distinguishes a full-size Spotlight search panel (legacy Spotlight or centered wide/expanded
    /// macOS 27.3 Campo search panel) from narrower Siri / Campo App Intent pills.
    public nonisolated static func isFullSizeSpotlightSearchPanel(
        source: SpotlightWindowSource,
        bounds: CGRect
    ) -> Bool {
        switch source {
        case .legacySpotlight:
            return bounds.width >= 400 && bounds.height >= 48
        case .campoSearchBar:
            // macOS 27.3 Campo Spotlight search bar is ~640×57pt collapsed and ~640×300–520pt expanded.
            return (bounds.width >= 560 && bounds.height >= 48)
                || (bounds.width >= 480 && bounds.height >= 120)
        }
    }

    internal nonisolated static let spotlightStrongResultRoles: Set<String> = [
        "AXRow", "AXCell", "AXList", "AXTable", "AXOutline"
    ]
    internal nonisolated static let spotlightSecondaryResultRoles: Set<String> = [
        "AXGroup", "AXButton"
    ]

    /// Pure deterministic evaluator for Spotlight `.resultReady` positive AX signal (a) inside
    /// Spotlight's own `AXUIElementCreateApplication(ownerPID)` window.
    /// Rejects bare Siri/Campo App Intent pills that have only an `AXButton`/`AXGroup` with no
    /// search text field and no result list/row.
    internal nonisolated static func evaluateSpotlightAXResultReadiness(
        appFocusedRole: String?,
        appFocusedInBounds: Bool,
        appFocusedWindowMatches: Bool,
        nonEmptyQueryText: String?,
        hasQueryFieldInWindow: Bool,
        hasResultListOrRowInWindow: Bool,
        hasSelectedResultRow: Bool
    ) -> Bool {
        if let text = nonEmptyQueryText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return true
        }
        if hasSelectedResultRow {
            return true
        }
        if appFocusedInBounds && appFocusedWindowMatches, let role = appFocusedRole {
            if spotlightStrongResultRoles.contains(role) {
                return true
            }
            if spotlightSecondaryResultRoles.contains(role)
                && (hasQueryFieldInWindow || hasResultListOrRowInWindow) {
                return true
            }
        }
        return false
    }

    /// Snapshots all currently visible Spotlight search overlay window IDs from the live WindowServer.
    /// Returns `nil` when `CGWindowListCopyWindowInfo` fails transiently (distinct from an empty snapshot).
    /// - Parameters:
    ///   - identifyFocusedQuery: When `true`, runs the dual AX probe (`systemWide` + Spotlight's own
    ///     `AXUIElementCreateApplication(ownerPID)`, 50ms timeout each) to classify `.queryReady` vs
    ///     `.resultReady` vs `.actionOnly` while enforcing the external editable focus red line.
    ///     Keep `false` for Gate 2 in-flight checks.
    ///   - includeResultDigest: When `true` (and `identifyFocusedQuery == true`), runs the 24-node AX
    ///     children walk for Spotlight hot-reuse `QueryRevision` verification (Gate 3 hot-reuse only).
    public nonisolated static func visibleSpotlightWindowSnapshotLive(
        screenFrames: [CGRect]? = nil,
        identifyFocusedQuery: Bool = false,
        includeResultDigest: Bool = false
    ) -> SpotlightWindowSnapshot? {
        let spotlightPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Spotlight")
                .map(\.processIdentifier)
        )
        let campoPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.campo")
                .map(\.processIdentifier)
        )
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let resolvedFrames = screenFrames ?? Self.currentDisplayFramesForSpotlight()

        // First check the true focus-loss red line once via `systemWide` AX: if another app
        // (e.g. WeChat, Notes, Teams) explicitly owns an editable focused element, NEVER classify
        // Spotlight as `.queryReady` or `.resultReady`.
        let sysFocus: SystemWideAXFocusProbe? = identifyFocusedQuery ? probeSystemWideAXFocus() : nil
        let externalEditableFocusDetected: Bool = {
            guard let sysFocus, sysFocus.pid > 0 else { return false }
            if spotlightPIDs.contains(sysFocus.pid) || campoPIDs.contains(sysFocus.pid) {
                return false
            }
            return sysFocus.confirmsEditableInput
        }()

        var legacyIDs: Set<Int> = []
        var campoIDs: Set<Int> = []
        var fullSizeIDs: Set<Int> = []
        var systemOwnerPID: pid_t?
        var focusedQueryWindowID: Int?
        var resultReadyWindowID: Int?
        var focusedQueryText: String?
        var focusedResultDigest: String?
        for entry in windowList {
            guard let match = spotlightWindowMatch(
                entry,
                spotlightPIDs: spotlightPIDs,
                campoPIDs: campoPIDs,
                screenFrames: resolvedFrames
            ) else {
                continue
            }
            switch match.source {
            case .legacySpotlight:
                legacyIDs.insert(match.windowID)
            case .campoSearchBar:
                campoIDs.insert(match.windowID)
            }
            let bounds: CGRect? = (entry[kCGWindowBounds as String] as? [String: Any])
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let isFullSize = bounds.map {
                isFullSizeSpotlightSearchPanel(source: match.source, bounds: $0)
            } ?? false
            if isFullSize && match.windowID > 0 {
                fullSizeIDs.insert(match.windowID)
            }
            guard match.windowID > 0,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  spotlightPIDs.contains(pid) || campoPIDs.contains(pid) else { continue }
            systemOwnerPID = pid
            if identifyFocusedQuery,
               !externalEditableFocusDetected,
               let bounds {
                switch probeSpotlightWindowReadiness(
                    ownerPID: pid,
                    windowID: match.windowID,
                    bounds: bounds,
                    isFullSize: isFullSize,
                    systemWideFocus: sysFocus,
                    includeResultDigest: includeResultDigest
                ) {
                case .queryReady(let queryText, let resultDigest):
                    focusedQueryWindowID = match.windowID
                    focusedQueryText = queryText
                    focusedResultDigest = resultDigest
                case .resultReady(let queryText, let resultDigest):
                    if focusedQueryWindowID == nil {
                        resultReadyWindowID = match.windowID
                        if focusedQueryText == nil { focusedQueryText = queryText }
                        if focusedResultDigest == nil { focusedResultDigest = resultDigest }
                    }
                case .notReady:
                    break
                }
            }
        }
        var snapshot = SpotlightWindowSnapshot(
            legacySpotlightWindowIDs: legacyIDs,
            campoOverlayWindowIDs: campoIDs,
            resultReadyWindowID: focusedQueryWindowID == nil ? resultReadyWindowID : nil,
            externalEditableFocusDetected: externalEditableFocusDetected,
            fullSizeSearchPanelWindowIDs: fullSizeIDs
        )
        if legacyIDs.count + campoIDs.count == 1 { snapshot.systemOwnerPID = systemOwnerPID }
        snapshot.queryFocus = focusedQueryWindowID.map(SpotlightWindowSnapshot.QueryFocus.window)
        snapshot.queryText = focusedQueryText
        snapshot.resultDigest = focusedResultDigest
        if identifyFocusedQuery && includeResultDigest,
           let liveThumb = ScreenCaptureManager.shared.latestStreamThumbnail() {
            snapshot.visualDigest = SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: liveThumb)
        }
        return snapshot
    }

    private struct SystemWideAXFocusProbe {
        let pid: pid_t
        let role: String?
        let subrole: String?
        let frame: CGRect?
        let valueText: String?
        let isEditable: Bool?

        var confirmsEditableInput: Bool {
            if isEditable == true { return true }
            if let role, KeyboardAXFocusContext.editableRoles.contains(role) { return true }
            if subrole == "AXSearchField" { return true }
            return false
        }
    }

    private enum SpotlightWindowReadinessProbeResult {
        case queryReady(queryText: String?, resultDigest: String?)
        case resultReady(queryText: String?, resultDigest: String?)
        case notReady
    }

    private nonisolated static func probeSystemWideAXFocus() -> SystemWideAXFocusProbe? {
        guard AXIsProcessTrusted() else { return nil }
        return SecureInputFocus.withSystemWideAXElement(timeout: 0.05) { systemWide in
            var raw: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &raw)
            guard result == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            let axEl = raw as! AXUIElement
            var pid: pid_t = 0
            guard AXUIElementGetPid(axEl, &pid) == .success, pid > 0 else { return nil }
            AXUIElementSetMessagingTimeout(axEl, 0.05)
            let live = LiveAXUIElement(axEl, maxChildren: 0)
            var settable = DarwinBoolean(false)
            let editable: Bool?
            if AXUIElementIsAttributeSettable(axEl, kAXValueAttribute as CFString, &settable) == .success {
                editable = settable.boolValue
            } else {
                editable = nil
            }
            return SystemWideAXFocusProbe(
                pid: pid,
                role: live.role,
                subrole: live.subrole,
                frame: live.frame,
                valueText: live.valueText,
                isEditable: editable
            )
        }
    }

    private nonisolated static func axContainingWindowID(of element: AXUIElement) -> CGWindowID? {
        if let direct = SecureInputFocus.axWindowID(element) {
            return direct
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) == .success,
           let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            return SecureInputFocus.axWindowID(winRef as! AXUIElement)
        }
        return nil
    }

    // Dual AX probe (`systemWide` + `AXUIElementCreateApplication(ownerPID)`):
    // macOS 26/27 Spotlight is a non-activating panel whose focus frequently shifts to the result
    // list or inline action chip (or `systemWide` returns nil / underlying non-editable AXWindow).
    // Caller has already verified `externalEditableFocusDetected == false`.
    private nonisolated static func probeSpotlightWindowReadiness(
        ownerPID: pid_t,
        windowID: Int,
        bounds: CGRect,
        isFullSize: Bool,
        systemWideFocus: SystemWideAXFocusProbe?,
        includeResultDigest: Bool = false
    ) -> SpotlightWindowReadinessProbeResult {
        // 1. Fast path: `systemWide` focused editable query field inside this exact Spotlight window.
        if let sysFocus = systemWideFocus,
           sysFocus.pid == ownerPID,
           matchesSpotlightQueryField(
               in: bounds,
               frame: sysFocus.frame,
               role: sysFocus.role,
               subrole: sysFocus.subrole
           ) {
            let digest = includeResultDigest
                ? bestEffortSpotlightResultDigest(ownerPID: ownerPID, excludingQueryText: sysFocus.valueText)
                : nil
            return .queryReady(queryText: sysFocus.valueText, resultDigest: digest)
        }

        guard AXIsProcessTrusted() else { return .notReady }
        let targetCGWindowID = CGWindowID(exactly: windowID)
        let appAX = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(appAX, 0.05)

        // 2. Spotlight's own app-scoped focused element (`kAXFocusedUIElementAttribute`).
        var appFocusedRole: String?
        var appFocusedInBounds = false
        var appFocusedWindowMatches = true
        var rawFocused: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &rawFocused) == .success,
           let rawFocused, CFGetTypeID(rawFocused) == AXUIElementGetTypeID() {
            let axEl = rawFocused as! AXUIElement
            var elPID: pid_t = 0
            if AXUIElementGetPid(axEl, &elPID) == .success, elPID == ownerPID {
                AXUIElementSetMessagingTimeout(axEl, 0.05)
                let elWinID = axContainingWindowID(of: axEl)
                appFocusedWindowMatches = (targetCGWindowID == nil || elWinID == nil || elWinID == targetCGWindowID)
                let live = LiveAXUIElement(axEl, maxChildren: 0)
                if appFocusedWindowMatches,
                   matchesSpotlightQueryField(
                       in: bounds,
                       frame: live.frame,
                       role: live.role,
                       subrole: live.subrole
                   ) {
                    let digest = includeResultDigest
                        ? bestEffortSpotlightResultDigest(ownerPID: ownerPID, excludingQueryText: live.valueText)
                        : nil
                    return .queryReady(queryText: live.valueText, resultDigest: digest)
                }
                appFocusedRole = live.role
                if let frame = live.frame, !frame.isEmpty {
                    appFocusedInBounds = bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
                } else {
                    appFocusedInBounds = appFocusedWindowMatches
                }
            }
        }

        // 3. `.resultReady` positive signal (a) — ONLY for full-size Spotlight search panels.
        guard isFullSize else { return .notReady }

        var matchedWindowAX: AXUIElement?
        var rawWindows: CFTypeRef?
        if let targetCGWindowID,
           AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &rawWindows) == .success,
           let windows = rawWindows as? [AXUIElement] {
            matchedWindowAX = windows.first { SecureInputFocus.axWindowID($0) == targetCGWindowID }
        }
        if matchedWindowAX == nil {
            var rawFocusedWin: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &rawFocusedWin) == .success,
               let rawFocusedWin, CFGetTypeID(rawFocusedWin) == AXUIElementGetTypeID() {
                let candidate = rawFocusedWin as! AXUIElement
                AXUIElementSetMessagingTimeout(candidate, 0.05)
                let candidateWinID = SecureInputFocus.axWindowID(candidate)
                if targetCGWindowID == nil || candidateWinID == nil || candidateWinID == targetCGWindowID {
                    matchedWindowAX = candidate
                }
            }
        }

        var nonEmptyQueryText: String?
        var hasQueryFieldInWindow = false
        var hasResultListOrRowInWindow = false
        var hasSelectedResultRow = false
        var digestTokens: [String] = []

        if let winAX = matchedWindowAX {
            AXUIElementSetMessagingTimeout(winAX, 0.05)
            var queue: [AXUIElement] = []
            var rawChildren: CFTypeRef?
            if AXUIElementCopyAttributeValue(winAX, kAXChildrenAttribute as CFString, &rawChildren) == .success,
               let kids = rawChildren as? [AXUIElement] {
                queue.append(contentsOf: kids.prefix(12))
            }
            var visited = 0
            while !queue.isEmpty && visited < 32 {
                let nodeAX = queue.removeFirst()
                visited += 1
                AXUIElementSetMessagingTimeout(nodeAX, 0.05)
                let node = LiveAXUIElement(nodeAX, maxChildren: 0)
                let role = node.role ?? ""
                let subrole = node.subrole
                let isQueryField = (role == "AXTextField" || role == "AXSearchField" || subrole == "AXSearchField")
                if isQueryField {
                    let inBounds = node.frame.map { !$0.isEmpty && bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? true
                    if inBounds {
                        hasQueryFieldInWindow = true
                        if nonEmptyQueryText == nil,
                           let val = node.valueText?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !val.isEmpty {
                            nonEmptyQueryText = val
                        }
                    }
                } else if spotlightStrongResultRoles.contains(role) {
                    hasResultListOrRowInWindow = true
                    if !hasSelectedResultRow && (role == "AXList" || role == "AXTable" || role == "AXOutline") {
                        var selectedRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(nodeAX, kAXSelectedRowsAttribute as CFString, &selectedRef) == .success,
                           let selected = selectedRef as? [AXUIElement], !selected.isEmpty {
                            hasSelectedResultRow = true
                        } else if AXUIElementCopyAttributeValue(nodeAX, kAXSelectedChildrenAttribute as CFString, &selectedRef) == .success,
                                  let selected = selectedRef as? [AXUIElement], !selected.isEmpty {
                            hasSelectedResultRow = true
                        }
                    }
                }
                if includeResultDigest && !isQueryField && digestTokens.count < 4 {
                    let normalizedQuery = nonEmptyQueryText?.lowercased()
                    for candidate in [node.title, node.descriptionText, node.valueText] {
                        if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !text.isEmpty,
                           text.lowercased() != normalizedQuery {
                            digestTokens.append(String(text.prefix(80)))
                            break
                        }
                    }
                }
                if !includeResultDigest,
                   evaluateSpotlightAXResultReadiness(
                       appFocusedRole: appFocusedRole,
                       appFocusedInBounds: appFocusedInBounds,
                       appFocusedWindowMatches: appFocusedWindowMatches,
                       nonEmptyQueryText: nonEmptyQueryText,
                       hasQueryFieldInWindow: hasQueryFieldInWindow,
                       hasResultListOrRowInWindow: hasResultListOrRowInWindow,
                       hasSelectedResultRow: hasSelectedResultRow
                   ) {
                    return .resultReady(queryText: nonEmptyQueryText, resultDigest: nil)
                }
                if visited < 24 {
                    var childRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(nodeAX, kAXChildrenAttribute as CFString, &childRef) == .success,
                       let nextKids = childRef as? [AXUIElement] {
                        queue.append(contentsOf: nextKids.prefix(6))
                    }
                }
            }
        }

        if evaluateSpotlightAXResultReadiness(
            appFocusedRole: appFocusedRole,
            appFocusedInBounds: appFocusedInBounds,
            appFocusedWindowMatches: appFocusedWindowMatches,
            nonEmptyQueryText: nonEmptyQueryText,
            hasQueryFieldInWindow: hasQueryFieldInWindow,
            hasResultListOrRowInWindow: hasResultListOrRowInWindow,
            hasSelectedResultRow: hasSelectedResultRow
        ) {
            let resultDigest = (includeResultDigest && !digestTokens.isEmpty)
                ? digestTokens.joined(separator: " | ")
                : nil
            return .resultReady(queryText: nonEmptyQueryText, resultDigest: resultDigest)
        }
        return .notReady
    }

    private nonisolated static func bestEffortSpotlightResultDigest(
        ownerPID: pid_t,
        excludingQueryText queryText: String?
    ) -> String? {
        let appAX = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(appAX, 0.05)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let winEl = LiveAXUIElement(winRef as! AXUIElement, maxChildren: 12)
        let normalizedQuery = queryText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var tokens: [String] = []
        var queue: [any UIElementProtocol] = winEl.children
        var visited = 0
        while !queue.isEmpty && visited < 24 && tokens.count < 4 {
            let node = queue.removeFirst()
            visited += 1
            let role = node.role ?? ""
            if role == "AXTextField" || role == "AXSearchField" { continue }
            for candidate in [node.title, node.descriptionText, node.valueText] {
                if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty,
                   text.lowercased() != normalizedQuery {
                    tokens.append(String(text.prefix(80)))
                    break
                }
            }
            if tokens.count < 4 && visited < 16 {
                queue.append(contentsOf: node.children.prefix(6))
            }
        }
        return tokens.isEmpty ? nil : tokens.joined(separator: " | ")
    }

    // Both dedicated Spotlight and Campo may expose a plain text field with no search subrole.
    internal nonisolated static func matchesSpotlightQueryField(
        in bounds: CGRect, frame: CGRect?, role: String?, subrole: @autoclosure () -> String?
    ) -> Bool {
        guard let frame, !frame.isEmpty,
              bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return false }
        return role == "AXTextField" || role == "AXSearchField" || subrole() == "AXSearchField"
    }

    /// Queries the live macOS WindowServer for an on-screen Spotlight search overlay window.
    public nonisolated static func isSpotlightOverlayVisibleLive(
        screenFrames: [CGRect]? = nil
    ) -> Bool {
        visibleSpotlightWindowSnapshotLive(screenFrames: screenFrames)?.isVisible ?? false
    }

    /// Guard 2: evaluates post-hotkey Spotlight visibility against the pre-hotkey snapshot so a
    /// pre-existing unrelated `com.apple.campo` Siri window cannot trigger a false positive when
    /// `hotkey spotlight` failed to open a new centered Spotlight overlay, while normal fresh opens
    /// (`wasVisible == false -> isVisible == true`) and already-open legacy Spotlight pass cleanly.
    /// Fails closed for `com.apple.campo` when `preSnapshot == nil` (pre-hotkey WindowServer query failed).
    public nonisolated static func isSpotlightVisibleAfterHotkey(
        preSnapshot: SpotlightWindowSnapshot?,
        postSnapshot: SpotlightWindowSnapshot
    ) -> Bool {
        if !postSnapshot.legacySpotlightWindowIDs.isEmpty {
            return true
        }
        guard let preSnapshot else {
            return false
        }
        return !postSnapshot.campoOverlayWindowIDs.subtracting(preSnapshot.campoOverlayWindowIDs).isEmpty
    }

    internal func shouldVerifySpotlightFocus() -> Bool {
        if env.isSpotlightVisible != nil
            || spotlightWindowSnapshotProvider != nil
            || liveSpotlightSnapshotProbeForTesting != nil
            || liveSpotlightLiveQueryForTesting != nil {
            return true
        }
        return commandExecutor.settings.postEvents
            && env.symbolicShortcut == nil
            && env.postActionSleep == nil
            && env.testTool == nil
            && executeCommandOverrideForTesting == nil
    }

    /// An observation only. Do not use a visible window as authorization to edit a query.
    internal func isSpotlightVisibleForRecheck() -> Bool {
        guard shouldVerifySpotlightFocus() else { return false }
        if let check = env.isSpotlightVisible { return check() }
        if let provider = spotlightWindowSnapshotProvider { return provider()?.isVisible == true }
        if let liveQuery = liveSpotlightLiveQueryForTesting { return liveQuery(false, false)?.isVisible == true }
        if let liveProbe = liveSpotlightSnapshotProbeForTesting { return liveProbe()?.isVisible == true }
        return Self.isSpotlightOverlayVisibleLive()
    }

    internal func spotlightPreflight(includeResultDigest: Bool = false) -> SpotlightWindowSnapshot? {
        if let check = env.isSpotlightVisible {
            var snapshot = SpotlightWindowSnapshot()
            if check() { snapshot.queryFocus = .injected }
            if let thumb = currentWatchdogThumbnailReading()?.thumbnail {
                snapshot.visualDigest = SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: thumb)
            }
            return snapshot
        }
        if let provider = spotlightWindowSnapshotProvider { return provider() }
        if let liveQuery = liveSpotlightLiveQueryForTesting { return liveQuery(true, includeResultDigest) }
        if let liveProbe = liveSpotlightSnapshotProbeForTesting { return liveProbe() }
        return Self.visibleSpotlightWindowSnapshotLive(
            identifyFocusedQuery: true,
            includeResultDigest: includeResultDigest
        )
    }

    internal func spotlightWindowVisibilitySnapshotForContinuation() -> SpotlightWindowSnapshot? {
        if let provider = spotlightWindowSnapshotProvider { return provider() }
        if let liveQuery = liveSpotlightLiveQueryForTesting { return liveQuery(false, false) }
        if let liveProbe = liveSpotlightSnapshotProbeForTesting { return liveProbe() }
        return Self.visibleSpotlightWindowSnapshotLive(
            identifyFocusedQuery: false,
            includeResultDigest: false
        )
    }

    internal func checkSpotlightReuse(
        _ command: SkydiveAppEvent.Command, focus: SpotlightWindowSnapshot.QueryFocus
    ) throws {
        // Preserve the original hotkey's guards even though the actual commands will be presses.
        guard commandExecutor.settings.symbolicHotkeysEnabled else { throw DesktopControlError.symbolicHotkeysDisabled }
        try DesktopInput.InputGuard.ensureNoHeldInputsForHotkey(state: commandExecutor.state)
        if let reason = commandExecutor.delegates.checkSafetyPolicy?(command, nil) {
            throw DesktopControlError.safetyBlocked(reason)
        }
        guard spotlightPreflight()?.queryFocus == focus else {
            throw DesktopControlError.safetyBlocked("Spotlight lost query focus; stopped before modifying text.")
        }
    }

    internal struct SpotlightVerificationOutcome: Equatable, Sendable {
        let verified: Bool
        let observedState: SpotlightOverlayState
        let verifiedFocus: SpotlightWindowSnapshot.QueryFocus?
        let resultReadyWindowID: Int?
        let visibleWindowIDs: Set<Int>
        let dismissalTarget: SpotlightDismissalTarget?

        init(
            verified: Bool,
            observedState: SpotlightOverlayState,
            verifiedFocus: SpotlightWindowSnapshot.QueryFocus? = nil,
            resultReadyWindowID: Int? = nil,
            visibleWindowIDs: Set<Int> = [],
            dismissalTarget: SpotlightDismissalTarget? = nil
        ) {
            self.verified = verified
            self.observedState = observedState
            self.verifiedFocus = verifiedFocus
            self.resultReadyWindowID = resultReadyWindowID
            self.visibleWindowIDs = visibleWindowIDs
            self.dismissalTarget = dismissalTarget
        }
    }

    internal func verifySpotlightOverlayVisible(
        epoch: UInt64,
        preHotkeySnapshot: SpotlightWindowSnapshot? = nil,
        allowResultReady: Bool = false
    ) async -> SpotlightVerificationOutcome {
        if let focus = preHotkeySnapshot?.queryFocus {
            // No toggle occurred. A different/new window or lost query focus is not evidence of continued focus.
            var current = spotlightPreflight()
            var state = SpotlightInputPolicy.classify(current)
            if allowResultReady, state == .actionOnly {
                let liveAX = usesLiveKeyboardProbes ? KeyboardAXFocusContext.probeLive() : nil
                current = applySameTurnSpotlightContinuityIfEligible(
                    current,
                    axContext: liveAX,
                    expectedFocus: focus,
                    baselineFocusGeneration: replyState.activeKeyboardTransaction?.baselineFocusGeneration,
                    epoch: epoch
                )
                state = SpotlightInputPolicy.classify(current)
            }
            let ok: Bool = {
                switch state {
                case .queryReady:
                    return current?.queryFocus == focus
                case .resultReady:
                    guard allowResultReady, let current else { return false }
                    return current.matchesSpotlightWindowFocus(focus)
                case .actionOnly, .closed:
                    return false
                }
            }()
            return SpotlightVerificationOutcome(
                verified: ok,
                observedState: state,
                verifiedFocus: (ok && state == .queryReady) ? focus : nil,
                resultReadyWindowID: (ok && state == .resultReady) ? current?.resultReadyWindowID : nil,
                visibleWindowIDs: ok ? (current?.allVisibleWindowIDs ?? []) : []
            )
        }
        let pollIntervalNs = Self.spotlightVerificationPollIntervalNs
        let timeoutNs = Self.spotlightVerificationTimeoutNs
        let maxIntervals = max(1, Int(timeoutNs / pollIntervalNs))
        let useSimulatedClock = (env.postActionSleep != nil)
        let deadlineMonotonic = monotonicNowProvider() + (Double(timeoutNs) / 1_000_000_000.0)

        if let boolCheck = env.isSpotlightVisible {
            for attempt in 0...maxIntervals {
                guard !Task.isCancelled, epoch == turnEpoch else {
                    return SpotlightVerificationOutcome(verified: false, observedState: .closed)
                }
                let visible = boolCheck()
                if !useSimulatedClock && monotonicNowProvider() > deadlineMonotonic {
                    return SpotlightVerificationOutcome(verified: false, observedState: visible ? .queryReady : .closed)
                }
                if visible {
                    return SpotlightVerificationOutcome(verified: true, observedState: .queryReady, verifiedFocus: .injected)
                }
                if attempt < maxIntervals {
                    if let customSleep = env.postActionSleep {
                        await customSleep(pollIntervalNs)
                    } else {
                        let remainingSec = deadlineMonotonic - monotonicNowProvider()
                        if remainingSec <= 0 { break }
                        let stepNs = min(pollIntervalNs, UInt64(max(1.0, remainingSec * 1_000_000_000.0)))
                        let completed = await Self.sleepCheckingEpoch(
                            nanoseconds: stepNs,
                            expectedEpoch: epoch,
                            coordinator: epochCoordinator
                        )
                        if !completed {
                            return SpotlightVerificationOutcome(verified: false, observedState: .closed)
                        }
                    }
                }
            }
            return SpotlightVerificationOutcome(verified: false, observedState: .closed)
        }

        let liveQuery = self.liveSpotlightLiveQueryForTesting
        let liveProbe = self.liveSpotlightSnapshotProbeForTesting
        let snapshotCheck: @Sendable () -> SpotlightWindowSnapshot? = spotlightWindowSnapshotProvider ?? {
            liveQuery?(true, false)
                ?? liveProbe?()
                ?? Self.visibleSpotlightWindowSnapshotLive(identifyFocusedQuery: true, includeResultDigest: false)
        }
        var remainingPreCampoIDs = preHotkeySnapshot?.campoOverlayWindowIDs ?? []
        var lastObservedState: SpotlightOverlayState = .closed
        // Require a recent cold launch in this response. Once an observed window vanishes,
        // changes identity, or becomes ambiguous, never adopt a replacement on a later poll.
        var mayBind = preHotkeySnapshot?.isVisible == false
            && replyState.coldSpotlightLaunchAt.map { (0...1).contains(monotonicNowProvider() - $0) } == true
        var target: SpotlightDismissalTarget?
        for attempt in 0...maxIntervals {
            guard !Task.isCancelled, epoch == turnEpoch else {
                return SpotlightVerificationOutcome(verified: false, observedState: lastObservedState)
            }
            if let current = snapshotCheck() {
                lastObservedState = SpotlightInputPolicy.classify(current)
                if mayBind, current.isVisible || target != nil {
                    let observed = SpotlightDismissalTarget(snapshot: current, epoch: epoch)
                    mayBind = observed != nil && (target == nil || target == observed)
                    target = mayBind ? observed : nil
                }
                if !useSimulatedClock && monotonicNowProvider() > deadlineMonotonic {
                    break
                }
                // Only intersect when WindowServer returned a valid window list; a transient `nil`
                // query failure must never wipe `remainingPreCampoIDs` and misclassify a pre-existing Siri window.
                remainingPreCampoIDs.formIntersection(current.campoOverlayWindowIDs)
                let effectivePre = preHotkeySnapshot.map {
                    SpotlightWindowSnapshot(
                        legacySpotlightWindowIDs: $0.legacySpotlightWindowIDs,
                        campoOverlayWindowIDs: remainingPreCampoIDs
                    )
                }
                // Issue #98 Defect B: require BOTH Guard 2 (new window / legacy) AND `.queryReady`
                // so a visible `com.apple.campo` Layer 23 App Intent pill (`queryFocus == nil`,
                // classified `.actionOnly`) NEVER authorizes trailing `text`!
                if Self.isSpotlightVisibleAfterHotkey(preSnapshot: effectivePre, postSnapshot: current),
                   lastObservedState == .queryReady {
                    return SpotlightVerificationOutcome(
                        verified: true,
                        observedState: .queryReady,
                        verifiedFocus: current.queryFocus,
                        visibleWindowIDs: current.allVisibleWindowIDs,
                        dismissalTarget: target
                    )
                }
            } else {
                target = nil
                mayBind = false
                if !useSimulatedClock && monotonicNowProvider() > deadlineMonotonic { break }
            }
            if attempt < maxIntervals {
                if useSimulatedClock, let customSleep = env.postActionSleep {
                    await customSleep(pollIntervalNs)
                } else {
                    let remainingSec = deadlineMonotonic - monotonicNowProvider()
                    if remainingSec <= 0 { break }
                    let stepNs = min(pollIntervalNs, UInt64(max(1.0, remainingSec * 1_000_000_000.0)))
                    let completed = await Self.sleepCheckingEpoch(
                        nanoseconds: stepNs,
                        expectedEpoch: epoch,
                        coordinator: epochCoordinator
                    )
                    if !completed {
                        return SpotlightVerificationOutcome(verified: false, observedState: lastObservedState)
                    }
                }
            }
        }
        return SpotlightVerificationOutcome(
            verified: false,
            observedState: lastObservedState,
            dismissalTarget: lastObservedState == .actionOnly ? target : nil
        )
    }

    internal enum SpotlightHotReuseWaitOutcome: Equatable, Sendable {
        case ready(state: SpotlightOverlayState, resultReadyWindowID: Int?)
        case cancelled
        case failed(reason: KeyboardTargetBlockReason, observedState: SpotlightOverlayState, detail: String)
    }

    /// Bounded poll (`~350ms` real wall-clock monotonic deadline) verifying positive Spotlight
    /// query/result refresh evidence (AX result digest change, revision advance, or Spotlight
    /// result-region luma digest change) after hot reuse (`cmd+a` + `backspace` -> `text`) before
    /// allowing immediate `press enter` (Issue #98 Defect A). Fail-closed on timeout; NEVER called
    /// for normal cold-open Spotlight launches (0ms added delay on cold open).
    internal func waitForSpotlightHotReuseRefresh(
        _ hotReuse: SpotlightHotReuseState,
        epoch: UInt64
    ) async -> SpotlightHotReuseWaitOutcome {
        let pollNs = SpotlightInputPolicy.hotReusePollIntervalNs
        let timeoutNs = spotlightHotReuseRefreshTimeoutNs
        let maxPolls = max(1, Int(timeoutNs / pollNs))
        let startMonotonic = monotonicNowProvider()
        let deadlineMonotonic = startMonotonic + (Double(timeoutNs) / 1_000_000_000.0)
        let useSimulatedClock = (env.postActionSleep != nil)
        var simulatedElapsedNs: UInt64 = 0
        var lastPendingReason = "no_positive_refresh_evidence"
        var lastObservedState: SpotlightOverlayState = .queryReady

        for attempt in 0...maxPolls {
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                return .cancelled
            }
            let elapsedNs: UInt64
            if useSimulatedClock {
                elapsedNs = simulatedElapsedNs
            } else {
                let sec = max(0, monotonicNowProvider() - startMonotonic)
                elapsedNs = UInt64(min(Double(UInt64.max), sec * 1_000_000_000.0))
            }

            var snapshot = spotlightPreflight(includeResultDigest: true)
            lastObservedState = SpotlightInputPolicy.classify(snapshot)
            if lastObservedState == .actionOnly {
                let liveAX = usesLiveKeyboardProbes ? KeyboardAXFocusContext.probeLive() : nil
                snapshot = applySameTurnSpotlightContinuityIfEligible(
                    snapshot,
                    axContext: liveAX,
                    expectedFocus: hotReuse.queryFocus,
                    baselineFocusGeneration: replyState.activeKeyboardTransaction?.baselineFocusGeneration,
                    epoch: epoch
                )
                lastObservedState = SpotlightInputPolicy.classify(snapshot)
            }
            // Post-probe monotonic deadline check: a slow synchronous AX probe finishing past
            // the 350ms deadline must never authorize stale dispatch.
            if !useSimulatedClock && monotonicNowProvider() > deadlineMonotonic {
                lastPendingReason = "deadline_exceeded_post_probe"
                break
            }
            let currentThumb = currentWatchdogThumbnailReading()?.thumbnail
            let observedVisualDigest = snapshot?.visualDigest
                ?? currentThumb.flatMap { SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: $0) }

            switch SpotlightInputPolicy.evaluateHotReuseRefresh(
                state: hotReuse,
                snapshot: snapshot,
                elapsedNs: elapsedNs,
                observedVisualDigest: observedVisualDigest
            ) {
            case .refreshed:
                return .ready(state: lastObservedState, resultReadyWindowID: snapshot?.resultReadyWindowID)
            case .lostFocus(let state):
                return .failed(
                    reason: .spotlightNotQueryReady,
                    observedState: state,
                    detail: "Spotlight lost editable query focus (\(state.rawValue)) before Enter."
                )
            case .pending(let pendingReason):
                lastPendingReason = pendingReason
            }

            if attempt < maxPolls {
                if useSimulatedClock {
                    if simulatedElapsedNs >= timeoutNs { break }
                    if let customSleep = env.postActionSleep {
                        await customSleep(pollNs)
                    }
                    simulatedElapsedNs &+= pollNs
                } else {
                    let remainingSec = deadlineMonotonic - monotonicNowProvider()
                    if remainingSec <= 0 { break }
                    let stepNs = min(pollNs, UInt64(max(1.0, remainingSec * 1_000_000_000.0)))
                    let ok = await Self.sleepCheckingEpoch(
                        nanoseconds: stepNs,
                        expectedEpoch: epoch,
                        coordinator: epochCoordinator
                    )
                    if !ok {
                        return .cancelled
                    }
                }
            }
        }

        return .failed(
            reason: .spotlightQueryStale,
            observedState: lastObservedState,
            detail: "Spotlight hot-reuse query revision \(hotReuse.revision) did not confirm fresh results within \(timeoutNs / 1_000_000)ms (\(lastPendingReason)); aborted Enter to avoid launching a stale result."
        )
    }

    /// Deterministic Spotlight focus verification before firing trailing keyboard/text commands
    /// after `hotkey spotlight` in the same batch. Returns `true` when command execution may proceed,
    /// or `false` when cancelled / aborted because Spotlight was `.actionOnly` or `.closed`.
    internal func verifySpotlightBeforeCommandIfNeeded(
        _ cmd: SkydiveAppEvent.Command,
        epoch: UInt64
    ) async -> Bool {
        // Escape can dismiss a failed search. It does not authorize subsequent text or Enter.
        if cmd.kind == .press, let key = cmd.keyToken?.lowercased(), key == "esc" || key == "escape" {
            return true
        }
        if replyState.awaitingSpotlightVerification,
           Self.spotlightGuardedFollowUpCommands.contains(cmd.kind),
           shouldVerifySpotlightFocus() {
            let preSnapshot = replyState.preHotkeySpotlightSnapshot
            let allowResultReady = preSnapshot?.queryFocus != nil
                && replyState.activeKeyboardTransaction?.deliveryState == .fullyDelivered
                && SpotlightInputPolicy.isSpotlightSubmitOrSelectionKey(
                    cmd,
                    activeModifierFlags: commandExecutor.state.activeModifierFlags
                )
            let outcome = await verifySpotlightOverlayVisible(
                epoch: epoch,
                preHotkeySnapshot: preSnapshot,
                allowResultReady: allowResultReady
            )
            guard !Task.isCancelled, epoch == turnEpoch else { return false }
            // A reused query must still own the keyboard when submitting the text.
            if !outcome.verified || cmd.kind != .text || preSnapshot?.queryFocus == nil {
                replyState.awaitingSpotlightVerification = false
                replyState.preHotkeySpotlightSnapshot = nil
            }
            if !outcome.verified {
                let skippedCount = pendingCommands.count + 1
                let deliveryState: KeyboardDeliveryState = replyState.activeKeyboardTransaction?.deliveryState ?? .notStarted
                let gateName = (cmd.kind == .press && replyState.activeKeyboardTransaction != nil) ? "commit" : "preflight"
                replyState.abortedBatchOnError = true
                replyState.errorDiagnostics.append(
                    "\(Self.spotlightVerificationFailureDiagnostic) (spotlight_state=\(outcome.observedState.rawValue), delivery_state=\(deliveryState.rawValue))"
                )
                telemetry.logEvent(
                    "spotlight.focus_verification_failed",
                    fields: [
                        "aborted_command": cmd.kind.rawValue,
                        "skipped_commands": skippedCount,
                        "spotlight_state": outcome.observedState.rawValue,
                        "delivery_state": deliveryState.rawValue,
                    ]
                )
                telemetry.logEvent(
                    "keyboard.target_guard_blocked",
                    fields: KeyboardTargetGuard.telemetryFields(
                        gate: gateName,
                        command: cmd.kind.rawValue,
                        reason: .spotlightNotQueryReady,
                        deliveryState: deliveryState,
                        expected: expectedKeyboardTarget,
                        observed: nil,
                        extra: ["spotlight_state": outcome.observedState.rawValue]
                    )
                )
                pendingCommands.removeAll()
                await revokeKeyboardFocus(.spotlightNotQueryReady, delivery: deliveryState, epoch: epoch, verification: outcome)
                return false
            }
            replyState.lastVerifiedSpotlightState = outcome.observedState
            replyState.lastVerifiedSpotlightQueryFocus = outcome.verifiedFocus
            replyState.lastVerifiedSpotlightResultReadyWindowID = outcome.resultReadyWindowID
            replyState.lastVerifiedSpotlightWindowIDs = outcome.visibleWindowIDs.isEmpty ? nil : outcome.visibleWindowIDs
            if let verifiedFocus = outcome.verifiedFocus {
                let underlyingPID = replyState.spotlightLaunchUnderlyingAppPID
                    ?? spotlightOpenedByCurrentTurn?.underlyingAppPID
                let currentGen = keyboardTargetGuardProbes?.focusGeneration()
                    ?? ExternalAppTracker.shared.currentFocusGeneration
                let alreadyDelivered = spotlightOpenedByCurrentTurn?.verifiedFocus == verifiedFocus
                    && spotlightOpenedByCurrentTurn?.deliveredQueryText == true
                spotlightOpenedByCurrentTurn = TurnOpenedSpotlightState(
                    turnEpoch: epoch,
                    verifiedFocus: verifiedFocus,
                    underlyingAppPID: underlyingPID,
                    dismissalTarget: outcome.dismissalTarget,
                    deliveredQueryText: alreadyDelivered,
                    verifiedFocusGeneration: currentGen
                )
                revokedSpotlightRecoveryCandidate = nil
                if isUnderlyingAppUnchangedForSpotlight(underlyingPID) {
                    keyboardFocusLoss = nil
                }
            }
            if !replyState.awaitingSpotlightVerification {
                replyState.spotlightLaunchUnderlyingAppPID = nil
            }
        } else if replyState.awaitingSpotlightVerification,
                  [.click, .confirm, .stop, .hangup].contains(cmd.kind)
                    || (cmd.kind == .hotkey && cmd.hotkeyName.flatMap(SymbolicHotKey.parse) != .spotlight) {
            replyState.awaitingSpotlightVerification = false
            replyState.preHotkeySpotlightSnapshot = nil
            replyState.spotlightLaunchUnderlyingAppPID = nil
        }
        return true
    }

    // MARK: - Foreground Focus Observation & KeyboardTargetGuard Integration (#74 & #98)

    internal func observeForegroundFocusForSession(
        expectedPID: pid_t?,
        expectedWindowID: CGWindowID?
    ) -> ForegroundFocusObservation {
        if let injected = focusObservationProvider {
            return injected(expectedPID, expectedWindowID)
        }
        if env.frontmostAppProvider != nil || env.frontmostApp != nil {
            let front = currentFrontmostIdentity()
            let curWin = expectedPID.flatMap { $0 > 0 ? currentFrontmostWindowID(forPID: $0) : nil }
            if let expPID = expectedPID, front.pid == expPID && front.pid > 0 {
                let unchanged = (expectedWindowID == nil || curWin == nil || curWin == expectedWindowID)
                return ForegroundFocusObservation(
                    rawFrontmost: front,
                    disposition: .interactiveOrSensitive,
                    evidence: FocusOverlayEvidence(
                        axAvailable: true,
                        candidateIsInteractive: false,
                        originalWindowUnchanged: unchanged
                    ),
                    expectedAppWindowID: curWin
                )
            }
            let evidence = FocusOverlayEvidence(axAvailable: true)
            let disposition = FocusDisposition.classify(candidate: front, evidence: evidence)
            return ForegroundFocusObservation(
                rawFrontmost: front,
                disposition: disposition,
                evidence: evidence,
                expectedAppWindowID: curWin
            )
        }
        return SecureInputFocus.observeLiveForegroundFocus(
            expectedPID: expectedPID,
            expectedWindowID: expectedWindowID
        )
    }

    internal func isUnderlyingAppUnchangedForSpotlight(_ expectedUnderlyingPID: pid_t?) -> Bool {
        guard let expectedUnderlyingPID, expectedUnderlyingPID > 0 else { return true }
        let front = currentFrontmostIdentity()
        guard front.pid > 0 else { return true }
        let lowerBundle = front.bundleID.lowercased()
        if lowerBundle == "com.apple.spotlight" || lowerBundle == "com.apple.campo" {
            return true
        }
        if FocusDisposition.isPassiveOverlayCandidate(bundleID: front.bundleID, name: front.name) {
            return true
        }
        if ExternalAppTracker.shared.isSelfApp(pid: front.pid, bundleID: front.bundleID, name: front.name) {
            return true
        }
        return front.pid == expectedUnderlyingPID
    }

    /// Checks whether the Spotlight overlay opened by `hotkey spotlight` earlier in this SAME turn
    /// (`spotlightOpenedByCurrentTurn`) is STILL visibly open over the same underlying app.
    /// Automatically clears `spotlightOpenedByCurrentTurn` when the turn epoch changes, target app
    /// switches, or the agent-opened Spotlight window closes/swaps.
    @discardableResult
    internal func refreshAgentOpenedSpotlightIfStillActive(epoch: UInt64) -> Bool {
        guard let opened = spotlightOpenedByCurrentTurn, opened.turnEpoch == epoch else {
            spotlightOpenedByCurrentTurn = nil
            return false
        }
        guard isUnderlyingAppUnchangedForSpotlight(opened.underlyingAppPID) else {
            spotlightOpenedByCurrentTurn = nil
            return false
        }

        if let customProbes = keyboardTargetGuardProbes {
            let obs = customProbes.observeTarget()
            let lowerBundle = obs.process.bundleID.lowercased()
            if obs.process.pid > 0,
               lowerBundle != "com.apple.spotlight",
               lowerBundle != "com.apple.campo",
               !FocusDisposition.isPassiveOverlayCandidate(bundleID: obs.process.bundleID, name: obs.process.appName),
               let expectedPID = opened.underlyingAppPID,
               obs.process.pid != expectedPID {
                spotlightOpenedByCurrentTurn = nil
                return false
            }
            switch opened.verifiedFocus {
            case .window(let wid):
                if let idsProbe = customProbes.spotlightVisibleWindowIDs {
                    guard let liveIDs = idsProbe(), liveIDs.contains(wid) else {
                        spotlightOpenedByCurrentTurn = nil
                        return false
                    }
                }
                if let winProbe = customProbes.spotlightWindowVisible {
                    guard winProbe(wid) else {
                        spotlightOpenedByCurrentTurn = nil
                        return false
                    }
                    return true
                }
                let spotState = obs.spotlightState ?? customProbes.spotlightState?() ?? .closed
                let spotFocus = obs.spotlightFocus ?? customProbes.spotlightFocus?()
                let spotResultWID = obs.spotlightResultReadyWindowID ?? customProbes.spotlightResultReadyWindowID?()
                let stateOK: Bool = {
                    switch spotState {
                    case .queryReady:
                        return spotFocus == nil || spotFocus == .window(wid)
                    case .resultReady:
                        guard !KeyboardTargetGuard.hasExternalEditableAXFocus(obs.axContext) else { return false }
                        return (spotFocus == nil || spotFocus == .window(wid))
                            && (spotResultWID == nil || spotResultWID == wid)
                    case .actionOnly, .closed:
                        return false
                    }
                }()
                guard stateOK else {
                    spotlightOpenedByCurrentTurn = nil
                    return false
                }
                return true
            case .injected:
                let spotState = obs.spotlightState ?? customProbes.spotlightState?() ?? .closed
                let ok = spotState == .queryReady
                    || (spotState == .resultReady && !KeyboardTargetGuard.hasExternalEditableAXFocus(obs.axContext))
                guard ok else {
                    spotlightOpenedByCurrentTurn = nil
                    return false
                }
                return true
            }
        }

        if let boolCheck = env.isSpotlightVisible {
            guard opened.verifiedFocus == .injected, boolCheck() else {
                spotlightOpenedByCurrentTurn = nil
                return false
            }
            return true
        }

        guard shouldVerifySpotlightFocus() else {
            spotlightOpenedByCurrentTurn = nil
            return false
        }

        switch opened.verifiedFocus {
        case .window(let wid):
            guard let snap = spotlightWindowVisibilitySnapshotForContinuation(),
                  snap.containsVisibleWindow(id: wid) else {
                spotlightOpenedByCurrentTurn = nil
                return false
            }
            if let focus = snap.queryFocus, focus != .window(wid) {
                spotlightOpenedByCurrentTurn = nil
                return false
            }
            return true
        case .injected:
            spotlightOpenedByCurrentTurn = nil
            return false
        }
    }

    internal func establishExpectedKeyboardTarget(intent: ExpectedKeyboardTarget.Intent) {
        guard keyboardFocusLoss == nil || intent == .click || intent == .spotlightHotkey else { return }
        if intent == .spotlightHotkey {
            expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
            return
        }
        let obs = observeForegroundFocusForSession(expectedPID: nil, expectedWindowID: nil)
        let front = obs.rawFrontmost
        guard front.pid > 0 else { return }
        if FocusDisposition.isPassiveOverlayCandidate(bundleID: front.bundleID, name: front.name) {
            return
        }
        // Never allow non-Spotlight intents (`turnContext`, `click`, `focusShortcut`, `appSwitchShortcut`)
        // to adopt an externally opened Spotlight/Campo window or any sensitive system overlay.
        if FocusDisposition.isInteractiveOrSensitiveSystemApp(bundleID: front.bundleID, name: front.name) {
            return
        }
        let hasMockFrontmost = (env.frontmostAppProvider != nil || env.frontmostApp != nil || focusObservationProvider != nil)
        let process = KeyboardProcessIdentity.from(
            appIdentity: front,
            launchDate: hasMockFrontmost ? nil : NSRunningApplication(processIdentifier: front.pid)?.launchDate
        )
        let winID = currentFrontmostWindowID(forPID: front.pid)
        expectedKeyboardTarget = .app(process: process, windowID: winID, intent: intent)
        if let probe = keyboardTargetGuardProbes?.hasModalSheet ?? liveModalSheetProbeForTesting {
            expectedKeyboardModalSheet = probe(front.pid)
        } else {
            expectedKeyboardModalSheet = usesLiveKeyboardProbes ? SecureInputFocus.hasFocusedModalSheet(forPID: front.pid) : nil
        }
        if keyboardFocusLoss != nil, intent == .click {
            let check = makeKeyboardTargetGuard().preflight(expected: expectedKeyboardTarget)
            // Electron controls may have a non-standard role, but a different AX owner
            // or an unavailable live focus probe cannot prove recovery after a loss.
            let ax = check.observed.axContext
            let ownsInput = ax == nil && !usesLiveKeyboardProbes || ax?.focusedElementPID == front.pid
            if check.validation.isAllowed, ownsInput, check.observed.focusDisposition == .interactiveOrSensitive {
                keyboardFocusLoss = nil
            } else {
                expectedKeyboardTarget = nil
            }
        }
    }

    var usesLiveKeyboardProbes: Bool {
        commandExecutor.settings.postEvents
            && env.frontmostAppProvider == nil
            && env.frontmostApp == nil
            && env.textAction == nil
            && env.pressKeysAction == nil
            && focusObservationProvider == nil
    }

    internal func makeKeyboardTargetGuard(
        preverifiedSpotlightState: SpotlightOverlayState? = nil,
        preverifiedSpotlightFocus: SpotlightWindowSnapshot.QueryFocus? = nil,
        preverifiedSpotlightResultReadyWindowID: Int? = nil,
        preverifiedSpotlightWindowIDs: Set<Int>? = nil
    ) -> KeyboardTargetGuard {
        if let customProbes = keyboardTargetGuardProbes {
            return KeyboardTargetGuard(probes: customProbes)
        }
        let expected = self.expectedKeyboardTarget
        let isLiveOSMode = usesLiveKeyboardProbes
        let isComposerFocusedSnapshot = state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false)
        let isSecureInputSnapshot: Bool = {
            if let checker = commandExecutor.delegates.checkSecureInput {
                return checker()
            }
            return commandExecutor.settings.postEvents && SecureInputFocus.isSecureInputActive()
        }()
        let focusObs = observeForegroundFocusForSession(
            expectedPID: expected?.expectedProcess?.pid,
            expectedWindowID: expected?.expectedWindowID
        )
        let observedWinID = focusObs.rawFrontmost.pid > 0
            ? currentFrontmostWindowID(forPID: focusObs.rawFrontmost.pid)
            : nil
        let observedProcess = KeyboardProcessIdentity.from(
            appIdentity: focusObs.rawFrontmost,
            launchDate: isLiveOSMode ? NSRunningApplication(processIdentifier: focusObs.rawFrontmost.pid)?.launchDate : nil
        )
        let probedSpotlightSnap: SpotlightWindowSnapshot? = {
            if preverifiedSpotlightState != nil || preverifiedSpotlightFocus != nil || preverifiedSpotlightResultReadyWindowID != nil {
                return nil
            }
            guard expected?.isSpotlight == true, shouldVerifySpotlightFocus() else {
                return nil
            }
            return spotlightPreflight()
        }()
        let resolvedSpotlightState: SpotlightOverlayState? = preverifiedSpotlightState
            ?? (preverifiedSpotlightFocus != nil ? .queryReady
                : (preverifiedSpotlightResultReadyWindowID != nil ? .resultReady
                    : probedSpotlightSnap.map { SpotlightInputPolicy.classify($0) }))
        let resolvedSpotlightFocus: SpotlightWindowSnapshot.QueryFocus? = preverifiedSpotlightFocus
            ?? probedSpotlightSnap?.queryFocus
        let resolvedSpotlightResultReadyWID: Int? = preverifiedSpotlightResultReadyWindowID
            ?? probedSpotlightSnap?.resultReadyWindowID
        let baselineSpotlightWindowIDs: Set<Int>? = {
            if let pre = preverifiedSpotlightWindowIDs, !pre.isEmpty {
                return pre
            }
            if let probed = probedSpotlightSnap, !probed.allVisibleWindowIDs.isEmpty {
                return probed.allVisibleWindowIDs
            }
            if case .window(let wid) = resolvedSpotlightFocus {
                return [wid]
            }
            if let resultWID = resolvedSpotlightResultReadyWID {
                return [resultWID]
            }
            return nil
        }()

        let windowIDClosure: (@Sendable (pid_t) -> CGWindowID?)?
        if let injectedWin = self.liveWindowIDProbeForTesting {
            windowIDClosure = injectedWin
        } else if isLiveOSMode {
            windowIDClosure = { SecureInputFocus.frontmostWindowID(forPID: $0) }
        } else {
            windowIDClosure = nil
        }

        let modalSheetClosure: (@Sendable (pid_t) -> Bool)?
        if let injectedSheet = self.liveModalSheetProbeForTesting {
            modalSheetClosure = injectedSheet
        } else if isLiveOSMode {
            modalSheetClosure = { SecureInputFocus.hasFocusedModalSheet(forPID: $0) }
        } else {
            modalSheetClosure = nil
        }

        let initialHasModalSheet: Bool = (observedProcess.pid > 0)
            ? (modalSheetClosure?(observedProcess.pid) ?? false)
            : false
        let axContext: KeyboardAXFocusContext? = isLiveOSMode ? KeyboardAXFocusContext.probeLive() : nil
        let focusGen = ExternalAppTracker.shared.currentFocusGeneration
        let snapshot = KeyboardTargetSnapshot(
            process: observedProcess,
            windowID: observedWinID,
            axContext: axContext,
            spotlightState: resolvedSpotlightState,
            spotlightFocus: resolvedSpotlightFocus,
            spotlightResultReadyWindowID: resolvedSpotlightResultReadyWID,
            spotlightVisibleWindowIDs: baselineSpotlightWindowIDs,
            hasFocusedModalSheet: initialHasModalSheet,
            isComposerFocused: isComposerFocusedSnapshot,
            isSecureInputActive: isSecureInputSnapshot,
            focusGeneration: focusGen,
            focusDisposition: focusObs.disposition
        )

        let secureInputClosure: @Sendable () -> Bool
        if let delegateCheck = commandExecutor.delegates.checkSecureInput {
            secureInputClosure = delegateCheck
        } else {
            let postEvents = commandExecutor.settings.postEvents
            secureInputClosure = { postEvents && SecureInputFocus.isSecureInputActive() }
        }
        let processAliveClosure: @Sendable (KeyboardProcessIdentity) -> Bool
        if isLiveOSMode {
            processAliveClosure = { KeyboardProcessIdentity.isLiveProcessAlive($0) }
        } else {
            processAliveClosure = { $0.pid > 0 }
        }
        let spotlightClosure: (@Sendable () -> SpotlightOverlayState)?
        let spotlightFocusClosure: (@Sendable () -> SpotlightWindowSnapshot.QueryFocus?)?
        let spotlightResultReadyWIDClosure: (@Sendable () -> Int?)?
        let spotlightSnapshotClosure: (@Sendable () -> SpotlightWindowSnapshot?)?
        let spotlightWindowVisibleClosure: (@Sendable (Int) -> Bool)?
        if expected?.isSpotlight == true && shouldVerifySpotlightFocus() {
            if let boolCheck = env.isSpotlightVisible {
                spotlightClosure = { boolCheck() ? .queryReady : .closed }
                spotlightFocusClosure = { boolCheck() ? .injected : nil }
                spotlightResultReadyWIDClosure = nil
                spotlightSnapshotClosure = {
                    var snap = SpotlightWindowSnapshot()
                    if boolCheck() { snap.queryFocus = .injected }
                    return snap
                }
                spotlightWindowVisibleClosure = nil
            } else if let provider = self.spotlightWindowSnapshotProvider {
                spotlightClosure = { SpotlightInputPolicy.classify(provider()) }
                spotlightFocusClosure = { provider()?.queryFocus }
                spotlightResultReadyWIDClosure = { provider()?.resultReadyWindowID }
                spotlightSnapshotClosure = provider
                spotlightWindowVisibleClosure = { expectedWID in
                    guard let snap = provider(), snap.containsVisibleWindow(id: expectedWID) else {
                        return false
                    }
                    if let initialIDs = baselineSpotlightWindowIDs,
                       !snap.allVisibleWindowIDs.isSubset(of: initialIDs) {
                        return false
                    }
                    if let focus = snap.queryFocus, focus != .window(expectedWID) {
                        return false
                    }
                    return true
                }
            } else {
                // Gate 1 / Gate 3 verify dual-AX query/result focus (`identifyFocusedQuery: true`, without
                // the 24-node AX digest walk). Gate 2 (`in_flight` mid-typing into an already Gate-1-verified
                // Spotlight window) uses `spotlightWindowVisible` (`identifyFocusedQuery: false`, pure
                // CGWindowList) verifying BOTH that `expectedWID` remains visible AND that NO brand-new
                // Spotlight/Campo window appeared alongside it (`currentIDs ⊆ initialIDs`).
                let liveQuery = self.liveSpotlightLiveQueryForTesting
                let liveProbe = self.liveSpotlightSnapshotProbeForTesting
                let freshSpotlightSnap: @Sendable () -> SpotlightWindowSnapshot? = {
                    liveQuery?(true, false)
                        ?? liveProbe?()
                        ?? Self.visibleSpotlightWindowSnapshotLive(identifyFocusedQuery: true, includeResultDigest: false)
                }
                spotlightSnapshotClosure = freshSpotlightSnap
                spotlightClosure = { SpotlightInputPolicy.classify(freshSpotlightSnap()) }
                spotlightFocusClosure = { freshSpotlightSnap()?.queryFocus }
                spotlightResultReadyWIDClosure = { freshSpotlightSnap()?.resultReadyWindowID }
                spotlightWindowVisibleClosure = { expectedWID in
                    let snap = liveQuery?(false, false)
                        ?? liveProbe?()
                        ?? Self.visibleSpotlightWindowSnapshotLive(identifyFocusedQuery: false, includeResultDigest: false)
                    guard let snap, snap.containsVisibleWindow(id: expectedWID) else {
                        return false
                    }
                    if let initialIDs = baselineSpotlightWindowIDs,
                       !snap.allVisibleWindowIDs.isSubset(of: initialIDs) {
                        return false
                    }
                    if let focus = snap.queryFocus, focus != .window(expectedWID) {
                        return false
                    }
                    return true
                }
            }
        } else {
            spotlightClosure = nil
            spotlightFocusClosure = nil
            spotlightResultReadyWIDClosure = nil
            spotlightSnapshotClosure = nil
            spotlightWindowVisibleClosure = nil
        }

        let monitor = self.physicalMonitor
        let probes = KeyboardTargetGuard.Probes(
            observeTarget: { snapshot },
            focusGeneration: { ExternalAppTracker.shared.currentFocusGeneration },
            isProcessAlive: processAliveClosure,
            isSecureInputActive: secureInputClosure,
            isComposerFocused: { isComposerFocusedSnapshot || monitor.isTextComposing },
            spotlightState: spotlightClosure,
            spotlightFocus: spotlightFocusClosure,
            spotlightResultReadyWindowID: spotlightResultReadyWIDClosure,
            spotlightSnapshot: spotlightSnapshotClosure,
            spotlightWindowVisible: spotlightWindowVisibleClosure,
            frontmostWindowID: windowIDClosure,
            hasModalSheet: modalSheetClosure
        )
        return KeyboardTargetGuard(probes: probes)
    }

    internal struct KeyboardPreflightResult {
        let allowed: Bool
        let guardInstance: KeyboardTargetGuard?
        let baselineGeneration: UInt64
        let baselineHasModalSheet: Bool
        let baselineSpotlightFocus: SpotlightWindowSnapshot.QueryFocus?
        let baselineSpotlightWindowIDs: Set<Int>?
        let expected: ExpectedKeyboardTarget?

        init(
            allowed: Bool,
            guardInstance: KeyboardTargetGuard?,
            baselineGeneration: UInt64,
            baselineHasModalSheet: Bool = false,
            baselineSpotlightFocus: SpotlightWindowSnapshot.QueryFocus? = nil,
            baselineSpotlightWindowIDs: Set<Int>? = nil,
            expected: ExpectedKeyboardTarget?
        ) {
            self.allowed = allowed
            self.guardInstance = guardInstance
            self.baselineGeneration = baselineGeneration
            self.baselineHasModalSheet = baselineHasModalSheet
            self.baselineSpotlightFocus = baselineSpotlightFocus
            self.baselineSpotlightWindowIDs = baselineSpotlightWindowIDs
            self.expected = expected
        }
    }

    /// RT24 Consensus positive signal (b): promotes an `.actionOnly` Spotlight snapshot to
    /// `.resultReady` ONLY when ALL invariants hold:
    /// 1. Red line: `externalEditableFocusDetected == false` and live AX does NOT report an editable
    ///    focused element in another app (0% WeChat / Notes leak);
    /// 2. Exact same full-size Spotlight `windowID` was already verified `.queryReady` earlier in
    ///    this SAME turn AND successfully received `text <query>` (`deliveredQueryText == true`);
    /// 3. That exact `windowID` is still visibly open (and passes full-size panel geometry when known);
    /// 4. Zero user `focusGeneration` drift and unchanged underlying app.
    internal func applySameTurnSpotlightContinuityIfEligible(
        _ snapshot: SpotlightWindowSnapshot?,
        axContext: KeyboardAXFocusContext?,
        expectedFocus: SpotlightWindowSnapshot.QueryFocus?,
        baselineFocusGeneration: UInt64?,
        epoch: UInt64
    ) -> SpotlightWindowSnapshot? {
        guard var snap = snapshot else { return nil }
        guard SpotlightInputPolicy.classify(snap) == .actionOnly else { return snap }
        guard !snap.externalEditableFocusDetected,
              !KeyboardTargetGuard.hasExternalEditableAXFocus(axContext) else {
            return snap
        }
        guard let opened = spotlightOpenedByCurrentTurn,
              opened.turnEpoch == epoch,
              opened.deliveredQueryText,
              isUnderlyingAppUnchangedForSpotlight(opened.underlyingAppPID) else {
            return snap
        }
        guard case .window(let expectedWID) = (expectedFocus ?? opened.verifiedFocus),
              opened.verifiedFocus == .window(expectedWID),
              snap.containsVisibleWindow(id: expectedWID) else {
            return snap
        }
        if let fullSizeIDs = snap.fullSizeSearchPanelWindowIDs, !fullSizeIDs.contains(expectedWID) {
            return snap
        }
        if snap.allVisibleWindowIDs.count > 1 {
            return snap
        }
        let currentGen = keyboardTargetGuardProbes?.focusGeneration()
            ?? ExternalAppTracker.shared.currentFocusGeneration
        let expectedGen = baselineFocusGeneration ?? opened.verifiedFocusGeneration
        guard currentGen == expectedGen else {
            return snap
        }
        snap.resultReadyWindowID = expectedWID
        return snap
    }

    /// Bounded async re-probe when Spotlight transiently reports `.actionOnly` right before a
    /// submit/selection key (`press enter`/`return`, `up`, `down`, `tab`).
    /// Always acquires a brand-new `KeyboardTargetGuard` / fresh `KeyboardTargetSnapshot` and never
    /// keeps rejecting with a stale pre-retry `.actionOnly` snapshot. Falls back to same-turn
    /// continuity signal (b) ONLY after bounded re-probing if the red line and all continuity
    /// invariants hold.
    internal func reprobeSpotlightForSubmitIfNeeded(
        expectedFocus: SpotlightWindowSnapshot.QueryFocus?,
        baselineFocusGeneration: UInt64?,
        transaction: KeyboardInputTransaction?,
        epoch: UInt64
    ) async -> (guardInstance: KeyboardTargetGuard, validation: KeyboardTargetValidation, observed: KeyboardTargetSnapshot)? {
        let intervalNs = SpotlightInputPolicy.commitReprobeIntervalNs
        let maxAttempts = SpotlightInputPolicy.commitReprobeMaxAttempts
        var latest: (guardInstance: KeyboardTargetGuard, validation: KeyboardTargetValidation, observed: KeyboardTargetSnapshot)?

        for _ in 0..<maxAttempts {
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                return nil
            }
            if let customSleep = env.postActionSleep {
                await customSleep(intervalNs)
            } else {
                let ok = await Self.sleepCheckingEpoch(
                    nanoseconds: intervalNs,
                    expectedEpoch: epoch,
                    coordinator: epochCoordinator
                )
                if !ok { return nil }
            }
            guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                return nil
            }

            let freshGuard = makeKeyboardTargetGuard()
            let (freshValidation, freshObserved): (KeyboardTargetValidation, KeyboardTargetSnapshot)
            if let transaction {
                (freshValidation, freshObserved) = freshGuard.verifyCommit(
                    transaction: transaction,
                    spotlightRequirement: .queryOrResultReady
                )
            } else {
                (freshValidation, freshObserved) = freshGuard.preflight(
                    expected: expectedKeyboardTarget,
                    spotlightRequirement: .queryOrResultReady
                )
            }
            latest = (freshGuard, freshValidation, freshObserved)
            if freshValidation.isAllowed {
                return latest
            }
            if freshValidation != .mismatch(.spotlightNotQueryReady)
                || freshObserved.spotlightState == .closed
                || KeyboardTargetGuard.hasExternalEditableAXFocus(freshObserved.axContext) {
                return latest
            }
        }

        // If Campo AX stayed silent across bounded re-probes while the exact same full-size
        // Spotlight window that just received `text <query>` in this turn remains visibly open
        // with zero focus drift and zero external editable focus, apply RT24 signal (b).
        if keyboardTargetGuardProbes == nil, shouldVerifySpotlightFocus() {
            let liveAX = usesLiveKeyboardProbes ? KeyboardAXFocusContext.probeLive() : nil
            let rawSnap = spotlightPreflight()
            if let promoted = applySameTurnSpotlightContinuityIfEligible(
                rawSnap,
                axContext: liveAX,
                expectedFocus: expectedFocus,
                baselineFocusGeneration: baselineFocusGeneration,
                epoch: epoch
            ), SpotlightInputPolicy.classify(promoted) == .resultReady {
                let freshGuard = makeKeyboardTargetGuard(
                    preverifiedSpotlightState: .resultReady,
                    preverifiedSpotlightResultReadyWindowID: promoted.resultReadyWindowID,
                    preverifiedSpotlightWindowIDs: promoted.allVisibleWindowIDs
                )
                let (freshValidation, freshObserved): (KeyboardTargetValidation, KeyboardTargetSnapshot)
                if let transaction {
                    (freshValidation, freshObserved) = freshGuard.verifyCommit(
                        transaction: transaction,
                        spotlightRequirement: .queryOrResultReady
                    )
                } else {
                    (freshValidation, freshObserved) = freshGuard.preflight(
                        expected: expectedKeyboardTarget,
                        spotlightRequirement: .queryOrResultReady
                    )
                }
                return (freshGuard, freshValidation, freshObserved)
            }
        }
        return latest
    }

    internal struct CrossRoundSpotlightSelfHealResult {
        let state: SpotlightOverlayState
        let queryFocus: SpotlightWindowSnapshot.QueryFocus?
        let resultReadyWindowID: Int?
        let visibleWindowIDs: Set<Int>?
    }

    /// Cross-round self-healing for a Spotlight lease revoked with `.spotlightNotQueryReady`:
    /// if Round 2/3 issues a submit/selection key (`press enter`/`return`, `up`, `down`, `tab`)
    /// while the EXACT same turn-owned Spotlight search panel is freshly verified `.resultReady`
    /// or `.queryReady` (with zero focus drift, unchanged underlying app, and zero external editable
    /// focus), clears `keyboardFocusLoss` and restores `.spotlight` ownership instead of deadlocking.
    internal func trySelfHealRevokedSpotlightForSubmitIfEligible(
        cmd: SkydiveAppEvent.Command,
        modifiers: CGEventFlags,
        epoch: UInt64
    ) -> CrossRoundSpotlightSelfHealResult? {
        guard let loss = keyboardFocusLoss,
              loss.reason == .spotlightNotQueryReady,
              loss.delivery != .partiallyDelivered,
              loss.delivery != .submissionUncertain,
              loss.delivery != .submitted,
              SpotlightInputPolicy.isSpotlightSubmitOrSelectionKey(cmd, activeModifierFlags: modifiers),
              replyState.spotlightHotReuseState == nil,
              let candidate = revokedSpotlightRecoveryCandidate,
              candidate.turnEpoch == epoch,
              candidate.deliveredQueryText,
              (loss.delivery == .fullyDelivered || loss.delivery == .notStarted),
              isUnderlyingAppUnchangedForSpotlight(candidate.underlyingAppPID) else {
            return nil
        }

        let currentGen = keyboardTargetGuardProbes?.focusGeneration()
            ?? ExternalAppTracker.shared.currentFocusGeneration
        guard currentGen == candidate.verifiedFocusGeneration else {
            return nil
        }

        if let customProbes = keyboardTargetGuardProbes {
            var obs = customProbes.observeTarget()
            if obs.isSecureInputActive || customProbes.isSecureInputActive()
                || obs.isComposerFocused || customProbes.isComposerFocused()
                || KeyboardTargetGuard.hasExternalEditableAXFocus(obs.axContext) {
                return nil
            }
            var state = obs.spotlightState ?? customProbes.spotlightState?() ?? .closed
            if state != .queryReady && state != .resultReady {
                // Re-probe fresh snapshot in case probe 1 returned stale `.actionOnly`.
                obs = customProbes.observeTarget()
                if obs.isSecureInputActive || customProbes.isSecureInputActive()
                    || obs.isComposerFocused || customProbes.isComposerFocused()
                    || KeyboardTargetGuard.hasExternalEditableAXFocus(obs.axContext) {
                    return nil
                }
                if let snapProbe = customProbes.spotlightSnapshot {
                    let freshSnap = snapProbe()
                    state = SpotlightInputPolicy.classify(freshSnap)
                    obs = obs.updatingSpotlight(
                        state: state,
                        focus: freshSnap?.queryFocus,
                        resultReadyWindowID: freshSnap?.resultReadyWindowID,
                        visibleWindowIDs: freshSnap.map(\.allVisibleWindowIDs)
                    )
                } else {
                    state = customProbes.spotlightState?() ?? obs.spotlightState ?? .closed
                }
            }
            guard state == .queryReady || state == .resultReady else { return nil }
            if case .window(let expectedWID) = candidate.verifiedFocus {
                if let visIDs = obs.spotlightVisibleWindowIDs, !visIDs.contains(expectedWID) {
                    return nil
                }
                if state == .queryReady {
                    guard obs.spotlightFocus == .window(expectedWID) else { return nil }
                } else {
                    if let resWID = obs.spotlightResultReadyWindowID, resWID != expectedWID {
                        return nil
                    }
                    if let focus = obs.spotlightFocus, focus != .window(expectedWID) {
                        return nil
                    }
                }
            }
            keyboardFocusLoss = nil
            revokedSpotlightRecoveryCandidate = nil
            spotlightOpenedByCurrentTurn = candidate
            expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
            telemetry.logEvent("spotlight.cross_round_self_healed", fields: [
                "command": cmd.keyToken ?? cmd.kind.rawValue,
                "spotlight_state": state.rawValue,
            ])
            return CrossRoundSpotlightSelfHealResult(
                state: state,
                queryFocus: (state == .queryReady) ? obs.spotlightFocus : nil,
                resultReadyWindowID: (state == .resultReady) ? obs.spotlightResultReadyWindowID : nil,
                visibleWindowIDs: obs.spotlightVisibleWindowIDs
            )
        }

        guard shouldVerifySpotlightFocus() else { return nil }
        let isSecure = commandExecutor.delegates.checkSecureInput?()
            ?? (commandExecutor.settings.postEvents && SecureInputFocus.isSecureInputActive())
        let isComposer = state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false)
        guard !isSecure, !isComposer else { return nil }
        if usesLiveKeyboardProbes, KeyboardTargetGuard.hasExternalEditableAXFocus(.probeLive()) {
            return nil
        }
        guard let snap = spotlightPreflight(), !snap.externalEditableFocusDetected else { return nil }
        let state = SpotlightInputPolicy.classify(snap)
        guard state == .queryReady || state == .resultReady else { return nil }
        guard snap.matchesSpotlightWindowFocus(candidate.verifiedFocus) else { return nil }

        keyboardFocusLoss = nil
        revokedSpotlightRecoveryCandidate = nil
        spotlightOpenedByCurrentTurn = candidate
        expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
        telemetry.logEvent("spotlight.cross_round_self_healed", fields: [
            "command": cmd.keyToken ?? cmd.kind.rawValue,
            "spotlight_state": state.rawValue,
        ])
        return CrossRoundSpotlightSelfHealResult(
            state: state,
            queryFocus: (state == .queryReady) ? snap.queryFocus : nil,
            resultReadyWindowID: (state == .resultReady) ? snap.resultReadyWindowID : nil,
            visibleWindowIDs: snap.allVisibleWindowIDs.isEmpty ? nil : snap.allVisibleWindowIDs
        )
    }

    /// Runs Gate 1 (before `text` / Spotlight commands) and Gate 3 (before coupled `press enter`),
    /// handling passive overlay re-verification, Spotlight 4-state enforcement & bounded re-probing,
    /// cross-round `.resultReady` self-healing, Spotlight hot-reuse `QueryRevision` refresh waits,
    /// structured telemetry (`keyboard.target_guard_blocked`), and batch abort on failure.
    internal func verifyKeyboardTargetBeforeCommandIfNeeded(
        _ cmd: SkydiveAppEvent.Command,
        epoch: UInt64
    ) async -> KeyboardPreflightResult {
        let preverifiedSpotlightState = replyState.lastVerifiedSpotlightState
        var preverifiedSpotlightFocus = replyState.lastVerifiedSpotlightQueryFocus
        var preverifiedSpotlightResultReadyWID = replyState.lastVerifiedSpotlightResultReadyWindowID
        var preverifiedSpotlightWindowIDs = replyState.lastVerifiedSpotlightWindowIDs
        var preverifiedSpotlight: SpotlightOverlayState? = preverifiedSpotlightState
            ?? (preverifiedSpotlightFocus != nil ? .queryReady
                : (preverifiedSpotlightResultReadyWID != nil ? .resultReady : nil))
        replyState.lastVerifiedSpotlightState = nil
        replyState.lastVerifiedSpotlightQueryFocus = nil
        replyState.lastVerifiedSpotlightResultReadyWindowID = nil
        replyState.lastVerifiedSpotlightWindowIDs = nil

        let modifiers = commandExecutor.state.activeModifierFlags
        let isSpotlightSubmitOrSelection = SpotlightInputPolicy.isSpotlightSubmitOrSelectionKey(
            cmd, activeModifierFlags: modifiers
        )
        let isSpotlightSelectionOnly = SpotlightInputPolicy.isSpotlightSelectionOnlyKey(
            cmd, activeModifierFlags: modifiers
        )
        let isSpotlightEditing = SpotlightInputPolicy.isSpotlightQueryEditingCommand(
            cmd, activeModifierFlags: modifiers
        )
        let requiresFocus = Self.requiresKeyboardFocus(cmd, modifiers: modifiers)
        let isCommit = SpotlightInputPolicy.isCoupledCommitKey(cmd, activeModifierFlags: modifiers)
            && replyState.activeKeyboardTransaction != nil
        let verifyingNewSpotlight = expectedKeyboardTarget?.isSpotlight == true
            && replyState.awaitingSpotlightVerification && !shouldVerifySpotlightFocus() && keyboardTargetGuardProbes != nil
        if let loss = keyboardFocusLoss,
           (requiresFocus || isSpotlightSubmitOrSelection || isSpotlightEditing),
           !verifyingNewSpotlight {
            if let healed = trySelfHealRevokedSpotlightForSubmitIfEligible(cmd: cmd, modifiers: modifiers, epoch: epoch) {
                preverifiedSpotlight = healed.state
                preverifiedSpotlightFocus = healed.queryFocus
                preverifiedSpotlightResultReadyWID = healed.resultReadyWindowID
                preverifiedSpotlightWindowIDs = healed.visibleWindowIDs
            } else if requiresFocus {
                blockUnfocusedInput(cmd, loss: loss)
                return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: 0, expected: nil)
            }
        }

        // Multi-round Spotlight continuation: if a previous round in this SAME turn opened Spotlight
        // via `hotkey spotlight` and that exact Spotlight window is still visibly open (`.queryReady`
        // or `.resultReady`) over the same underlying app, preserve `.spotlightHotkey` intent for
        // follow-up `text`, editing, and submit/selection (`enter`/`up`/`down`/`tab`) commands
        // instead of treating our own Spotlight overlay as a hostile `sensitive_overlay_active`.
        if expectedKeyboardTarget?.isSpotlight != true,
           (cmd.kind == .text || isSpotlightSubmitOrSelection || (cmd.kind == .press
               && SpotlightInputPolicy.targetIntentForPress(cmd) == nil
               && {
                   let raw = cmd.keyToken?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                   return raw != "esc" && raw != "escape"
               }())),
           refreshAgentOpenedSpotlightIfStillActive(epoch: epoch) {
            expectedKeyboardTarget = .spotlight(intent: .spotlightHotkey)
        }

        // If a prior round targeted Spotlight, and Spotlight has since closed cleanly (not visible)
        // before a non-commit focus-navigation shortcut like `press tab`, release the stale Spotlight
        // target so `press tab` targets the foreground app normally (while `text`, `cmd+v`, and
        // `press enter` still strictly enforce focus continuity and block on closed Spotlight).
        if expectedKeyboardTarget?.isSpotlight == true,
           !requiresFocus,
           !replyState.awaitingSpotlightVerification,
           SpotlightInputPolicy.targetIntentForPress(cmd) != nil,
           !isSpotlightVisibleForRecheck(),
           keyboardTargetGuardProbes == nil {
            expectedKeyboardTarget = nil
            spotlightOpenedByCurrentTurn = nil
        }

        let spotlightRequirement: SpotlightReadinessRequirement = isSpotlightSubmitOrSelection
            ? .queryOrResultReady
            : .queryReady
        let requiresSpotlightActionGate = expectedKeyboardTarget?.isSpotlight == true
            && (shouldVerifySpotlightFocus() || keyboardTargetGuardProbes != nil)
            && (isSpotlightSubmitOrSelection || isSpotlightEditing)

        // Paste, standalone Return, and Spotlight editing/selection commands need ownership checks.
        // Coupled Return has a stronger check against the original transaction in Gate 3 below.
        if (requiresFocus || requiresSpotlightActionGate) && !isCommit {
            // Release Composer focus first if a release hook exists, then verify Composer actually released!
            if state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false) {
                state.onReleaseFocus?()
            }

            // If a transient passive overlay or `.unknown` / `PID == 0` focus flickers over the expected
            // external app, wait for confirmed restoration; fail closed immediately if unconfirmed!
            if case .app(let expectedProc, let expectedWin, _) = expectedKeyboardTarget {
                let liveObs = observeForegroundFocusForSession(
                    expectedPID: expectedProc.pid,
                    expectedWindowID: expectedWin
                )
                if liveObs.rawFrontmost.pid != expectedProc.pid
                    || liveObs.rawFrontmost.pid <= 0
                    || liveObs.disposition == .passiveOverlay
                    || liveObs.disposition == .unknown {
                    if liveObs.disposition == .passiveOverlay || liveObs.disposition == .unknown || liveObs.rawFrontmost.pid <= 0 {
                        let reverify = await waitForTransientOverlayClearIfNeeded(
                            expectedPID: expectedProc.pid,
                            expectedWindowID: expectedWin,
                            initialObservation: liveObs,
                            epoch: epoch
                        )
                        guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                            return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: 0, expected: expectedKeyboardTarget)
                        }
                        if !reverify.confirmed {
                            let finalObs = reverify.finalObservation
                            let blockReason: KeyboardTargetBlockReason = finalObs.rawFrontmost.pid <= 0
                                ? .unconfirmedTargetOwnership
                                : (FocusDisposition.isInteractiveOrSensitiveSystemApp(
                                    bundleID: finalObs.rawFrontmost.bundleID,
                                    name: finalObs.rawFrontmost.name
                                ) ? .sensitiveOverlayActive : .crossAppFocusDrift)
                            let deliveryState: KeyboardDeliveryState = .notStarted
                            let skippedCount = pendingCommands.count + 1
                            replyState.abortedBatchOnError = true
                            replyState.activeKeyboardTransaction = nil
                            replyState.spotlightHotReuseState = nil
                            let diagnostic = DesktopControlError.keyboardTargetBlocked(
                                deliveryState: deliveryState,
                                reason: blockReason,
                                detail: "Preflight target re-verification failed for \(cmd.kind.rawValue) (expected_pid=\(expectedProc.pid), observed=\(finalObs.rawFrontmost.name)/\(finalObs.rawFrontmost.pid))."
                            ).localizedDescription
                            replyState.errorDiagnostics.append(diagnostic)
                            telemetry.logEvent(
                                "keyboard.target_guard_blocked",
                                fields: KeyboardTargetGuard.telemetryFields(
                                    gate: "preflight",
                                    command: cmd.kind.rawValue,
                                    reason: blockReason,
                                    deliveryState: deliveryState,
                                    expected: expectedKeyboardTarget,
                                    observed: nil,
                                    extra: [
                                        "observed_pid": Int(finalObs.rawFrontmost.pid),
                                        "observed_bundle_id": finalObs.rawFrontmost.bundleID,
                                        "focus_disposition": finalObs.disposition.rawValue,
                                        "skipped_commands": skippedCount,
                                    ]
                                )
                            )
                            pendingCommands.removeAll()
                            await revokeKeyboardFocus(blockReason, delivery: deliveryState, epoch: epoch)
                            return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: 0, expected: expectedKeyboardTarget)
                        }
                    }
                }
            }

            var guardInstance = makeKeyboardTargetGuard(
                preverifiedSpotlightState: preverifiedSpotlight,
                preverifiedSpotlightFocus: preverifiedSpotlightFocus,
                preverifiedSpotlightResultReadyWindowID: preverifiedSpotlightResultReadyWID,
                preverifiedSpotlightWindowIDs: preverifiedSpotlightWindowIDs
            )
            var (validation, observed) = guardInstance.preflight(
                expected: expectedKeyboardTarget,
                spotlightRequirement: spotlightRequirement
            )
            // Bounded re-probe for standalone Spotlight submit/selection keys (`press enter`/`up`/`down`/`tab`)
            // when the first probe transiently returned `.actionOnly`: always adopt the newly acquired
            // fresh snapshot and never stay stuck rejecting with stale pre-retry `.actionOnly`.
            if expectedKeyboardTarget?.isSpotlight == true,
               spotlightRequirement == .queryOrResultReady,
               case .mismatch(.spotlightNotQueryReady) = validation,
               observed.spotlightState == .actionOnly,
               !KeyboardTargetGuard.hasExternalEditableAXFocus(observed.axContext) {
                if let rechecked = await reprobeSpotlightForSubmitIfNeeded(
                    expectedFocus: spotlightOpenedByCurrentTurn?.verifiedFocus,
                    baselineFocusGeneration: spotlightOpenedByCurrentTurn?.verifiedFocusGeneration,
                    transaction: nil,
                    epoch: epoch
                ) {
                    guardInstance = rechecked.guardInstance
                    validation = rechecked.validation
                    observed = rechecked.observed
                }
            }
            if case .app = expectedKeyboardTarget, validation.isAllowed,
               let baseline = expectedKeyboardModalSheet, baseline != observed.hasFocusedModalSheet {
                validation = .mismatch(.windowChanged)
            }
            if expectedKeyboardTarget?.isSpotlight == true, validation.isAllowed {
                if replyState.awaitingSpotlightVerification && !shouldVerifySpotlightFocus() {
                    // Immediate post-`hotkey spotlight` verification via injected `keyboardTargetGuardProbes`:
                    // eagerly bind the observed window focus (never leave an unbound `verifiedFocus == nil`).
                    if let obsFocus = observed.spotlightFocus {
                        spotlightOpenedByCurrentTurn = TurnOpenedSpotlightState(
                            turnEpoch: epoch,
                            verifiedFocus: obsFocus,
                            underlyingAppPID: replyState.spotlightLaunchUnderlyingAppPID,
                            verifiedFocusGeneration: observed.focusGeneration
                        )
                        revokedSpotlightRecoveryCandidate = nil
                        replyState.awaitingSpotlightVerification = false
                        replyState.preHotkeySpotlightSnapshot = nil
                        replyState.spotlightLaunchUnderlyingAppPID = nil
                    } else {
                        spotlightOpenedByCurrentTurn = nil
                        validation = .mismatch(.spotlightNotQueryReady)
                    }
                } else if let opened = spotlightOpenedByCurrentTurn {
                    if opened.turnEpoch != epoch || !isUnderlyingAppUnchangedForSpotlight(opened.underlyingAppPID) {
                        validation = .mismatch(.spotlightNotQueryReady)
                    } else if case .window(let openedWID) = opened.verifiedFocus {
                        if let obsFocus = observed.spotlightFocus, obsFocus != .window(openedWID) {
                            validation = .mismatch(.spotlightNotQueryReady)
                        } else if let resultWID = observed.spotlightResultReadyWindowID, resultWID != openedWID {
                            validation = .mismatch(.spotlightNotQueryReady)
                        } else if let visIDs = observed.spotlightVisibleWindowIDs, !visIDs.contains(openedWID) {
                            validation = .mismatch(.spotlightNotQueryReady)
                        }
                    }
                } else if shouldVerifySpotlightFocus() || keyboardTargetGuardProbes != nil {
                    // Fail closed: never allow `.spotlight` typing without an eagerly bound ownership record.
                    validation = .mismatch(.spotlightNotQueryReady)
                }
            }
            if case .mismatch(let reason) = validation {
                let deliveryState: KeyboardDeliveryState = .notStarted
                let skippedCount = pendingCommands.count + 1
                replyState.abortedBatchOnError = true
                replyState.activeKeyboardTransaction = nil
                replyState.spotlightHotReuseState = nil
                let diagnostic = DesktopControlError.keyboardTargetBlocked(
                    deliveryState: deliveryState,
                    reason: reason,
                    detail: "Preflight target check rejected \(cmd.kind.rawValue) (expected=\(expectedKeyboardTarget?.intentName ?? "none"), observed=\(observed.process.appName)/\(observed.process.pid))."
                ).localizedDescription
                replyState.errorDiagnostics.append(diagnostic)
                telemetry.logEvent(
                    "keyboard.target_guard_blocked",
                    fields: KeyboardTargetGuard.telemetryFields(
                        gate: "preflight",
                        command: cmd.kind.rawValue,
                        reason: reason,
                        deliveryState: deliveryState,
                        expected: expectedKeyboardTarget,
                        observed: observed,
                        extra: ["skipped_commands": skippedCount]
                    )
                )
                if reason == .spotlightNotQueryReady {
                    telemetry.logEvent(
                        "spotlight.focus_verification_failed",
                        fields: [
                            "aborted_command": cmd.kind.rawValue,
                            "skipped_commands": skippedCount,
                            "spotlight_state": (observed.spotlightState ?? .closed).rawValue,
                            "delivery_state": deliveryState.rawValue,
                        ]
                    )
                }
                pendingCommands.removeAll()
                await revokeKeyboardFocus(reason, delivery: deliveryState, epoch: epoch)
                return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: observed.focusGeneration, expected: expectedKeyboardTarget)
            }
            if verifyingNewSpotlight, spotlightOpenedByCurrentTurn?.turnEpoch == epoch {
                keyboardFocusLoss = nil
            }
            if cmd.kind != .text {
                if !isSpotlightSelectionOnly {
                    replyState.activeKeyboardTransaction = nil
                }
                return KeyboardPreflightResult(allowed: true, guardInstance: guardInstance, baselineGeneration: observed.focusGeneration, expected: expectedKeyboardTarget)
            }

            // Round-2+ continuation inside our still-open Spotlight window: capture the fresh
            // pre-retype hot-reuse `QueryRevision` baseline immediately before Round-2 `text` executes
            // (never prematurely at Round-1 end!) so delayed Round-1 results arriving between rounds
            // cannot falsely satisfy Round-2 Gate 3 freshness verification.
            if expectedKeyboardTarget?.isSpotlight == true,
               let opened = spotlightOpenedByCurrentTurn,
               opened.requiresHotReuseRefreshOnNextText {
                let preSnap: SpotlightWindowSnapshot? = shouldVerifySpotlightFocus()
                    ? spotlightPreflight(includeResultDigest: true)
                    : nil
                let preVisualDigest = preSnap?.visualDigest
                    ?? currentWatchdogThumbnailReading().flatMap {
                        SpotlightInputPolicy.spotlightResultRegionDigest(thumbnail: $0.thumbnail)
                    }
                spotlightQueryRevisionCounter &+= 1
                replyState.spotlightHotReuseState = SpotlightHotReuseState(
                    revision: spotlightQueryRevisionCounter,
                    queryFocus: opened.verifiedFocus,
                    preReuseQueryText: preSnap?.queryText,
                    preReuseResultDigest: preSnap?.resultDigest,
                    preReuseVisualDigest: preVisualDigest
                )
                spotlightOpenedByCurrentTurn?.requiresHotReuseRefreshOnNextText = false
            }

            let tx = KeyboardInputTransaction(
                expectedTarget: expectedKeyboardTarget,
                baselineFocusGeneration: observed.focusGeneration,
                baselineHasModalSheet: observed.hasFocusedModalSheet,
                baselineSpotlightFocus: observed.spotlightFocus,
                textUTF16Length: cmd.text?.utf16.count ?? 0,
                isSpotlightHotReuse: replyState.spotlightHotReuseState != nil,
                spotlightQueryRevision: replyState.spotlightHotReuseState?.revision,
                deliveryState: .notStarted,
                deliveredUTF16Units: 0
            )
            replyState.activeKeyboardTransaction = tx
            return KeyboardPreflightResult(
                allowed: true,
                guardInstance: guardInstance,
                baselineGeneration: observed.focusGeneration,
                baselineHasModalSheet: observed.hasFocusedModalSheet,
                baselineSpotlightFocus: observed.spotlightFocus,
                baselineSpotlightWindowIDs: observed.spotlightVisibleWindowIDs,
                expected: expectedKeyboardTarget
            )
        }

        // Gate 3 (Commit) for coupled `text` + `press enter`
        if isCommit, let tx = replyState.activeKeyboardTransaction {
            if state.isTextComposing || (state.isComposerHoldingKeyboardFocus?() ?? false) {
                state.onReleaseFocus?()
            }

            // 1. If Spotlight hot reuse (`cmd+a` + `backspace` -> `text`), run bounded `QueryRevision`
            //    refresh wait/poll before allowing immediate `press enter` (0ms on cold opens!).
            var hotReuseConfirmedState: SpotlightOverlayState? = nil
            var hotReuseConfirmedResultReadyWID: Int? = nil
            if let hotReuse = replyState.spotlightHotReuseState, shouldVerifySpotlightFocus() {
                let waitOutcome = await waitForSpotlightHotReuseRefresh(hotReuse, epoch: epoch)
                guard !Task.isCancelled, epoch == turnEpoch, !yieldingToSteering, !yieldingToPhysicalInput else {
                    return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: tx.baselineFocusGeneration, expected: tx.expectedTarget)
                }
                switch waitOutcome {
                case .ready(let confirmedState, let confirmedResultWID):
                    hotReuseConfirmedState = confirmedState
                    hotReuseConfirmedResultReadyWID = confirmedResultWID
                case .cancelled:
                    return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: tx.baselineFocusGeneration, expected: tx.expectedTarget)
                case .failed(let reason, let observedState, let detail):
                    let deliveryState: KeyboardDeliveryState = tx.deliveryState
                    let skippedCount = pendingCommands.count + 1
                    replyState.abortedBatchOnError = true
                    // A stale result must keep its transaction for any later bare Return.
                    // Actual focus loss revokes and clears it below.
                    let diagnostic = DesktopControlError.keyboardTargetBlocked(
                        deliveryState: deliveryState,
                        reason: reason,
                        detail: detail
                    ).localizedDescription
                    replyState.errorDiagnostics.append(diagnostic)
                    telemetry.logEvent(
                        "keyboard.target_guard_blocked",
                        fields: KeyboardTargetGuard.telemetryFields(
                            gate: "commit",
                            command: cmd.kind.rawValue,
                            reason: reason,
                            deliveryState: deliveryState,
                            expected: tx.expectedTarget,
                            observed: nil,
                            extra: [
                                "spotlight_state": observedState.rawValue,
                                "query_revision": hotReuse.revision,
                                "skipped_commands": skippedCount,
                            ]
                        )
                    )
                    telemetry.logEvent(
                        "spotlight.focus_verification_failed",
                        fields: [
                            "aborted_command": cmd.kind.rawValue,
                            "reason": reason.rawValue,
                            "spotlight_state": observedState.rawValue,
                            "query_revision": hotReuse.revision,
                            "delivery_state": deliveryState.rawValue,
                            "skipped_commands": skippedCount,
                        ]
                    )
                    pendingCommands.removeAll()
                    await revokeKeyboardFocus(reason, delivery: deliveryState, epoch: epoch)
                    return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: tx.baselineFocusGeneration, expected: tx.expectedTarget)
                }
            }

            // 2. Verify target continuity across the coupled `text` -> `press enter` boundary.
            //    For cold-open Spotlight launches backed by `env.isSpotlightVisible` bool hooks, avoid
            //    redundant extra polls (0ms added delay on cold opens).
            let commitPreverifiedSpotlight: SpotlightOverlayState? = {
                if tx.expectedTarget?.isSpotlight == true {
                    if let confirmed = hotReuseConfirmedState {
                        return confirmed // just confirmed above in waitForSpotlightHotReuseRefresh
                    }
                    if env.isSpotlightVisible != nil && keyboardTargetGuardProbes == nil {
                        return .queryReady // already verified right before `text` on cold open
                    }
                }
                return nil
            }()
            var guardInstance = makeKeyboardTargetGuard(
                preverifiedSpotlightState: commitPreverifiedSpotlight,
                preverifiedSpotlightFocus: commitPreverifiedSpotlight == .queryReady ? tx.baselineSpotlightFocus : nil,
                preverifiedSpotlightResultReadyWindowID: commitPreverifiedSpotlight == .resultReady ? hotReuseConfirmedResultReadyWID : nil
            )
            var (validation, observed) = guardInstance.verifyCommit(
                transaction: tx,
                spotlightRequirement: .queryOrResultReady
            )
            // Bounded async re-probe when Spotlight transiently reports `.actionOnly` immediately
            // after `text` (e.g. non-activating Campo panel shifting focus to result #1): ALWAYS
            // adopt the newly acquired fresh snapshot and never stay stuck on stale `.actionOnly`.
            if tx.expectedTarget?.isSpotlight == true,
               case .mismatch(.spotlightNotQueryReady) = validation,
               observed.spotlightState == .actionOnly,
               !KeyboardTargetGuard.hasExternalEditableAXFocus(observed.axContext) {
                if let rechecked = await reprobeSpotlightForSubmitIfNeeded(
                    expectedFocus: tx.baselineSpotlightFocus,
                    baselineFocusGeneration: tx.baselineFocusGeneration,
                    transaction: tx,
                    epoch: epoch
                ) {
                    guardInstance = rechecked.guardInstance
                    validation = rechecked.validation
                    observed = rechecked.observed
                }
            }
            if case .mismatch(let reason) = validation {
                let deliveryState: KeyboardDeliveryState = tx.deliveryState
                let skippedCount = pendingCommands.count + 1
                replyState.abortedBatchOnError = true
                replyState.activeKeyboardTransaction = nil
                replyState.spotlightHotReuseState = nil
                let diagnostic = DesktopControlError.keyboardTargetBlocked(
                    deliveryState: deliveryState,
                    reason: reason,
                    detail: "Coupled commit key (\(cmd.keyToken ?? "enter")) aborted because target focus changed after text delivery."
                ).localizedDescription
                replyState.errorDiagnostics.append(diagnostic)
                telemetry.logEvent(
                    "keyboard.target_guard_blocked",
                    fields: KeyboardTargetGuard.telemetryFields(
                        gate: "commit",
                        command: cmd.kind.rawValue,
                        reason: reason,
                        deliveryState: deliveryState,
                        expected: tx.expectedTarget,
                        observed: observed,
                        extra: ["skipped_commands": skippedCount]
                    )
                )
                pendingCommands.removeAll()
                await revokeKeyboardFocus(reason, delivery: deliveryState, epoch: epoch)
                return KeyboardPreflightResult(allowed: false, guardInstance: nil, baselineGeneration: tx.baselineFocusGeneration, expected: tx.expectedTarget)
            }
            return KeyboardPreflightResult(
                allowed: true,
                guardInstance: guardInstance,
                baselineGeneration: tx.baselineFocusGeneration,
                expected: tx.expectedTarget
            )
        }

        // Non-sleep, non-commit actions terminate any prior open `text` commit transaction.
        if cmd.kind != .sleep {
            replyState.activeKeyboardTransaction = nil
        }
        return KeyboardPreflightResult(allowed: true, guardInstance: nil, baselineGeneration: 0, expected: expectedKeyboardTarget)
    }

    // MARK: - Batch Screenshot Selection & Multi-Display Strip Cadence

    internal struct SleepScreenSnapshot {
        let geometry: DisplayGeometry
        let activeAppPID: pid_t?
        let activeWindowID: CGWindowID?
        let windowFrame: CGRect?
        let thumbnail: [UInt8]

        init?(_ frame: CapturedFrame?) {
            guard let frame, !frame.jpegData.isEmpty, !frame.thumbnail.isEmpty,
                  frame.geometry.displayID != kCGNullDirectDisplay,
                  frame.geometry.imageWidth > 0, frame.geometry.imageHeight > 0,
                  !frame.geometry.screenRect.isEmpty,
                  frame.cgImage.height <= frame.geometry.imageHeight else { return nil }
            geometry = frame.geometry
            activeAppPID = frame.activeAppPID
            activeWindowID = frame.activeWindowID
            windowFrame = frame.windowFrame
            thumbnail = frame.thumbnail
        }

        func unchangedMaxBlockMAD(_ other: Self) -> Double? {
            guard geometry.displayID == other.geometry.displayID,
                  geometry.screenRect == other.geometry.screenRect,
                  geometry.backingScaleFactor == other.geometry.backingScaleFactor,
                  geometry.imageWidth == other.geometry.imageWidth,
                  geometry.imageHeight == other.geometry.imageHeight,
                  activeAppPID == other.activeAppPID, activeWindowID == other.activeWindowID,
                  windowFrame == other.windowFrame,
                  thumbnail.count == other.thumbnail.count else { return nil }
            let mad = ScreenCaptureManager.thumbnailMaxBlockMAD(thumbnail, other.thumbnail)
            return mad < 2.0 ? mad : nil
        }

        func matches(_ other: Self) -> Bool {
            unchangedMaxBlockMAD(other) != nil
        }
    }

    internal nonisolated static func isScreenUnchangedAfterSleep(
        previous: CapturedFrame?, current: CapturedFrame?
    ) -> Bool {
        guard let previous = SleepScreenSnapshot(previous), let current = SleepScreenSnapshot(current) else {
            return false
        }
        return previous.matches(current)
    }

    public struct BatchScreenshot: Sendable, Equatable {
        public let stepIndex: Int
        public let rawLine: String
        public let commandKind: SkydiveAppEvent.Command.Kind
        public let jpegData: Data
        public let caption: String?
        public let pruneMarker: String?
        public let screenChanged: Bool
        public let screenshotName: String?
        public let pictureWidth: Int?
        public let pictureHeight: Int?
        public let encodedWidth: Int?
        public let encodedHeight: Int?
        public let capturedAtMonotonic: CFAbsoluteTime?

        public init(
            stepIndex: Int,
            rawLine: String,
            commandKind: SkydiveAppEvent.Command.Kind,
            jpegData: Data,
            caption: String? = nil,
            pruneMarker: String? = nil,
            screenChanged: Bool,
            screenshotName: String? = nil,
            pictureWidth: Int? = nil,
            pictureHeight: Int? = nil,
            encodedWidth: Int? = nil,
            encodedHeight: Int? = nil,
            capturedAtMonotonic: CFAbsoluteTime? = nil
        ) {
            self.stepIndex = stepIndex
            self.rawLine = rawLine
            self.commandKind = commandKind
            self.jpegData = jpegData
            self.caption = caption
            self.pruneMarker = pruneMarker
            self.screenChanged = screenChanged
            self.screenshotName = screenshotName
            self.pictureWidth = pictureWidth
            self.pictureHeight = pictureHeight
            self.encodedWidth = encodedWidth
            self.encodedHeight = encodedHeight
            self.capturedAtMonotonic = capturedAtMonotonic
        }
    }

    /// Returns `true` when `current` is an intermediate step whose post-action screenshot would be
    /// redundant or stale:
    /// 1. `move` immediately followed by `click` or `hold` in the same batch;
    /// 2. any observation-requiring UI action immediately followed by `sleep` (since a fresh
    ///    post-sleep frame will be captured after the wait settles).
    public nonisolated static func shouldSkipIntermediateCapture(
        current: SkydiveAppEvent.Command,
        next: SkydiveAppEvent.Command?
    ) -> Bool {
        guard let next else { return false }
        if current.kind == .move && (next.kind == .click || next.kind == .hold) {
            return true
        }
        if next.kind == .sleep,
           observationRequiringCommands.contains(current.kind),
           current.kind != .sleep && current.kind != .inspect && current.kind != .canvasList {
            return true
        }
        return false
    }

    public nonisolated static func selectBatchScreenshots(
        _ captured: [BatchScreenshot],
        maxCount: Int = maxBatchScreenshots
    ) -> [ScreenImageAttachment] {
        guard !captured.isEmpty else { return [] }
        let lastIndex = captured.count - 1
        var selected: [BatchScreenshot] = []
        selected.reserveCapacity(captured.count)
        for (idx, item) in captured.enumerated() where !item.jpegData.isEmpty {
            if item.screenChanged || item.commandKind == .inspect || idx == lastIndex {
                selected.append(item)
            }
        }
        guard !selected.isEmpty else { return [] }

        let cap = max(1, maxCount)
        if selected.count > cap {
            if cap == 1 {
                selected = [selected[selected.count - 1]]
            } else {
                var sampled: [BatchScreenshot] = []
                sampled.reserveCapacity(cap)
                var lastPicked = -1
                for slot in 0..<cap {
                    var idx = Int((Double(slot) * Double(selected.count - 1) / Double(cap - 1)).rounded())
                    if slot == cap - 1 {
                        idx = selected.count - 1
                    } else if idx <= lastPicked {
                        idx = min(selected.count - 1, lastPicked + 1)
                    }
                    sampled.append(selected[idx])
                    lastPicked = idx
                }
                selected = sampled
            }
        }

        if selected.count == 1 {
            let only = selected[0]
            return [ScreenImageAttachment(jpegData: only.jpegData, caption: only.caption, pruneMarker: only.pruneMarker)]
        }

        return selected.enumerated().map { idx, item in
            let isFinal = (idx == selected.count - 1)
            let data = isFinal
                ? item.jpegData
                : downscaleIntermediateBatchJPEG(item.jpegData, maxDimension: 768)
            let stepLabel = "[Step \(item.stepIndex) screenshot after: \(item.rawLine)]"
            let caption: String
            if let existing = item.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                caption = "\(stepLabel) \(existing)"
            } else {
                caption = stepLabel
            }
            return ScreenImageAttachment(jpegData: data, caption: caption, pruneMarker: item.pruneMarker)
        }
    }

    private nonisolated static func downscaleIntermediateBatchJPEG(_ data: Data, maxDimension: Int) -> Data {
        guard data.count > 24_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return data
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return data
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else {
            return data
        }
        CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.60] as CFDictionary)
        guard CGImageDestinationFinalize(dest), out.length > 0, out.length < data.count else {
            return data
        }
        return out as Data
    }

    /// Periodic refresh cadence (in completed model turns) for re-attaching the multi-display
    /// thumbnail strip during rapid single-display continuations.
    public nonisolated static let continuationMultiDisplayStripRefreshInterval: Int = 6

    /// Determines whether a continuation turn should compose the bottom multi-display thumbnail strip.
    /// Returns `true` during display switches, peeking, pending display notices, or periodic refresh
    /// turns; returns `false` on ordinary rapid single-display continuations to save vision tokens.
    public nonisolated static func shouldIncludeMultiDisplayStripOnContinuation(
        completedModelTurns: Int,
        isPeekingDisplay: Bool,
        holdingDisplaySwitchFrames: Bool,
        hasPendingDisplayNotice: Bool,
        refreshInterval: Int = DesktopSession.continuationMultiDisplayStripRefreshInterval
    ) -> Bool {
        if isPeekingDisplay || holdingDisplaySwitchFrames || hasPendingDisplayNotice {
            return true
        }
        guard refreshInterval > 0 else { return false }
        return completedModelTurns > 0 && (completedModelTurns % refreshInterval == 0)
    }

    // MARK: - Testing Hooks

    @discardableResult
    internal func captureLatestFrameForTesting(
        forceFresh: Bool = true,
        includeMultiDisplayStrip: Bool = true
    ) async -> CapturedFrame? {
        await captureLatestFrame(
            forceFresh: forceFresh,
            includeMultiDisplayStrip: includeMultiDisplayStrip
        )
    }

    /// Injects or clears the latest captured frame (and its backdrop image) for deterministic unit tests.
    public func setLatestFrameForTesting(_ frame: CapturedFrame?) {
        setLatestFrame(frame)
    }

    // MARK: - Live Stream Display Targeting

    internal func currentTargetDisplayIDForStream() -> CGDirectDisplayID? {
        if state.singleDisplayMode, let selected = state.selectedDisplayID, selected != 0 {
            return selected
        }
        let fence = multiDisplayCoordinator.snapshot()
        if fence.holdingDisplaySwitchFrames, let pending = fence.pendingDisplayID, pending != 0 {
            return pending
        }
        if let lastID = lastCapturedGeometry?.displayID, lastID != 0 {
            return lastID
        }
        return fence.activeDisplayID != 0 ? fence.activeDisplayID : nil
    }

    internal func currentWatchdogThumbnailReading() -> RapidPressBurstWatchdog.ThumbnailReading? {
        if let injected = env.streamThumbnail {
            guard let thumb = injected() else { return nil }
            return RapidPressBurstWatchdog.ThumbnailReading(thumbnail: thumb, sequence: nil)
        }
        let hasMockOverrides = env.captureFrame != nil
            || env.captureFrameWithWidth != nil
            || env.postActionSleep != nil
            || env.pressKeysAction != nil
        guard !hasMockOverrides else { return nil }
        guard let sample = ScreenCaptureManager.shared.latestStreamThumbnailSample(
            for: currentTargetDisplayIDForStream()
        ) else {
            return nil
        }
        return RapidPressBurstWatchdog.ThumbnailReading(
            thumbnail: sample.thumbnail,
            sequence: sample.sequence,
            timestamp: sample.timestamp
        )
    }

    // MARK: - Frame Capture & Atomic Display-Switch Synchronization (#35)

    internal func captureLatestFrame(
        forceFresh: Bool,
        includeMultiDisplayStrip: Bool = true
    ) async -> CapturedFrame? {
        guard !Task.isCancelled, !isScreenLockedNow() else {
            return nil
        }
        // Snapshot generation AFTER `isScreenLockedNow()` so missed-unlock self-heal
        // never self-invalidates this fresh post-unlock capture.
        let captureInvalidationGeneration = frameInvalidationGeneration
        if faceAnchorTracker.isTrackingActive {
            flushFaceTrackingCanonicalOffsets()
        }
        multiDisplayCoordinator.singleDisplayLocked = state.singleDisplayMode
        multiDisplayCoordinator.lockedDisplayID = state.selectedDisplayID
        multiDisplayCoordinator.followsDisplays = state.followsDisplays

        let hasTestCaptureOverride = (env.captureFrame != nil || env.captureFrameWithWidth != nil)
        let onlineDisplays: [DisplayDescriptor]
        if let customProvider = onlineDisplaysProvider {
            onlineDisplays = customProvider()
        } else if hasTestCaptureOverride {
            // Preserve synthetic test frames' exact JPEG bytes regardless of the host Mac's physical displays.
            onlineDisplays = []
        } else {
            onlineDisplays = DisplayDescriptor.currentOnlineDisplays()
        }

        var topologyChangedOrRecovered = false
        if !onlineDisplays.isEmpty {
            let currentTopology = onlineDisplays.map {
                DisplayTopologyEntry(displayID: $0.displayID, bounds: $0.bounds)
            }
            var topologyChanged = false
            if let previousTopology = lastObservedDisplayTopology, previousTopology != currentTopology {
                topologyChanged = true
            }
            lastObservedDisplayTopology = currentTopology

            let outcome = multiDisplayCoordinator.reconcileOnlineDisplays(
                onlineDisplays,
                hasHeldInputs: hasAnyHeldInputs()
            )
            if topologyChanged || outcome.didRecover {
                topologyChangedOrRecovered = true
                thumbnailSource.invalidateAll()
            }
            if outcome.shouldReleaseHeldInputs {
                _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
            }
            if let notice = outcome.notice, !notice.isEmpty {
                pendingDisplayNotices.append(notice)
            }
        }

        // Check physical cursor display crossing BEFORE snapshotting the fence and capturing `rawFrame`
        // so the capture immediately targets the newly entered display instead of returning a stale frame.
        let physicalCursorDisplayID: CGDirectDisplayID? = {
            if let provider = physicalCursorDisplayProvider {
                return provider()
            }
            if !hasTestCaptureOverride {
                return ScreenCaptureManager.shared.activeDisplayBounds().displayID
            }
            return nil
        }()
        var physicalCursorCrossed = false
        if let physicalDisplayID = physicalCursorDisplayID, physicalDisplayID != 0 {
            if let crossing = multiDisplayCoordinator.handlePhysicalCursorCrossedDisplay(
                to: physicalDisplayID,
                hasHeldInputs: hasAnyHeldInputs()
            ) {
                physicalCursorCrossed = true
                if crossing.shouldReleaseHeldInputs {
                    _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                }
                if let notice = crossing.notice, !notice.isEmpty {
                    pendingDisplayNotices.append(notice)
                }
            }
        }

        let fenceBefore = multiDisplayCoordinator.snapshot()
        let targetDisplayID: CGDirectDisplayID? = {
            if state.singleDisplayMode {
                return state.selectedDisplayID ?? fenceBefore.activeDisplayID
            }
            if fenceBefore.holdingDisplaySwitchFrames {
                return fenceBefore.pendingDisplayID ?? fenceBefore.activeDisplayID
            }
            if fenceBefore.isPeekingDisplay {
                return fenceBefore.activeDisplayID
            }
            return nil
        }()

        let forceStripBeforeCapture = topologyChangedOrRecovered
            || physicalCursorCrossed
            || fenceBefore.isPeekingDisplay
            || fenceBefore.holdingDisplaySwitchFrames
            || !pendingDisplayNotices.isEmpty
        let willComposeMultiDisplayStrip = onlineDisplays.count > 1
            && !state.singleDisplayMode
            && (includeMultiDisplayStrip || forceStripBeforeCapture)

        let captureWidth = config.captureMaxWidth
        // Snapshot capture start time BEFORE invoking capture so any physical user input arriving
        // mid-capture strictly invalidates the frame against `pictureRequiredAfter`.
        let captureStartedMonotonic = monotonicNowProvider()
        let rawFrame: CapturedFrame?
        if let override = env.captureFrame {
            rawFrame = await override(forceFresh)
        } else if let overrideW = env.captureFrameWithWidth {
            rawFrame = await overrideW(forceFresh, captureWidth)
        } else {
            rawFrame = try? await ScreenCaptureManager.shared.captureFrame(
                fresh: forceFresh,
                maxWidth: captureWidth,
                targetDisplayID: targetDisplayID,
                encodeJPEG: !willComposeMultiDisplayStrip
            )
        }

        // Reject stale/cancelled/pre-lock captures before mutating `latestFrame`, geometry, or layout.
        guard !Task.isCancelled,
              !isScreenLockedNow(),
              frameInvalidationGeneration == captureInvalidationGeneration else {
            return nil
        }

        guard let rawFrame else {
            lastMultiDisplayLayout = nil
            setLatestFrame(nil)
            return nil
        }

        let effectiveCapturedAtMonotonic = min(rawFrame.capturedAtMonotonic, captureStartedMonotonic)
        let frame: CapturedFrame = (effectiveCapturedAtMonotonic < rawFrame.capturedAtMonotonic)
            ? CapturedFrame(
                cgImage: rawFrame.cgImage,
                jpegData: rawFrame.jpegData,
                geometry: rawFrame.geometry,
                thumbnail: rawFrame.thumbnail,
                capturedAt: rawFrame.capturedAt,
                capturedAtMonotonic: effectiveCapturedAtMonotonic,
                frameGeneration: rawFrame.frameGeneration,
                activeWindowID: rawFrame.activeWindowID,
                activeAppPID: rawFrame.activeAppPID,
                windowFrame: rawFrame.windowFrame,
                backdropCGImage: rawFrame.backdropCGImage
            )
            : rawFrame

        let capturedDisplayID = frame.geometry.displayID
        let switchedCapturedDisplay = capturedDisplayID != 0 && (
            (lastCapturedGeometry != nil && lastCapturedGeometry?.displayID != capturedDisplayID)
                || (drawingOverlay.activeDisplayID != 0 && drawingOverlay.activeDisplayID != capturedDisplayID)
        )
        if capturedDisplayID != 0 {
            _ = multiDisplayCoordinator.acceptFrame(displayID: capturedDisplayID)
        }

        // Compose multi-display thumbnail strip only when >= 2 online displays, not locked to a single display,
        // and strip inclusion is requested or triggered by a display transition / peek / notice.
        let fenceAfter = multiDisplayCoordinator.snapshot()
        let shouldComposeStrip = onlineDisplays.count > 1
            && !state.singleDisplayMode
            && (includeMultiDisplayStrip || forceStripBeforeCapture || fenceAfter.isPeekingDisplay || switchedCapturedDisplay)
        if shouldComposeStrip {
            let layout = MultiDisplayLayout.compute(
                displays: onlineDisplays,
                focusedDisplayID: capturedDisplayID != 0 ? capturedDisplayID : fenceAfter.activeDisplayID,
                cursorDisplayID: fenceAfter.cursorDisplayID,
                mainImageWidth: frame.geometry.imageWidth,
                mainImageHeight: frame.geometry.imageHeight,
                singleDisplayLocked: state.singleDisplayMode
            )

            var thumbs = thumbnailSource.cachedThumbnails(for: onlineDisplays.map(\.displayID))
            if capturedDisplayID != 0 {
                thumbs[capturedDisplayID] = frame.cgImage
            }

            let source = thumbnailSource
            let displaysToRefresh = onlineDisplays
            let excludeID = capturedDisplayID != 0 ? capturedDisplayID : fenceAfter.activeDisplayID
            Task.detached(priority: .utility) {
                await source.refreshIfNeeded(displays: displaysToRefresh, excluding: excludeID)
            }

            if let composed = MultiDisplayComposition.compose(
                mainImage: frame.cgImage,
                layout: layout,
                thumbnails: thumbs
            ) {
                lastMultiDisplayLayout = layout
                let primaryBackdrop = frame.backdropCGImage ?? frame.cgImage
                let compositeFrame = CapturedFrame(
                    cgImage: composed.cgImage,
                    jpegData: composed.jpegData,
                    geometry: frame.geometry,
                    thumbnail: frame.thumbnail,
                    capturedAt: frame.capturedAt,
                    capturedAtMonotonic: frame.capturedAtMonotonic,
                    frameGeneration: fenceAfter.displayGeneration,
                    activeWindowID: frame.activeWindowID,
                    activeAppPID: frame.activeAppPID,
                    windowFrame: frame.windowFrame,
                    backdropCGImage: primaryBackdrop
                )
                return finalizeCapturedFrame(
                    compositeFrame,
                    backdropImage: primaryBackdrop,
                    capturedDisplayID: capturedDisplayID,
                    fenceAfter: fenceAfter
                )
            }
        }
        lastMultiDisplayLayout = nil

        // If raw JPEG encoding was skipped in anticipation of composition that failed, encode once as fallback.
        if frame.jpegData.isEmpty {
            do {
                let fallbackJPEG = try ScreenCaptureManager.shared.encodeJPEG(
                    frame.cgImage,
                    quality: CaptureQualityMode.standard.jpegQuality
                )
                let encodedFrame = CapturedFrame(
                    cgImage: frame.cgImage,
                    jpegData: fallbackJPEG,
                    geometry: frame.geometry,
                    thumbnail: frame.thumbnail,
                    capturedAt: frame.capturedAt,
                    capturedAtMonotonic: frame.capturedAtMonotonic,
                    frameGeneration: frame.frameGeneration,
                    activeWindowID: frame.activeWindowID,
                    activeAppPID: frame.activeAppPID,
                    windowFrame: frame.windowFrame,
                    backdropCGImage: frame.backdropCGImage
                )
                return finalizeCapturedFrame(
                    encodedFrame,
                    backdropImage: frame.backdropCGImage ?? frame.cgImage,
                    capturedDisplayID: capturedDisplayID,
                    fenceAfter: fenceAfter
                )
            } catch {
                telemetry.logError(error.localizedDescription, context: "DesktopSession.captureLatestFrame.fallbackJPEG")
                setLatestFrame(nil)
                return nil
            }
        }

        return finalizeCapturedFrame(
            frame,
            backdropImage: frame.backdropCGImage ?? frame.cgImage,
            capturedDisplayID: capturedDisplayID,
            fenceAfter: fenceAfter
        )
    }

    /// Enforces the atomic Issue #35 state transition order for every finalized frame:
    /// 1. `setLatestFrame(finalFrame, backdropImage: backdropImage)` (preserving uncomposed primary backdrop #27)
    /// 2. `updateCoordinateSpace(from: finalFrame)` (updating `commandExecutor.coordinateSpace`, parser bounds,
    ///    `drawingOverlay.pictureSize`, and `inkLayer.pictureSize`)
    /// 3. `drawingOverlay.setActiveDisplay` + `inkLayer.setActiveDisplay` + `syncDrawingOverlayToAppState()`
    ///    when the active display changed — guaranteeing the very first overlay projection after a display
    ///    switch uses the new display's geometry and backdrop contrast rather than the previous display's.
    /// 4. `state.activeCapturedDisplayID = capturedDisplayID` last so synchronous `@Published` observers
    ///    never observe the new display ID while `AppState` shapes/labels still belong to the old display.
    private func finalizeCapturedFrame(
        _ finalFrame: CapturedFrame,
        backdropImage: CGImage?,
        capturedDisplayID: CGDirectDisplayID,
        fenceAfter: DisplayFrameFence
    ) -> CapturedFrame {
        setLatestFrame(finalFrame, backdropImage: backdropImage)
        updateCoordinateSpace(from: finalFrame)
        faceAnchorTracker.updateDisplayGeometry(finalFrame.geometry)

        if capturedDisplayID != 0 {
            state.isPeekingDisplay = fenceAfter.isPeekingDisplay

            let displayChanged = (drawingOverlay.activeDisplayID != capturedDisplayID)
                || (inkLayer.activeDisplayID != capturedDisplayID)
                || (canvasWindows.activeDisplayID != capturedDisplayID)
                || (state.activeCapturedDisplayID != capturedDisplayID)
            drawingOverlay.setActiveDisplay(capturedDisplayID)
            inkLayer.setActiveDisplay(capturedDisplayID)
            canvasWindows.setActiveDisplay(capturedDisplayID)
            if displayChanged {
                if (warmedSpeechStartFrame != nil && warmedSpeechStartFrame?.displayID != capturedDisplayID)
                    || (inFlightVisualWarmupFrame != nil && inFlightVisualWarmupFrame?.displayID != capturedDisplayID) {
                    clearWarmedSpeechStartFrame()
                }
                // Reconcile AppState arrays BEFORE publishing `activeCapturedDisplayID` so synchronous
                // `$activeCapturedDisplayID` observers see fresh geometry/contrast/overlays for the new
                // display, while deferring `overlayDidChange` and `syncFaceTrackingAnchors()` until
                // `activeCapturedDisplayID` is committed so `visibleDesktop*` and `FaceAnchorTracker`
                // read the new display's anchors in the new display's coordinate space.
                state.withOverlayUpdates {
                    reconcileDrawingOverlayProjectionIntoAppState()
                    state.activeCapturedDisplayID = capturedDisplayID
                }
                syncFaceTrackingAnchors()
            }
        }

        return finalFrame
    }

    // MARK: - Multi-Display Command Fence & Peek/Commit Routing

    internal func validateAndRouteMultiDisplayCommand(
        _ command: SkydiveAppEvent.Command
    ) async throws -> MultiDisplayCommandRoute {
        let fenceBeforeAutoCapture = multiDisplayCoordinator.snapshot()
        if (command.kind == .move || command.kind == .click),
           lastCapturedGeometry == nil,
           !fenceBeforeAutoCapture.holdingDisplaySwitchFrames,
           let frame = await captureLatestFrame(forceFresh: false) {
            updateCoordinateSpace(from: frame)
        }

        // Validate frame generation & display-switch fence before pointer/display-targeted commands.
        let pointerDisplayCommands: Set<SkydiveAppEvent.Command.Kind> = [.move, .click, .hold, .scroll, .confirm]
        if pointerDisplayCommands.contains(command.kind) {
            let fence = multiDisplayCoordinator.snapshot()
            let isMultiDisplay = (lastMultiDisplayLayout?.isMultiDisplay == true)
            if isMultiDisplay || fence.holdingDisplaySwitchFrames {
                let hasCurrentPicture = (latestFrame != nil || lastCapturedGeometry != nil)
                let frameGen: UInt64? = latestFrame.flatMap { $0.frameGeneration != 0 ? $0.frameGeneration : nil }
                do {
                    try multiDisplayCoordinator.validateCommand(
                        frameGeneration: frameGen,
                        hasCurrentPicture: hasCurrentPicture
                    )
                } catch let err as StaleDisplayInputError {
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        // Guard relative moves against peeking and out-of-display destinations.
        var effectiveCommand = command
        if effectiveCommand.kind == .move,
           let pt = effectiveCommand.point,
           pt.relativeX || pt.relativeY {
            if multiDisplayCoordinator.snapshot().isPeekingDisplay {
                throw mapStaleDisplayInputError(.pointerOutsideActiveDisplay)
            }
            let onlineDisplayBounds: [CGRect] = {
                if let layout = lastMultiDisplayLayout, layout.isMultiDisplay, !layout.thumbnails.isEmpty {
                    return layout.thumbnails.map(\.desktopBounds)
                }
                if let customProvider = onlineDisplaysProvider {
                    let bounds = customProvider().map(\.bounds)
                    if !bounds.isEmpty { return bounds }
                }
                if !(env.captureFrame != nil || env.captureFrameWithWidth != nil) {
                    let bounds = DisplayDescriptor.currentOnlineDisplays().map(\.bounds)
                    if !bounds.isEmpty { return bounds }
                }
                return []
            }()
            if !onlineDisplayBounds.isEmpty {
                let space = lastCapturedGeometry.map(DisplayCoordinateSpace.init(geometry:)) ?? commandExecutor.coordinateSpace
                let activeBounds = space.screenBounds.standardized
                let currentCursor: CGPoint = {
                    if commandExecutor.settings.postEvents,
                       env.moveAction == nil,
                       env.moveActionWithSpeed == nil {
                        return liveCursorProvider?() ?? VirtualInput.currentCursor()
                    }
                    return lastPointerScreenPoint ?? commandExecutor.state.cursorPosition
                }()
                let spec = pt.toCoordinateSpec()
                let rawX: Double
                switch spec.x {
                case .pixel(let px):
                    rawX = Double(activeBounds.origin.x) + px * space.scaleX
                case .normalized(let nx):
                    rawX = Double(activeBounds.origin.x) + nx * Double(activeBounds.width)
                case .relative(let dx):
                    rawX = Double(currentCursor.x) + dx * space.scaleX
                }
                let rawY: Double
                switch spec.y {
                case .pixel(let py):
                    rawY = Double(activeBounds.origin.y) + py * space.scaleY
                case .normalized(let ny):
                    rawY = Double(activeBounds.origin.y) + ny * Double(activeBounds.height)
                case .relative(let dy):
                    rawY = Double(currentCursor.y) + dy * space.scaleY
                }
                let targetPoint = CGPoint(x: rawX, y: rawY)
                do {
                    try multiDisplayCoordinator.validateRelativeMove(
                        currentCursorPoint: currentCursor,
                        activeDisplayBounds: activeBounds,
                        targetPoint: targetPoint,
                        onlineDisplayBounds: onlineDisplayBounds
                    )
                } catch let err as StaleDisplayInputError {
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        // Multi-display Peek / Commit pointer routing (thumbnail strip vs focused main view).
        if let layout = lastMultiDisplayLayout, layout.isMultiDisplay {
            let hasHeld = hasAnyHeldInputs()
            if effectiveCommand.kind == .move,
               let pt = effectiveCommand.point,
               let compositePoint = resolveCompositePicturePoint(pt, layout: layout) {
                let hit = layout.hitTest(compositePoint: compositePoint)
                let decision = multiDisplayCoordinator.routeMove(
                    compositePoint: compositePoint,
                    hitRegion: hit,
                    hasHeldInputs: hasHeld
                )
                switch decision {
                case .moveThumbnailPointer(let displayID, _):
                    state.isPeekingDisplay = multiDisplayCoordinator.snapshot().isPeekingDisplay
                    return .handled(
                        DesktopInput.CompletedCommand(
                            command: effectiveCommand,
                            summary: "Hovered display \(displayID) thumbnail without moving real cursor.",
                            telemetryNote: "thumbnail_pointer"
                        )
                    )
                case .moveRealCursor(_, let localPoint, let committedSwitch, let releaseHeld, let notice):
                    if releaseHeld {
                        _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                    }
                    if let notice, !notice.isEmpty {
                        pendingDisplayNotices.append(notice)
                    }
                    if committedSwitch {
                        state.isPeekingDisplay = false
                    }
                    effectiveCommand = effectiveCommand.withPoint(
                        SkydiveAppEvent.Point(
                            x: Double(localPoint.x),
                            y: Double(localPoint.y),
                            relativeX: false,
                            relativeY: false
                        )
                    )
                case .reject(let err):
                    throw mapStaleDisplayInputError(err)
                }
            } else if effectiveCommand.kind == .click {
                let clickDecision = multiDisplayCoordinator.routeClick(hasHeldInputs: hasHeld)
                switch clickDecision {
                case .peekDisplay(let targetDisplayID, _, let releaseHeld, let notice):
                    if releaseHeld {
                        _ = try? await commandExecutor.execute(SkydiveAppEvent.Command(kind: .release))
                    }
                    if let notice, !notice.isEmpty {
                        pendingDisplayNotices.append(notice)
                    }
                    state.isPeekingDisplay = true
                    return .handled(
                        DesktopInput.CompletedCommand(
                            command: effectiveCommand,
                            summary: notice ?? "Peeking display \(targetDisplayID) without moving the real cursor.",
                            telemetryNote: "thumbnail_peek"
                        )
                    )
                case .clickRealCursor:
                    break
                case .reject(let err):
                    throw mapStaleDisplayInputError(err)
                }
            }
        }

        return .proceed(effectiveCommand)
    }

    // MARK: - Coordinate Space, Geometry Sync & Display Helpers

    internal func mapStaleDisplayInputError(_ error: StaleDisplayInputError) -> DesktopControlError {
        switch error {
        case .noCurrentDisplayPicture:
            return .invalidCommandArgument(error.errorDescription)
        case .pointerChangedDisplays:
            return .pointerChangedDisplays
        case .pointerOutsideActiveDisplay:
            return .pointerOutsideActiveDisplay
        case .moveOutsideAnyDisplay:
            return .mouseMoveMustEndWithinDisplay
        case .selectedDisplayUnavailable:
            return .selectedDisplayUnavailable
        }
    }

    internal func hasAnyHeldInputs() -> Bool {
        let s = commandExecutor.state
        return !s.heldModifierNames.isEmpty
            || !s.heldRegularKeyNames.isEmpty
            || !s.heldMouseButtonNames.isEmpty
    }

    internal func resolveCompositePicturePoint(
        _ point: SkydiveAppEvent.Point,
        layout: MultiDisplayLayout
    ) -> CGPoint? {
        guard !point.relativeX && !point.relativeY else { return nil }
        let x: Double
        if point.x >= 0.0 && point.x <= 1.0 && layout.compositeWidth > 1 && point.x != floor(point.x) {
            x = point.x * Double(layout.compositeWidth)
        } else {
            x = point.x
        }
        let y: Double
        if point.y >= 0.0 && point.y <= 1.0 && layout.compositeHeight > 1 && point.y != floor(point.y) {
            y = point.y * Double(layout.compositeHeight)
        } else {
            y = point.y
        }
        return CGPoint(x: x, y: y)
    }

    internal func consumeDisplayChangeNotice() -> String? {
        var notices = pendingDisplayNotices
        pendingDisplayNotices.removeAll()
        if let recovery = multiDisplayCoordinator.consumePendingRecoveryNotice(), !recovery.isEmpty {
            notices.append(recovery)
        }
        guard !notices.isEmpty else { return nil }
        return notices.joined(separator: " ")
    }

    internal func peekDisplayChangeNotice() -> (notice: String?, pendingCount: Int, includedRecovery: Bool) {
        var notices = pendingDisplayNotices
        let pendingCount = notices.count
        var includedRecovery = false
        if let recovery = multiDisplayCoordinator.peekPendingRecoveryNotice(), !recovery.isEmpty {
            notices.append(recovery)
            includedRecovery = true
        }
        guard !notices.isEmpty else { return (nil, 0, false) }
        return (notices.joined(separator: " "), pendingCount, includedRecovery)
    }

    internal func consumePeekedDisplayChangeNotice(pendingCount: Int, includedRecovery: Bool) {
        if pendingCount > 0 {
            pendingDisplayNotices.removeFirst(min(pendingCount, pendingDisplayNotices.count))
        }
        if includedRecovery {
            _ = multiDisplayCoordinator.consumePendingRecoveryNotice()
        }
    }

    internal func setLatestFrame(_ frame: CapturedFrame?, backdropImage: CGImage? = nil) {
        latestFrame = frame
        latestBackdropImage = backdropImage ?? frame?.backdropCGImage ?? frame?.cgImage
        lastCapturedGeometry = frame?.geometry
        lastFullScreenGeometry = frame?.geometry
    }

    internal func updateCoordinateSpace(from frame: CapturedFrame) {
        let g = frame.geometry
        let space = DisplayCoordinateSpace(geometry: g)
        let pictureSize = CGSize(width: space.frameWidth, height: space.frameHeight)
        commandExecutor.updateCoordinateSpace(space)
        let parserW = Double(lastMultiDisplayLayout?.compositeWidth ?? Int(space.frameWidth))
        let parserH = Double(lastMultiDisplayLayout?.compositeHeight ?? Int(space.frameHeight))
        replyState.parser.pictureBounds = DesktopCommandSyntax.PictureBounds(
            width: parserW,
            height: parserH
        )
        drawingOverlay.pictureSize = pictureSize
        inkLayer.pictureSize = pictureSize
        canvasWindows.pictureSize = pictureSize
    }

    internal func syncTransportPictureGeometryIfNeeded(from frame: CapturedFrame) async {
        let g = frame.geometry
        let w = max(1, g.imageWidth)
        let h = max(1, g.imageHeight)
        let ppp = (g.screenWidth / Double(w) * 100.0).rounded() / 100.0
        if lastSyncedPictureWidth == w,
           lastSyncedPictureHeight == h,
           let prevPPP = lastSyncedPointsPerPixel,
           abs(prevPPP - ppp) < 0.01 {
            return
        }
        lastSyncedPictureWidth = w
        lastSyncedPictureHeight = h
        lastSyncedPointsPerPixel = ppp

        if let syncedChars = await realtime.syncPictureGeometry(
            pictureWidth: w,
            pictureHeight: h,
            displayPointsPerPixel: ppp,
            cursorSpeedPreset: state.cursorSpeedPreset
        ) {
            lastSyncedSystemPromptChars = syncedChars
        }
    }

    internal func picturePointToScreen(_ point: CGPoint, in space: DisplayCoordinateSpace) -> CGPoint {
        CoordinateResolver.resolve(
            CoordinateSpec(x: .pixel(Double(point.x)), y: .pixel(Double(point.y))),
            in: space
        )
    }

    internal nonisolated static func isPointerMarkerCommand(_ cmd: SkydiveAppEvent.Command) -> Bool {
        switch cmd.kind {
        case .move, .click:
            return true
        case .hold:
            return cmd.button != nil
        default:
            return false
        }
    }

    internal nonisolated static func isPointWithinDisplayBounds(
        _ point: CGPoint,
        geometry: DisplayGeometry
    ) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        let bounds = geometry.screenRect.standardized
        guard !bounds.isEmpty, geometry.imageWidth > 0, geometry.imageHeight > 0 else { return false }
        return bounds.contains(point)
    }

    internal nonisolated static func formatLastPointerHint(
        action: SkydiveAppEvent.Command.Kind,
        screenPoint: CGPoint,
        geometry: DisplayGeometry
    ) -> String? {
        guard isPointWithinDisplayBounds(screenPoint, geometry: geometry) else { return nil }
        let imgPt = geometry.toImage(
            screenX: Double(screenPoint.x),
            screenY: Double(screenPoint.y)
        )
        guard imgPt.x.isFinite, imgPt.y.isFinite else { return nil }
        let x = min(max(0, Int(imgPt.x.rounded())), geometry.imageWidth - 1)
        let y = min(max(0, Int(imgPt.y.rounded())), geometry.imageHeight - 1)
        return "\(action.rawValue) at (\(x),\(y)) in picture px"
    }

    /// Captures and records a mid-batch post-action screenshot when multi-frame debug capture
    /// (`batchScreenshotLimit > 1`) is enabled. Returns `nil` if cancelled or epoch advanced.
    internal func captureMidBatchPostStepScreenshotIfNeeded(
        cmd: SkydiveAppEvent.Command,
        rawLine: String,
        epoch: UInt64,
        pointerScreenPoint: CGPoint?
    ) async -> (screenChanged: Bool?, screenshotName: String?)? {
        guard batchScreenshotLimit > 1, !replyState.requiresFreshObservation else {
            return (nil, nil)
        }
        let nextPendingCommand = pendingCommands.first?.command
        let skipIntermediateCapture = Self.shouldSkipIntermediateCapture(current: cmd, next: nextPendingCommand)
        let isBatchEndWait = (cmd.kind == .sleep) && nextPendingCommand == nil
        let shouldCapturePostFrame =
            isBatchEndWait ||
            (Self.observationRequiringCommands.contains(cmd.kind)
                && cmd.kind != .sleep && cmd.kind != .inspect && cmd.kind != .canvasList
                && !skipIntermediateCapture)
        guard shouldCapturePostFrame else {
            return (nil, nil)
        }

        if !isBatchEndWait {
            let settleNs = Self.fastPostActionSettleNs
            if let customSleep = env.postActionSleep {
                await customSleep(settleNs)
            } else {
                _ = await Self.sleepCheckingEpoch(
                    nanoseconds: settleNs,
                    expectedEpoch: epoch,
                    coordinator: epochCoordinator
                )
            }
            guard !Task.isCancelled, epoch == turnEpoch else { return nil }
        }

        let postFrame = await captureLatestFrame(forceFresh: true)
        guard !Task.isCancelled, epoch == turnEpoch else { return nil }
        guard let postFrame else {
            return (nil, nil)
        }

        updateCoordinateSpace(from: postFrame)
        // Local post-action screenshot updates `lastFrameMonotonicSeconds` for diagnostics/attachment,
        // NEVER `modelObservedPictureTime` or `commandExecutor.updatePictureTimestamp`, so a late
        // command from an earlier response generation cannot be unlocked by a frame the model hasn't seen.
        lastFrameMonotonicSeconds = postFrame.capturedAtMonotonic
        let changed: Bool
        if let lumaOverride = env.lumaChanged {
            changed = await lumaOverride()
        } else {
            changed = true
        }
        guard !Task.isCancelled, epoch == turnEpoch else { return nil }

        _ = pointerScreenPoint
        let outboundJPEG = postFrame.jpegData
        let postScreenshotName = telemetry.saveScreenshot(
            outboundJPEG,
            step: stepCount,
            action: cmd.kind.rawValue,
            round: activeTurnRound > 0 ? activeTurnRound : nil
        )?.lastPathComponent
        replyState.batchScreenshots.append(
            BatchScreenshot(
                stepIndex: stepCount,
                rawLine: rawLine,
                commandKind: cmd.kind,
                jpegData: outboundJPEG,
                screenChanged: changed,
                screenshotName: postScreenshotName,
                pictureWidth: postFrame.geometry.imageWidth,
                pictureHeight: postFrame.geometry.imageHeight,
                encodedWidth: postFrame.cgImage.width,
                encodedHeight: postFrame.cgImage.height,
                capturedAtMonotonic: postFrame.capturedAtMonotonic
            )
        )
        replyState.batchScreenshotMetadata.append(
            ReplyTurnState.BatchScreenshotMetadata(
                outboundJPEG: outboundJPEG,
                geometry: postFrame.geometry,
                sleepSnapshot: SleepScreenSnapshot(postFrame)
            )
        )
        return (changed, postScreenshotName)
    }

    internal func currentFrontmostIdentity() -> AppIdentity {
        if let provider = env.frontmostAppProvider {
            return provider()
        }
        if let tuple = env.frontmostApp?() {
            return AppIdentity(name: tuple.name, bundleID: tuple.bundleID, pid: tuple.pid)
        }
        return SecureInputFocus.frontmostExternalApp()
    }
}
