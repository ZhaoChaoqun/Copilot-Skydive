import Foundation
import XCTest
@testable import CopilotSkydive

final class VoiceDiscardTransportTests: XCTestCase {
    private final class Events<Event>: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(Event, String?)] = []
        func append(_ event: Event, _ uid: String?) { lock.withLock { entries.append((event, uid)) } }
        var snapshot: [(Event, String?)] { lock.withLock { entries } }
    }

    // 40 ms of 24 kHz mono PCM16 per frame.
    private let near = Data(repeating: 0x10, count: 1920)
    private let weak = Data(repeating: 0x04, count: 1920)
    private let silence = Data(repeating: 0, count: 1920)

    private func makeClient(fail: String? = nil) async -> AzureTranscriptionClient {
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: .init(vadConfiguration: .init(
                speechStartThreshold: 0.02, silenceDurationMs: 40, minSpeechMs: 80,
                minOnsetFrames: 1, minUtterancePeakRMS: 0.08
            ), idleDormancySeconds: 0),
            outboundSenderOverride: { raw in
                if let fail, raw.contains(fail) { throw AzureTranscriptionError.notConnected }
            }
        )
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        return client
    }

    func testShortBurstBridgesDiscardAndOnlyLivePartialsCarryRMS() async throws {
        let client = await makeClient()
        let transport = ResponsesVoiceDirectTransport(config: EnvConfig(values: [:]), transcriptionClient: client)
        let events = Events<RealtimeEvent>()
        let drained = expectation(description: "Partial after discard")
        await transport.setContextualEventHandler { event, _, uid in
            events.append(event, uid)
            if case .userTranscript(_, false, _, let itemID) = event, itemID == "idle" { drained.fulfill() }
        }
        await client.appendAudioPCM16(near)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"s"}"#)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":"top"}"#)
        await client.appendAudioPCM16(silence)
        await client.handleServerEventJSON(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"idle","delta":"next"}"#)
        await fulfillment(of: [drained], timeout: 2)

        let result = events.snapshot
        guard result.count == 5, case .speechStarted = result[0].0,
              case .speechDiscarded(let discardReason) = result[3].0,
              case .userTranscript("next", false, nil, _) = result[4].0 else {
            return XCTFail("Unexpected speech lifecycle: \(result)")
        }
        XCTAssertEqual(discardReason, .shortBurst)
        XCTAssertTrue(discardReason.allowsCommitRelease)
        let uid = try XCTUnwrap(result[0].1)
        XCTAssertTrue(result.prefix(4).allSatisfy { $0.1 == uid })
        XCTAssertNil(result[4].1)
        for (event, _) in result[1...2] {
            guard case .userTranscript(_, false, let metrics, _) = event else { return XCTFail("Expected partial") }
            XCTAssertGreaterThan(try XCTUnwrap(metrics).peakRMS, 0.08)
        }
    }

    func testFailedClearAndCommitDiscardExactlyOnceWithoutStoppedOrFinal() async throws {
        for (operation, expectedReason) in [("clear", SpeechDiscardReason.cleared), ("commit", SpeechDiscardReason.commitFailed)] {
            let client = await makeClient(fail: "input_audio_buffer.\(operation)")
            let events = Events<AzureTranscriptionEvent>()
            await client.setContextualEventHandler { events.append($0, $1) }
            await client.appendAudioPCM16(near)
            do {
                if operation == "clear" { try await client.clearAudioBuffer() }
                else { try await client.commitAudioBuffer() }
                XCTFail("Expected \(operation) failure")
            } catch AzureTranscriptionError.notConnected {}
            try await client.flushTurnIfSpeaking()
            await client.disconnect()
            let result = events.snapshot
            XCTAssertEqual(result.map { $0.0 }, [.speechStarted, .speechDiscarded(reason: expectedReason)])
            let uid = try XCTUnwrap(result.first?.1)
            XCTAssertEqual(result.last?.1, uid)
        }
    }

    func testDormantWeakDiscardAndQueuedFailurePreserveNextUtterance() async throws {
        let client = await makeClient(fail: "input_audio_buffer.commit")
        let events = Events<AzureTranscriptionEvent>()
        await client.setContextualEventHandler { events.append($0, $1) }
        await client.handleServerEventJSON(#"{"type":"error","error":{"code":"session_idle_timeout"}}"#)
        for frame in [weak, weak, silence, near, near, silence, near] { await client.appendAudioPCM16(frame) }
        await client.handleServerEventJSON(#"{"type":"session.updated"}"#)
        try await client.flushTurnIfSpeaking()
        let result = events.snapshot
        let started = try result.filter { $0.0 == .speechStarted }.map { try XCTUnwrap($0.1) }
        let discardedEvents: [(SpeechDiscardReason, String)] = try result.compactMap { event, uid in
            guard case .speechDiscarded(let reason) = event else { return nil }
            return (reason, try XCTUnwrap(uid))
        }
        XCTAssertEqual(Set(started).count, 3)
        XCTAssertEqual(discardedEvents.map(\.1), started)
        XCTAssertEqual(discardedEvents.map(\.0), [.farField, .commitFailed, .shortBurst])
    }
}
