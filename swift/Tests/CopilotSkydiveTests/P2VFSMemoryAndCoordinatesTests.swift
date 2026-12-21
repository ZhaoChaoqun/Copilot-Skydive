import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class P2VFSMemoryAndCoordinatesTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-p2-vfs-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - VFS Basic Read / Write / Metadata

    func testVFSReadWriteAndAtomicPersistence() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)

        // Fresh virtual files default to empty string.
        let initialNotes = await store.read(.notes)
        let initialMemory = await store.read(.memory)
        let initialPrefs = await store.read(.preferences)
        XCTAssertEqual(initialNotes, "")
        XCTAssertEqual(initialMemory, "")
        XCTAssertEqual(initialPrefs, "")

        let initialMeta = await store.listFiles()
        XCTAssertEqual(initialMeta.map(\.file), [.notes, .memory, .preferences])
        XCTAssertTrue(initialMeta.allSatisfy { !$0.exists && $0.sizeBytes == 0 && $0.lineCount == 0 && $0.updatedAt == nil })

        // Atomic write with UTF-8 / CJK content.
        let memoryContent = "# Memory\n- Contact: You Meng (尤梦)\n- Team: Voice Live\n"
        try await store.write(.memory, content: memoryContent)
        let readBack = await store.read(.memory)
        XCTAssertEqual(readBack, memoryContent)

        // Ensure no stray temp files remain after atomic rename.
        let diskEntries = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertEqual(diskEntries, ["memory.md"])

        // Verify metadata reflects byte size, line count, and modification timestamp.
        let meta = await store.listFiles()
        let memMeta = try XCTUnwrap(meta.first(where: { $0.file == .memory }))
        XCTAssertTrue(memMeta.exists)
        XCTAssertEqual(memMeta.sizeBytes, memoryContent.utf8.count)
        XCTAssertEqual(memMeta.lineCount, 3)
        XCTAssertNotNil(memMeta.updatedAt)
    }

    // MARK: - VFS Security Guard (Whitelist & Path Traversal)

    func testVFSPathTraversalAndUnknownFilesRejected() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let disallowedPaths = [
            "../../etc/passwd",
            "../memory.md",
            "/etc/passwd",
            "/tmp/notes.md",
            "./notes.md",
            "sub/notes.md",
            "notes.md/../memory.md",
            "secrets.md",
            "MEMORY.MD",
            "notes.md\0.txt",
            "notes.md\\extra",
            "",
            "   "
        ]

        for badPath in disallowedPaths {
            XCTAssertThrowsError(try VFSVirtualFile.resolve(badPath), "Expected disallowedPath for '\(badPath)'") { error in
                XCTAssertEqual(error as? VFSError, .disallowedPath(badPath))
            }

            do {
                _ = try await store.read(path: badPath)
                XCTFail("read(path:) should reject '\(badPath)'")
            } catch let error as VFSError {
                XCTAssertEqual(error, .disallowedPath(badPath))
            }

            do {
                try await store.write(path: badPath, content: "pwned")
                XCTFail("write(path:) should reject '\(badPath)'")
            } catch let error as VFSError {
                XCTAssertEqual(error, .disallowedPath(badPath))
            }
        }

        // Reject traversal inside patch directives as well.
        let evilPatch = """
        *** Begin Patch
        *** Update File: ../../etc/passwd
        @@
        -root:x:0:0
        +pwned:x:0:0
        *** End Patch
        """
        do {
            _ = try await store.applyPatch(evilPatch)
            XCTFail("applyPatch should reject path traversal")
        } catch let error as VFSError {
            guard case .disallowedPath(let rejected) = error else {
                return XCTFail("Expected disallowedPath, got \(error)")
            }
            XCTAssertTrue(rejected.contains("../../etc/passwd"))
        }
    }

    // MARK: - VFS Patch Application: Add / Update / Delete / Multi-Hunk / Multi-File

    func testVFSPatchAddUpdateAndDeleteFile() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)

        // 1. Add File with full Begin/End wrapper.
        let addPatch = """
        *** Begin Patch
        *** Add File: notes.md
        +# Active Task
        +- Check calendar
        +- Reply to You Meng
        *** End Patch
        """
        let addReport = try await store.applyPatch(addPatch)
        XCTAssertEqual(addReport.modifiedFiles, [.notes])
        XCTAssertEqual(addReport.operationsApplied, 1)
        XCTAssertEqual(addReport.linesAdded, 3)
        let notesAfterAdd = await store.read(.notes)
        XCTAssertEqual(notesAfterAdd, "# Active Task\n- Check calendar\n- Reply to You Meng\n")

        // 2. Update File WITHOUT Begin/End wrapper (tolerated format).
        let bareUpdatePatch = """
        *** Update File: notes.md
        @@
         # Active Task
        -- Check calendar
        +- Check calendar (done)
         - Reply to You Meng
        +- Send summary email
        """
        let updateReport = try await store.applyPatch(bareUpdatePatch)
        XCTAssertEqual(updateReport.modifiedFiles, [.notes])
        XCTAssertEqual(updateReport.hunksApplied, 1)
        XCTAssertEqual(updateReport.linesAdded, 2)
        XCTAssertEqual(updateReport.linesRemoved, 1)
        XCTAssertEqual(updateReport.fuzzyMatches, 0)
        let notesAfterUpdate = await store.read(.notes)
        XCTAssertEqual(notesAfterUpdate, "# Active Task\n- Check calendar (done)\n- Reply to You Meng\n- Send summary email\n")

        // 3. Delete File resets cleanly to empty string.
        let deletePatch = """
        *** Begin Patch
        *** Delete File: notes.md
        *** End Patch
        """
        let deleteReport = try await store.applyPatch(deletePatch)
        XCTAssertEqual(deleteReport.modifiedFiles, [.notes])
        XCTAssertEqual(deleteReport.linesRemoved, 4)
        let notesAfterDelete = await store.read(.notes)
        XCTAssertEqual(notesAfterDelete, "")
        let filesAfterDelete = await store.listFiles()
        let notesMeta = try XCTUnwrap(filesAfterDelete.first(where: { $0.file == .notes }))
        XCTAssertEqual(notesMeta.sizeBytes, 0)
        XCTAssertEqual(notesMeta.lineCount, 0)
    }

    func testVFSMultiHunkAndMultiFilePatch() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: """
        # Long-Term Memory

        ## Contacts
        - You Meng: PM
        - Alice: Design

        ## Workflows
        - Daily standup at 10:00
        - Use Simplified Chinese for summaries
        """)
        try await store.write(.preferences, content: """
        # Preferences
        - Language: English
        - Confirm before sending emails: yes
        """)

        let multiPatch = """
        *** Begin Patch
        *** Update File: memory.md
        @@ ## Contacts
         ## Contacts
        -- You Meng: PM
        +- You Meng: Principal PM (Teams alias: youmeng)
         - Alice: Design
        @@ -7,3 +7,4 @@
         ## Workflows
        -- Daily standup at 10:00
        +- Daily standup at 09:30
         - Use Simplified Chinese for summaries
        +- Pin schedules with show_card
        *** Update File: preferences.md
        @@
         # Preferences
        -- Language: English
        +- Language: Simplified Chinese
         - Confirm before sending emails: yes
        *** Add File: notes.md
        +# Scratchpad
        +- Updated contacts and preferences
        *** End Patch
        """

        let report = try await store.applyPatch(multiPatch)
        XCTAssertEqual(report.modifiedFiles, [.memory, .preferences, .notes])
        XCTAssertEqual(report.operationsApplied, 3)
        XCTAssertEqual(report.hunksApplied, 3)
        XCTAssertEqual(report.fuzzyMatches, 0)

        let memoryText = await store.read(.memory)
        XCTAssertTrue(memoryText.contains("- You Meng: Principal PM (Teams alias: youmeng)"))
        XCTAssertTrue(memoryText.contains("- Daily standup at 09:30"))
        XCTAssertTrue(memoryText.contains("- Pin schedules with show_card"))
        XCTAssertFalse(memoryText.contains("Daily standup at 10:00"))

        let prefsText = await store.read(.preferences)
        XCTAssertTrue(prefsText.contains("- Language: Simplified Chinese"))
        XCTAssertFalse(prefsText.contains("- Language: English"))

        let notesText = await store.read(.notes)
        XCTAssertEqual(notesText, "# Scratchpad\n- Updated contacts and preferences\n")
    }

    func testVFSFuzzyWhitespaceFallbackMatch() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "# Memory\n  - Contact:   You Meng  \n  - Role: PM\n")

        // Context and removed lines have shifted leading/trailing/internal whitespace.
        let fuzzyPatch = """
        *** Begin Patch
        *** Update File: memory.md
        @@
         - Contact: You Meng
        -- Role: PM
        +  - Role: Lead PM
        *** End Patch
        """

        let report = try await store.applyPatch(fuzzyPatch)
        XCTAssertEqual(report.fuzzyMatches, 1)
        let updated = await store.read(.memory)
        // Original context indentation preserved; removed line replaced.
        XCTAssertEqual(updated, "# Memory\n  - Contact:   You Meng  \n  - Role: Lead PM\n")
    }

    func testVFSAtomicRollbackOnHunkFailure() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        let originalNotes = "# Notes\n- Keep me intact\n"
        let originalMemory = "# Memory\n- Fact A\n"
        let originalPrefs = "# Preferences\n- Theme: Liquid Glass\n"

        try await store.write(.notes, content: originalNotes)
        try await store.write(.memory, content: originalMemory)
        try await store.write(.preferences, content: originalPrefs)

        // First two operations are valid; third operation has a non-matching hunk.
        let failingMultiFilePatch = """
        *** Begin Patch
        *** Delete File: notes.md
        *** Update File: preferences.md
        @@
         # Preferences
        -- Theme: Liquid Glass
        +- Theme: Classic
        *** Update File: memory.md
        @@
         # Memory
        -- Nonexistent Fact Z
        +- Fact B
        *** End Patch
        """

        do {
            _ = try await store.applyPatch(failingMultiFilePatch)
            XCTFail("Expected hunkMismatch error")
        } catch let error as VFSError {
            guard case .hunkMismatch(let file, let hunkIdx, _) = error else {
                return XCTFail("Expected hunkMismatch, got \(error)")
            }
            XCTAssertEqual(file, .memory)
            XCTAssertEqual(hunkIdx, 0)
        }

        // Verify ALL files remain byte-for-byte identical (zero partial writes).
        let notesNow = await store.read(.notes)
        let memoryNow = await store.read(.memory)
        let prefsNow = await store.read(.preferences)
        XCTAssertEqual(notesNow, originalNotes)
        XCTAssertEqual(memoryNow, originalMemory)
        XCTAssertEqual(prefsNow, originalPrefs)
    }

    func testVFSPatchRejectsEmptyAndMalformedPatches() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)

        do {
            _ = try await store.applyPatch("   \n\n")
            XCTFail("Expected emptyPatch")
        } catch let error as VFSError {
            XCTAssertEqual(error, .emptyPatch)
        }

        do {
            _ = try await store.applyPatch("*** Begin Patch\n*** End Patch\n")
            XCTFail("Expected emptyPatch")
        } catch let error as VFSError {
            XCTAssertEqual(error, .emptyPatch)
        }

        // Update File with no hunks -> malformedPatch.
        do {
            _ = try await store.applyPatch("*** Begin Patch\n*** Update File: notes.md\n*** End Patch\n")
            XCTFail("Expected malformedPatch")
        } catch let error as VFSError {
            guard case .malformedPatch = error else {
                return XCTFail("Expected malformedPatch, got \(error)")
            }
        }
    }

    func testVFSRenderPromptSnapshotDeterminismAndTruncation() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.memory, content: "- Contact: You Meng\n")
        try await store.write(.preferences, content: "- Language: zh-CN\n")

        let snap1 = await store.renderPromptSnapshot(maxCharsPerFile: 2_000)
        let snap2 = await store.renderPromptSnapshot(maxCharsPerFile: 2_000)
        XCTAssertEqual(snap1, snap2, "Prompt cache snapshot must be byte-for-byte deterministic")
        XCTAssertTrue(snap1.hasPrefix("<vfs_memory>\n"))
        XCTAssertTrue(snap1.hasSuffix("\n</vfs_memory>"))

        // Verify canonical section order: notes.md -> memory.md -> preferences.md
        let notesRange = try XCTUnwrap(snap1.range(of: "## notes.md"))
        let memoryRange = try XCTUnwrap(snap1.range(of: "## memory.md"))
        let prefsRange = try XCTUnwrap(snap1.range(of: "## preferences.md"))
        XCTAssertLessThan(notesRange.lowerBound, memoryRange.lowerBound)
        XCTAssertLessThan(memoryRange.lowerBound, prefsRange.lowerBound)
        XCTAssertTrue(snap1.contains("## notes.md\n(empty)"))

        // Verify deterministic truncation when exceeding maxCharsPerFile.
        let longText = String(repeating: "A", count: 500)
        try await store.write(.notes, content: longText)
        let truncated = await store.renderPromptSnapshot(maxCharsPerFile: 60)
        XCTAssertTrue(truncated.contains("... [truncated]"))
        XCTAssertFalse(truncated.contains(longText))
    }

    func testVFSPureAdditionAnchorEOFAndLiteralMarkerContext() async throws {
        let store = VFSMemoryStore(rootDirectory: tempRoot)
        try await store.write(.notes, content: "# Notes\n## Section A\n*** End Patch\n## Tail\n- Last line\n")

        // 1. Insert under named section header via pure-addition hunk + preserve literal `*** End Patch` context line
        let patch = """
        *** Begin Patch
        *** Update File: notes.md
        @@ ## Section A
        +- Inserted under A
        @@
         *** End Patch
         ## Tail
        -- Last line
        +- Updated last line
        *** End of File
        *** End Patch
        """
        let report = try await store.applyPatch(patch)
        XCTAssertEqual(report.hunksApplied, 2)
        let updated = await store.read(.notes)
        XCTAssertEqual(
            updated,
            "# Notes\n## Section A\n- Inserted under A\n*** End Patch\n## Tail\n- Updated last line\n"
        )

        // 2. Bare pure-addition hunk appends to EOF
        let appendPatch = """
        *** Update File: notes.md
        @@
        +- Appended tail item
        """
        _ = try await store.applyPatch(appendPatch)
        let appended = await store.read(.notes)
        XCTAssertTrue(appended.hasSuffix("- Updated last line\n- Appended tail item\n"))
    }

    // MARK: - CoordinateSpec Parsing & Disambiguation

    func testCoordinateSpecParsingDisambiguation() {
        // Pixel coordinates (integer >= 2 or float > 1.0)
        XCTAssertEqual(
            CoordinateSpec.parsePair("640,360"),
            CoordinateSpec(x: .pixel(640), y: .pixel(360))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("(128.5, 256.25)"),
            CoordinateSpec(x: .pixel(128.5), y: .pixel(256.25))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("1.5, 2.5"),
            CoordinateSpec(x: .pixel(1.5), y: .pixel(2.5))
        )

        // Normalized 0.0...1.0 decimal ratios
        XCTAssertEqual(
            CoordinateSpec.parsePair("0.5,0.25"),
            CoordinateSpec(x: .normalized(0.5), y: .normalized(0.25))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("0.0,1.0"),
            CoordinateSpec(x: .normalized(0.0), y: .normalized(1.0))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair(".5, .95"),
            CoordinateSpec(x: .normalized(0.5), y: .normalized(0.95))
        )

        // Percentage ratios
        XCTAssertEqual(
            CoordinateSpec.parsePair("50%,25%"),
            CoordinateSpec(x: .normalized(0.5), y: .normalized(0.25))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("0%, 100%"),
            CoordinateSpec(x: .normalized(0.0), y: .normalized(1.0))
        )

        // Signed relative deltas (leading '+' or '-' takes precedence over 0.0...1.0 decimal)
        XCTAssertEqual(
            CoordinateSpec.parsePair("+20,-10"),
            CoordinateSpec(x: .relative(20), y: .relative(-10))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("+0.05,-15.5"),
            CoordinateSpec(x: .relative(0.05), y: .relative(-15.5))
        )

        // Ambiguous integer 0 and 1 disambiguation
        XCTAssertEqual(
            CoordinateSpec.parsePair("0,0"),
            CoordinateSpec(x: .pixel(0), y: .pixel(0))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("1,1"),
            CoordinateSpec(x: .pixel(1), y: .pixel(1))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("0,0.5"),
            CoordinateSpec(x: .normalized(0.0), y: .normalized(0.5))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("1,0.5"),
            CoordinateSpec(x: .normalized(1.0), y: .normalized(0.5))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("0.5,1"),
            CoordinateSpec(x: .normalized(0.5), y: .normalized(1.0))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("1,50%"),
            CoordinateSpec(x: .normalized(1.0), y: .normalized(0.5))
        )
        XCTAssertEqual(
            CoordinateSpec.parsePair("0,360"),
            CoordinateSpec(x: .pixel(0), y: .pixel(360))
        )

        // Invalid tokens return nil
        XCTAssertNil(CoordinateSpec.parsePair(""))
        XCTAssertNil(CoordinateSpec.parsePair("640"))
        XCTAssertNil(CoordinateSpec.parsePair("640,360,100"))
        XCTAssertNil(CoordinateSpec.parsePair("abc,360"))
        XCTAssertNil(CoordinateSpec.parsePair("NaN,0.5"))
        XCTAssertNil(CoordinateSpec.parsePair("inf,0.5"))
        XCTAssertNil(CoordinateSpec.parsePair("0x10,0x20"))
        XCTAssertNil(CoordinateSpec.parsePair("+10%,20"))
        XCTAssertNil(CoordinateSpec.parse(xToken: "+", yToken: "-"))
    }

    // MARK: - CoordinateResolver Mapping, Multi-Display, Retina, Relative, Clamping & Round-Trip

    func testCoordinateResolverPrimaryRetinaAndNormalizedMapping() throws {
        // 14" MacBook Pro Retina: 1512x982 CG points, video frame captured at 1280x831 (or 3024x1964)
        let retinaScaledSpace = DisplayCoordinateSpace(
            frameWidth: 1280,
            frameHeight: 831,
            screenBounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )

        // Pixel center -> screen center
        let pixelCenter = try XCTUnwrap(CoordinateSpec.parsePair("640,415.5"))
        let resolvedCenter = CoordinateResolver.resolve(pixelCenter, in: retinaScaledSpace)
        XCTAssertEqual(resolvedCenter.x, 756.0, accuracy: 1e-6)
        XCTAssertEqual(resolvedCenter.y, 491.0, accuracy: 1e-6)

        // Normalized 50%, 25%
        let pctSpec = try XCTUnwrap(CoordinateSpec.parsePair("50%,25%"))
        let resolvedPct = CoordinateResolver.resolve(pctSpec, in: retinaScaledSpace)
        XCTAssertEqual(resolvedPct.x, 756.0, accuracy: 1e-6)
        XCTAssertEqual(resolvedPct.y, 245.5, accuracy: 1e-6)

        // 2x physical Retina capture (3024x1964 frame -> 1512x982 CG points)
        let fullRetinaSpace = DisplayCoordinateSpace(
            frameWidth: 3024,
            frameHeight: 1964,
            screenBounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let px = CoordinateSpec(x: .pixel(600), y: .pixel(400))
        let pt = CoordinateResolver.resolve(px, in: fullRetinaSpace)
        XCTAssertEqual(pt.x, 300.0, accuracy: 1e-6)
        XCTAssertEqual(pt.y, 200.0, accuracy: 1e-6)

        // Reverse round-trip
        let backPixel = CoordinateResolver.cgPointToFramePixel(pt, in: fullRetinaSpace)
        XCTAssertEqual(backPixel.x, 600.0, accuracy: 1e-6)
        XCTAssertEqual(backPixel.y, 400.0, accuracy: 1e-6)

        let backNorm = CoordinateResolver.cgPointToNormalized(resolvedPct, in: retinaScaledSpace)
        XCTAssertEqual(backNorm.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(backNorm.y, 0.25, accuracy: 1e-6)
    }

    func testCoordinateResolverNegativeOriginSecondaryDisplayAndRelativeDelta() throws {
        // Secondary 2560x1440 monitor positioned left & above primary monitor; 1280x720 video frame (2x scale)
        let secondarySpace = DisplayCoordinateSpace(
            frameWidth: 1280,
            frameHeight: 720,
            screenBounds: CGRect(x: -2560, y: -300, width: 2560, height: 1440)
        )

        // Top-left pixel (0,0) -> (-2560, -300)
        let topLeftSpec = try XCTUnwrap(CoordinateSpec.parsePair("0,0"))
        let topLeft = CoordinateResolver.resolve(topLeftSpec, in: secondarySpace)
        XCTAssertEqual(topLeft.x, -2560.0, accuracy: 1e-6)
        XCTAssertEqual(topLeft.y, -300.0, accuracy: 1e-6)

        // Normalized (0.25, 0.75) -> (-2560 + 640, -300 + 1080) = (-1920, 780)
        let normSpec = try XCTUnwrap(CoordinateSpec.parsePair("0.25,0.75"))
        let normPt = CoordinateResolver.resolve(normSpec, in: secondarySpace)
        XCTAssertEqual(normPt.x, -1920.0, accuracy: 1e-6)
        XCTAssertEqual(normPt.y, 780.0, accuracy: 1e-6)

        // Reverse mappings on negative-origin display
        let revNorm = CoordinateResolver.cgPointToNormalized(normPt, in: secondarySpace)
        XCTAssertEqual(revNorm.x, 0.25, accuracy: 1e-6)
        XCTAssertEqual(revNorm.y, 0.75, accuracy: 1e-6)

        let revPixel = CoordinateResolver.cgPointToFramePixel(normPt, in: secondarySpace)
        XCTAssertEqual(revPixel.x, 320.0, accuracy: 1e-6)
        XCTAssertEqual(revPixel.y, 540.0, accuracy: 1e-6)

        // Relative delta from explicit currentCursor (+20, -10 frame px * 2.0 scale = +40, -20 CG pts)
        let relSpec = try XCTUnwrap(CoordinateSpec.parsePair("+20,-10"))
        let cursor = CGPoint(x: -1280, y: 420)
        let nudged = CoordinateResolver.resolve(relSpec, in: secondarySpace, currentCursor: cursor)
        XCTAssertEqual(nudged.x, -1240.0, accuracy: 1e-6)
        XCTAssertEqual(nudged.y, 400.0, accuracy: 1e-6)

        // Relative delta with nil currentCursor falls back to screen center (-1280, 420)
        let nudgedFromNil = CoordinateResolver.resolve(relSpec, in: secondarySpace, currentCursor: nil)
        XCTAssertEqual(nudgedFromNil.x, -1240.0, accuracy: 1e-6)
        XCTAssertEqual(nudgedFromNil.y, 400.0, accuracy: 1e-6)
    }

    func testCoordinateResolverClampingInsideScreenBounds() {
        let space = DisplayCoordinateSpace(
            frameWidth: 1280,
            frameHeight: 800,
            screenBounds: CGRect(x: -1920, y: 100, width: 1920, height: 1080)
        )

        // Overshoot pixel values clamp cleanly to bounds
        let high = CoordinateResolver.resolve(
            CoordinateSpec(x: .pixel(9999), y: .pixel(9999)),
            in: space
        )
        XCTAssertEqual(high.x, 0.0, accuracy: 1e-6)
        XCTAssertEqual(high.y, 1180.0, accuracy: 1e-6)

        let low = CoordinateResolver.resolve(
            CoordinateSpec(x: .normalized(-0.5), y: .normalized(1.5)),
            in: space
        )
        XCTAssertEqual(low.x, -1920.0, accuracy: 1e-6)
        XCTAssertEqual(low.y, 1180.0, accuracy: 1e-6)

        // Large negative relative offset clamps at minX / minY
        let relClamped = CoordinateResolver.resolve(
            CoordinateSpec(x: .relative(-5000), y: .relative(-5000)),
            in: space,
            currentCursor: CGPoint(x: -1000, y: 500)
        )
        XCTAssertEqual(relClamped.x, -1920.0, accuracy: 1e-6)
        XCTAssertEqual(relClamped.y, 100.0, accuracy: 1e-6)

        // Convenience initializer from DisplayGeometry matches DisplayGeometry.toScreen
        let geo = DisplayGeometry(
            displayID: 2,
            originX: 1512,
            originY: -240,
            screenWidth: 2560,
            screenHeight: 1440,
            imageWidth: 1280,
            imageHeight: 720
        )
        let fromGeo = DisplayCoordinateSpace(geometry: geo)
        let resolved = CoordinateResolver.resolve(CoordinateSpec(x: .pixel(320), y: .pixel(180)), in: fromGeo)
        let expected = geo.toScreen(imgX: 320, imgY: 180)
        XCTAssertEqual(resolved.x, expected.x, accuracy: 1e-6)
        XCTAssertEqual(resolved.y, expected.y, accuracy: 1e-6)

        // fromNumbers disambiguation & non-finite safety
        XCTAssertEqual(
            CoordinateSpec.fromNumbers(x: 0.5, y: 0.25),
            CoordinateSpec(x: .normalized(0.5), y: .normalized(0.25))
        )
        XCTAssertEqual(
            CoordinateSpec.fromNumbers(x: 0.0, y: 0.5),
            CoordinateSpec(x: .normalized(0.0), y: .normalized(0.5))
        )
        XCTAssertEqual(
            CoordinateSpec.fromNumbers(x: 0.0, y: 0.0),
            CoordinateSpec(x: .pixel(0.0), y: .pixel(0.0))
        )
        XCTAssertEqual(
            CoordinateSpec.fromNumbers(x: 640.0, y: 360.0),
            CoordinateSpec(x: .pixel(640.0), y: .pixel(360.0))
        )
        XCTAssertNil(CoordinateSpec.fromNumbers(x: .nan, y: 100))

        // NaN coordinate falls back cleanly to screen center rather than propagating NaN
        let nanResolved = CoordinateResolver.resolve(
            CoordinateSpec(x: .pixel(.nan), y: .normalized(.infinity)),
            in: space
        )
        XCTAssertEqual(nanResolved.x, space.center.x, accuracy: 1e-6)
        XCTAssertEqual(nanResolved.y, space.center.y, accuracy: 1e-6)
    }
}
