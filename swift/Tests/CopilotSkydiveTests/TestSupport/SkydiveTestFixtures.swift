import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Shared Thread-Safe Box

final class SharedLockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    func mutate(_ block: (inout T) -> Void) {
        lock.withLock { block(&_value) }
    }
}

// MARK: - Shared Deterministic RealtimeTransport Mock

actor SharedMockRealtimeTransport: RealtimeTransport {
    struct UserTextRecord: Sendable {
        let text: String
        let hasJPEG: Bool
        let triggerResponse: Bool
    }

    struct ScreenAttachmentRecord: Sendable {
        let caption: String
        let byteCount: Int
    }

    var isConnected = true
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var userTexts: [UserTextRecord] = []
    var screenAttachments: [ScreenAttachmentRecord] = []
    var createResponseCount = 0
    var cancelResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func emit(_ event: RealtimeEvent) {
        eventHandler?(event)
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(UserTextRecord(text: text, hasJPEG: attachedJPEG != nil, triggerResponse: triggerResponse))
        if triggerResponse {
            createResponseCount += 1
        }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        screenAttachments.append(ScreenAttachmentRecord(caption: caption, byteCount: jpeg.count))
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async { cancelResponseCount += 1 }
}

// MARK: - Shared Synthetic Frame Builder

func makeSharedSyntheticFrame(
    screenRect: CGRect = CGRect(x: 0, y: 0, width: 2048, height: 1152),
    imageWidth: Int = 1280,
    imageHeight: Int = 720,
    fillLuma: UInt8 = 36,
    frameGeneration: UInt64 = 0,
    activeAppPID: pid_t? = nil,
    activeWindowID: CGWindowID? = nil,
    windowFrame: CGRect? = nil,
    backingScaleFactor: Double = 2.0
) -> CapturedFrame {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: imageWidth,
        height: imageHeight,
        bitsPerComponent: 8,
        bytesPerRow: imageWidth * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let c = CGFloat(fillLuma) / 255.0
    ctx.setFillColor(CGColor(red: c, green: c, blue: c, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
    let img = ctx.makeImage()!
    let geo = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: screenRect.minX,
        originY: screenRect.minY,
        screenWidth: screenRect.width,
        screenHeight: screenRect.height,
        imageWidth: imageWidth,
        imageHeight: imageHeight,
        backingScaleFactor: backingScaleFactor
    )
    return CapturedFrame(
        cgImage: img,
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9]),
        geometry: geo,
        thumbnail: [UInt8](repeating: fillLuma, count: 64 * 36),
        capturedAt: CFAbsoluteTimeGetCurrent(),
        frameGeneration: frameGeneration,
        activeWindowID: activeWindowID,
        activeAppPID: activeAppPID,
        windowFrame: windowFrame
    )
}

// MARK: - Deterministic Async Condition Waiter

@discardableResult
func waitUntil(
    timeoutSeconds: TimeInterval = 3.0,
    pollIntervalMs: UInt64 = 15,
    condition: () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: pollIntervalMs * 1_000_000)
    }
    return await condition()
}
