import CryptoKit
import Foundation
import XCTest
@testable import FerryKit

final class FerryKitTests: XCTestCase {
    func testDatesAcceptSevenFractionalDigits() throws {
        let value = "2026-12-17T07:28:49.1234567Z"
        let date = try XCTUnwrap(FerryDate.parse(value))
        XCTAssertEqual(date.timeIntervalSince1970, 1797492529.123, accuracy: 0.002)
    }

    func testDatesAcceptOffsetAndOptionalFractions() throws {
        let withOffset = try XCTUnwrap(
            FerryDate.parse("2026-12-17T15:28:49.1234567+08:00")
        )
        XCTAssertEqual(withOffset.timeIntervalSince1970, 1797492529.123, accuracy: 0.002)

        let withoutFraction = try XCTUnwrap(
            FerryDate.parse("2026-12-17T07:28:49+00:00")
        )
        XCTAssertEqual(withoutFraction.timeIntervalSince1970, 1797492529, accuracy: 0.002)

        let shortFraction = try XCTUnwrap(
            FerryDate.parse("2026-12-17T07:28:49.1+00:00")
        )
        XCTAssertEqual(shortFraction.timeIntervalSince1970, 1797492529.1, accuracy: 0.002)
    }

    func testPairingLinkRequiresHttpsAndEightCharacterCode() throws {
        let link = try PairingLink.parse(
            "ferry://pair?url=https%3A%2F%2Fpc.tailnet.ts.net%3A47820&code=ABCD2345"
        )
        XCTAssertEqual(link.serverURL.absoluteString, "https://pc.tailnet.ts.net:47820")
        XCTAssertEqual(link.code, "ABCD2345")
        XCTAssertThrowsError(try PairingLink.parse(
            "ferry://pair?url=http%3A%2F%2Fpc.tailnet.ts.net&code=ABCD2345"
        ))
    }

    func testUnknownPathStillRequiresRelayConsent() {
        XCTAssertFalse(RelayPolicy.requiresConsent(for: PathKind.direct))
        XCTAssertTrue(RelayPolicy.requiresConsent(for: PathKind.derp))
        XCTAssertTrue(RelayPolicy.requiresConsent(for: PathKind.peerRelay))
        XCTAssertTrue(RelayPolicy.requiresConsent(for: PathKind.unknown))
        XCTAssertTrue(RelayPolicy.requiresConsent(for: nil))
    }

    func testChunkRangesUse64BitOffsets() throws {
        let length: Int64 = (5 * 1024 * 1024 * 1024) + 17
        let ranges = try ChunkPlanner.ranges(
            length: length,
            chunkSize: ChunkPlanner.defaultChunkSize
        )
        XCTAssertEqual(ranges.count, 161)
        XCTAssertEqual(ranges.first, ByteRange(index: 0, offset: 0, length: 33_554_432))
        XCTAssertEqual(ranges.last?.offset, 5_368_709_120)
        XCTAssertEqual(ranges.last?.length, 17)
        XCTAssertEqual(ranges.reduce(Int64(0)) { $0 + Int64($1.length) }, length)
    }

    func testZeroLengthHasNoChunks() throws {
        XCTAssertEqual(try ChunkPlanner.ranges(length: 0, chunkSize: 1024), [])
    }

    func testFingerprintAndChunkExtractionMatchKnownDigest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let source = root.appendingPathComponent("source.bin")
        let data = Data((0..<10_000).map { UInt8($0 % 251) })
        try data.write(to: source)

        let fingerprint = try FileFingerprintBuilder.fingerprint(fileAt: source, chunkSize: 4096)
        XCTAssertEqual(fingerprint.length, 10_000)
        XCTAssertEqual(fingerprint.chunkHashes.count, 3)
        XCTAssertEqual(fingerprint.chunkHashes[0], "d67c656e01756650d77717b0839985a056ec28ffe174601d690fc407a2ceffca")

        let ranges = try ChunkPlanner.ranges(length: fingerprint.length, chunkSize: 4096)
        let chunk = root.appendingPathComponent("chunk-1.part")
        try FileFingerprintBuilder.writeChunk(
            from: source,
            range: ranges[1],
            expectedSHA256: fingerprint.chunkHashes[1],
            to: chunk
        )
        XCTAssertEqual(try Data(contentsOf: chunk), data.subdata(in: 4096..<8192))
    }

    func testFilenameCollisionAndWindowsReservedNames() {
        XCTAssertEqual(
            FilenamePlanner.uniqueName("video.mp4", existing: ["video.mp4", "VIDEO (1).mp4"]),
            "video (2).mp4"
        )
        XCTAssertEqual(FilenamePlanner.sanitized("CON.txt"), "_CON.txt")
        XCTAssertEqual(FilenamePlanner.sanitized("../a:b?.txt"), "_a_b_.txt")
        let longName = String(repeating: "长", count: 100) + ".mp4"
        let shortened = FilenamePlanner.sanitized(longName)
        XCTAssertLessThanOrEqual(shortened.utf8.count, 200)
        XCTAssertTrue(shortened.hasSuffix(".mp4"))
    }

    func testAssemblyVerifiesEveryChunkAndWholeDigest() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let source = root.appendingPathComponent("source.bin")
        let data = Data((0..<10_000).map { UInt8($0 % 251) })
        try data.write(to: source)

        let fingerprint = try FileFingerprintBuilder.fingerprint(fileAt: source, chunkSize: 4096)
        let ranges = try ChunkPlanner.ranges(
            length: fingerprint.length,
            chunkSize: fingerprint.chunkSize
        )
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        for range in ranges {
            try FileFingerprintBuilder.writeChunk(
                from: source,
                range: range,
                expectedSHA256: fingerprint.chunkHashes[range.index],
                to: chunks.appendingPathComponent("\(range.index).part")
            )
        }

        let assembled = root.appendingPathComponent("assembled.bin")
        try ChunkAssembly.assemble(
            ranges: ranges,
            chunkDirectory: chunks,
            expectedHashes: fingerprint.chunkHashes,
            expectedLength: fingerprint.length,
            expectedSHA256: fingerprint.sha256,
            destination: assembled
        )
        XCTAssertEqual(try Data(contentsOf: assembled), data)

        var tampered = data.subdata(in: 4096..<8192)
        tampered[0] ^= 0xff
        try tampered.write(to: chunks.appendingPathComponent("1.part"))
        XCTAssertThrowsError(try ChunkAssembly.assemble(
            ranges: ranges,
            chunkDirectory: chunks,
            expectedHashes: fingerprint.chunkHashes,
            expectedLength: fingerprint.length,
            expectedSHA256: fingerprint.sha256,
            destination: assembled
        )) { error in
            XCTAssertEqual(error as? FerryFileError, .digestMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: assembled.path))
    }

    func testAssemblyAcceptsEmptyFileAndRejectsWrongLength() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("empty.bin")
        try ChunkAssembly.assemble(
            ranges: [],
            chunkDirectory: chunks,
            expectedHashes: [],
            expectedLength: 0,
            expectedSHA256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            destination: destination
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data())

        XCTAssertThrowsError(try ChunkAssembly.assemble(
            ranges: [],
            chunkDirectory: chunks,
            expectedHashes: [],
            expectedLength: 1,
            expectedSHA256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            destination: destination
        )) { error in
            XCTAssertEqual(error as? FerryFileError, .invalidChunkLength)
        }
    }

    func testAssemblyCanReleaseConsumedChunksToAvoidDoubleDiskUsage() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let source = root.appendingPathComponent("source.bin")
        let data = Data((0..<6_000).map { UInt8($0 % 239) })
        try data.write(to: source)
        let fingerprint = try FileFingerprintBuilder.fingerprint(fileAt: source, chunkSize: 4096)
        let ranges = try ChunkPlanner.ranges(
            length: fingerprint.length,
            chunkSize: fingerprint.chunkSize
        )
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        for range in ranges {
            try FileFingerprintBuilder.writeChunk(
                from: source,
                range: range,
                expectedSHA256: fingerprint.chunkHashes[range.index],
                to: chunks.appendingPathComponent("\(range.index).part")
            )
        }

        let destination = root.appendingPathComponent("assembled.bin")
        try ChunkAssembly.assemble(
            ranges: ranges,
            chunkDirectory: chunks,
            expectedHashes: fingerprint.chunkHashes,
            expectedLength: fingerprint.length,
            expectedSHA256: fingerprint.sha256,
            destination: destination,
            removeConsumedChunks: true
        )
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: chunks.path)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testShareBatchRoundTripsWithSevenFractionalDigits() throws {
        let json = """
        {
          "id": "C256193A-7950-4A61-A2AC-8218321C1D9B",
          "createdAtUtc": "2026-12-17T07:28:49.1234567Z",
          "items": [
            {
              "id": "42E05F7C-88B4-4EA9-B929-A39936648F3F",
              "kind": "text",
              "text": "你好",
              "fileName": null,
              "relativePath": null,
              "mediaType": "text/plain"
            }
          ]
        }
        """
        let batch = try FerryJSON.decoder().decode(ShareBatch.self, from: Data(json.utf8))
        XCTAssertEqual(batch.items.count, 1)
        XCTAssertEqual(batch.items.first?.text, "你好")
        XCTAssertEqual(batch.createdAtUtc.timeIntervalSince1970, 1797492529.123, accuracy: 0.002)
    }

    func testSharedContractFixturesDecode() throws {
        let decoder = FerryJSON.decoder()

        let health: HealthResponse = try decode("health.json", using: decoder)
        XCTAssertEqual(health.status, "ok")

        let pair: PairResponse = try decode("pair-response.json", using: decoder)
        XCTAssertEqual(pair.serverName, "ferry-pc")

        let direct: PathInfo = try decode("status-direct.json", using: decoder)
        XCTAssertEqual(direct.kind, .direct)
        XCTAssertFalse(RelayPolicy.requiresConsent(for: direct))

        let relay: PathInfo = try decode("status-relay.json", using: decoder)
        XCTAssertEqual(relay.kind, .derp)
        XCTAssertEqual(relay.relay, "fra")
        XCTAssertTrue(RelayPolicy.requiresConsent(for: relay))

        let clipboard: ClipboardSnapshot = try decode("clipboard-complete.json", using: decoder)
        XCTAssertEqual(clipboard.origin, .windows)
        XCTAssertEqual(clipboard.representations.first?.assetId, "text-plain")

        let history: ClipboardHistoryResponse = try decode(
            "clipboard-history.json",
            using: decoder
        )
        XCTAssertEqual(history.items.count, 1)
        XCTAssertEqual(history.items.first?.origin, .windows)
        XCTAssertEqual(history.items.first?.previewText, "Hello Ferry!")

        let relayError: ApiError = try decode("error-relay-required.json", using: decoder)
        XCTAssertEqual(relayError.code, "relay_required")

        let event: Event = try decode("event.json", using: decoder)
        XCTAssertEqual(event.type, .clipboard)

        let events: EventsResponse = try decode("events-response.json", using: decoder)
        XCTAssertEqual(events.cursor, 42)
        XCTAssertEqual(events.events.count, 1)

        let ready: FileTransfer = try decode("file-transfer-ready.json", using: decoder)
        XCTAssertEqual(ready.direction, .toiPhone)
        XCTAssertEqual(ready.state, .ready)
        XCTAssertEqual(ready.chunkCount, 2)

        let uploading: FileTransfer = try decode("file-transfer-uploading.json", using: decoder)
        XCTAssertEqual(uploading.direction, .toWindows)
        XCTAssertEqual(uploading.completedChunks, [0])
    }

    func testIntentMatcherRequiresExactManifestAndSkipsClaimedTransfers() {
        let request = sampleCreateFileRequest()
        let intentCreatedAt = Date(timeIntervalSince1970: 1_797_492_500)
        let olderUploading = sampleFileTransfer(
            id: UUID(uuidString: "17B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(-10)
        )
        let matching = sampleFileTransfer(
            id: UUID(uuidString: "27B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(10)
        )
        let newer = sampleFileTransfer(
            id: UUID(uuidString: "37B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .ready,
            createdAt: intentCreatedAt.addingTimeInterval(30)
        )
        let historicalCompleted = sampleFileTransfer(
            id: UUID(uuidString: "47B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .completed,
            createdAt: intentCreatedAt.addingTimeInterval(20)
        )
        let wrongHash = sampleFileTransfer(
            id: UUID(uuidString: "57B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(40),
            sha256: String(repeating: "f", count: 64)
        )
        let wrongChunk = sampleFileTransfer(
            id: UUID(uuidString: "67B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(50),
            chunkHashes: [String(repeating: "e", count: 64), request.chunkHashes[1]]
        )
        let wrongLength = sampleFileTransfer(
            id: UUID(uuidString: "77B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(60),
            length: request.length + 1
        )
        let wrongModified = sampleFileTransfer(
            id: UUID(uuidString: "87B2A604-D070-4817-9E83-9C4977008A91")!,
            request: request,
            state: .uploading,
            createdAt: intentCreatedAt.addingTimeInterval(70),
            lastModifiedUtc: request.lastModifiedUtc.addingTimeInterval(3)
        )

        let found = TransferIntentMatcher.findUnclaimedMatch(
            request: request,
            serverTransfers: [
                historicalCompleted,
                wrongLength,
                wrongChunk,
                wrongHash,
                olderUploading,
                matching,
                newer,
                wrongModified
            ],
            claimedTransferIDs: [],
            intentCreatedAtUtc: intentCreatedAt
        )
        XCTAssertEqual(found?.id, newer.id)
        XCTAssertTrue(TransferIntentMatcher.matches(transfer: matching, request: request))
        XCTAssertFalse(TransferIntentMatcher.matches(transfer: wrongHash, request: request))
        XCTAssertFalse(TransferIntentMatcher.matches(transfer: wrongChunk, request: request))
        XCTAssertFalse(TransferIntentMatcher.matches(transfer: wrongLength, request: request))
        XCTAssertFalse(TransferIntentMatcher.matches(transfer: wrongModified, request: request))

        let completedOnly = TransferIntentMatcher.findUnclaimedMatch(
            request: request,
            serverTransfers: [historicalCompleted],
            claimedTransferIDs: [],
            intentCreatedAtUtc: intentCreatedAt
        )
        XCTAssertNil(completedOnly)

        let knownCompleted = TransferIntentMatcher.findUnclaimedMatch(
            request: request,
            serverTransfers: [historicalCompleted],
            claimedTransferIDs: [],
            intentCreatedAtUtc: intentCreatedAt,
            knownServerID: historicalCompleted.id
        )
        XCTAssertEqual(knownCompleted?.id, historicalCompleted.id)

        let next = TransferIntentMatcher.findUnclaimedMatch(
            request: request,
            serverTransfers: [matching, newer],
            claimedTransferIDs: [newer.id],
            intentCreatedAtUtc: intentCreatedAt
        )
        XCTAssertEqual(next?.id, matching.id)
    }

    func testIncomingChunkValidatorInstallsOnlyValidChunkAndDeletesBadChunk() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let data = Data((0..<1024).map { UInt8($0 % 241) })
        let digest = FileFingerprintBuilder.hex(SHA256.hash(data: data))
        let incoming = root.appendingPathComponent("incoming.part")
        let destination = root.appendingPathComponent("chunks/0.part")
        try data.write(to: incoming)

        try IncomingChunkValidator.validateAndInstall(
            incoming: incoming,
            destination: destination,
            expectedLength: data.count,
            expectedSHA256: digest
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.path))
        XCTAssertEqual(try Data(contentsOf: destination), data)

        var tampered = data
        tampered[0] ^= 0xff
        try tampered.write(to: incoming)
        XCTAssertThrowsError(try IncomingChunkValidator.validateAndInstall(
            incoming: incoming,
            destination: destination,
            expectedLength: data.count,
            expectedSHA256: digest
        )) { error in
            XCTAssertEqual(error as? FerryFileError, .digestMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        try data.write(to: incoming)
        XCTAssertThrowsError(try IncomingChunkValidator.validateAndInstall(
            incoming: incoming,
            destination: destination,
            expectedLength: data.count + 1,
            expectedSHA256: digest
        )) { error in
            XCTAssertEqual(error as? FerryFileError, .invalidChunkLength)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testSharedStagingCleanupRemovesOnlyExpiredBatches() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let pendingRoot = SharedStaging.pendingRootURL(in: root)
        let stagingRoot = root
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ShareStaging", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
        let oldBatch = pendingRoot.appendingPathComponent("old", isDirectory: true)
        let newBatch = pendingRoot.appendingPathComponent("new", isDirectory: true)
        let orphanStaging = stagingRoot.appendingPathComponent("orphan", isDirectory: true)
        for directory in [oldBatch, newBatch, orphanStaging] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let now = Date()
        let oldDate = now.addingTimeInterval(-SharedStaging.retentionInterval - 60)
        for url in [oldBatch, orphanStaging] {
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate],
                ofItemAtPath: url.path
            )
        }
        try FileManager.default.setAttributes(
            [.modificationDate: now],
            ofItemAtPath: newBatch.path
        )

        SharedStaging.cleanupExpired(in: root, now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldBatch.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanStaging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newBatch.path))
    }

    func testCompletionGateWaitsForReadinessGateAndAllOutcomes() {
        let ready = (eventsFinished: true, processingReady: true, gateOpen: true)

        XCTAssertFalse(CompletionGatePolicy.mayRelease(
            eventsFinished: false,
            processingReady: true,
            gateOpen: true,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 0,
            pendingProcessingCount: 0
        ))
        XCTAssertFalse(CompletionGatePolicy.mayRelease(
            eventsFinished: true,
            processingReady: false,
            gateOpen: true,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 0,
            pendingProcessingCount: 0
        ))
        XCTAssertFalse(CompletionGatePolicy.mayRelease(
            eventsFinished: true,
            processingReady: true,
            gateOpen: false,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 0,
            pendingProcessingCount: 0
        ))
        XCTAssertFalse(CompletionGatePolicy.mayRelease(
            eventsFinished: ready.eventsFinished,
            processingReady: true,
            gateOpen: true,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 1,
            pendingProcessingCount: 0
        ))
        XCTAssertFalse(CompletionGatePolicy.mayRelease(
            eventsFinished: true,
            processingReady: true,
            gateOpen: true,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 0,
            pendingProcessingCount: 1
        ))
        XCTAssertTrue(CompletionGatePolicy.mayRelease(
            eventsFinished: ready.eventsFinished,
            processingReady: ready.processingReady,
            gateOpen: ready.gateOpen,
            hasOutcomeHandler: true,
            pendingOutcomeCount: 0,
            pendingProcessingCount: 0
        ))
    }

    func testWindowsClipboardCardHidesOnlyPreSendSnapshotAndShowsNewSnapshot() {
        let snapshotA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let snapshotB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let snapshotC = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

        var state = WindowsClipboardCardState(staleID: snapshotA)
        state.observe(latestWindowsSnapshotID: snapshotA)
        XCTAssertNil(state.visibleID)

        state.observe(latestWindowsSnapshotID: snapshotB)
        XCTAssertEqual(state.visibleID, snapshotB)
        state.beginUpload()
        XCTAssertNil(state.visibleID)
        XCTAssertEqual(state.uploadHiddenID, snapshotB)

        state.observe(latestWindowsSnapshotID: snapshotC)
        XCTAssertEqual(state.visibleID, snapshotC)

        state.completeUpload()
        XCTAssertEqual(state.staleID, snapshotB)
        XCTAssertEqual(state.visibleID, snapshotC)
        state.observe(latestWindowsSnapshotID: snapshotB)
        XCTAssertNil(state.visibleID)
        state.observe(latestWindowsSnapshotID: snapshotC)
        XCTAssertEqual(state.visibleID, snapshotC)
    }

    func testWindowsClipboardCardRestoresPreviousCardOnUploadFailure() {
        let snapshotA = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let snapshotB = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let snapshotC = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!

        var state = WindowsClipboardCardState(staleID: snapshotA)
        state.observe(latestWindowsSnapshotID: snapshotB)
        XCTAssertEqual(state.visibleID, snapshotB)
        XCTAssertNil(state.staleID)

        state.beginUpload()
        state.observe(latestWindowsSnapshotID: snapshotC)
        XCTAssertEqual(state.visibleID, snapshotC)

        state.failUpload()
        XCTAssertNil(state.staleID)
        XCTAssertEqual(state.visibleID, snapshotC)
        XCTAssertFalse(state.isUploading)
        XCTAssertNil(state.uploadHiddenID)

        var unchangedState = WindowsClipboardCardState(staleID: snapshotA)
        unchangedState.observe(latestWindowsSnapshotID: snapshotB)
        unchangedState.beginUpload()
        unchangedState.failUpload()
        XCTAssertEqual(unchangedState.visibleID, snapshotB)
        XCTAssertNil(unchangedState.staleID)

        var hiddenState = WindowsClipboardCardState(staleID: snapshotA)
        hiddenState.observe(latestWindowsSnapshotID: snapshotA)
        hiddenState.beginUpload()
        hiddenState.observe(latestWindowsSnapshotID: snapshotC)
        hiddenState.failUpload()
        XCTAssertNil(hiddenState.staleID)
        XCTAssertEqual(hiddenState.visibleID, snapshotC)
    }

    func testReceivedDeliveryPolicyRequiresLocalDeliveryBeforeAcknowledgement() {
        let placed = ReceivedDelivery(
            fileName: "173657.png",
            deliveredAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )
        let planned = ReceivedDelivery(
            fileName: "173657.png",
            plannedAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )

        XCTAssertTrue(ReceivedDeliveryPolicy.requiresAcknowledgement(
            delivery: placed
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.requiresAcknowledgement(
            delivery: planned
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.requiresAcknowledgement(
            delivery: nil
        ))
        XCTAssertTrue(ReceivedDeliveryPolicy.canRecover(
            delivery: placed,
            hasAssembledFile: false,
            hasDeliveryTarget: false
        ))
        XCTAssertTrue(ReceivedDeliveryPolicy.canRecover(
            delivery: planned,
            hasAssembledFile: false,
            hasDeliveryTarget: true
        ))
        XCTAssertTrue(ReceivedDeliveryPolicy.canRecover(
            delivery: nil,
            hasAssembledFile: true,
            hasDeliveryTarget: false
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.canRecover(
            delivery: nil,
            hasAssembledFile: false,
            hasDeliveryTarget: false
        ))
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: nil,
                hasAssembledFile: false,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .downloadMissingChunks
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: nil,
                hasAssembledFile: true,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .planAndDeliver
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: planned,
                hasAssembledFile: false,
                hasDeliveryTarget: false,
                hasAllChunks: true
            ),
            .assembleWithPlannedTarget
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: planned,
                hasAssembledFile: true,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .movePlannedAssembly
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: planned,
                hasAssembledFile: false,
                hasDeliveryTarget: true,
                hasAllChunks: false
            ),
            .verifyPlannedTarget
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: placed,
                hasAssembledFile: false,
                hasDeliveryTarget: true,
                hasAllChunks: false
            ),
            .acknowledgeDelivery
        )
    }

    func testConnectionHealthPolicyKeepsConfirmedPathOnOrdinaryErrors() {
        XCTAssertEqual(
            ConnectionHealthPolicy.eventStreamFailed(
                isUnauthorized: false
            ),
            .probePath
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.eventStreamFailed(
                isUnauthorized: true
            ),
            .clearPairing
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.requestFailed(
                isUnauthorized: false
            ),
            .none
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.requestFailed(
                isUnauthorized: true
            ),
            .clearPairing
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.pathProbeApplication(
                isLatest: true,
                succeeded: true
            ),
            .applyOnline
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.pathProbeApplication(
                isLatest: true,
                succeeded: false
            ),
            .applyOffline
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.pathProbeApplication(
                isLatest: false,
                succeeded: false
            ),
            .discardSuperseded
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.pathProbeApplication(
                isLatest: false,
                succeeded: true
            ),
            .discardSuperseded
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.requestSucceeded(
                hasConfirmedPath: true
            ),
            [.markOnline]
        )
        XCTAssertEqual(
            ConnectionHealthPolicy.requestSucceeded(
                hasConfirmedPath: false
            ),
            [.markOnline, .probePath]
        )
    }

    func testStaleCompletedCleanupNeverDiscardsRecoverableDelivery() {
        let delivery = ReceivedDelivery(
            fileName: "173657.png",
            deliveredAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )

        XCTAssertFalse(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: true,
            hasAssembledFile: true,
            delivery: nil,
            hasDownloadedChunks: false
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: true,
            hasAssembledFile: false,
            delivery: delivery,
            hasDownloadedChunks: false
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: true,
            hasAssembledFile: false,
            delivery: nil,
            hasDownloadedChunks: true
        ))
        XCTAssertTrue(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: true,
            hasAssembledFile: false,
            delivery: nil,
            hasDownloadedChunks: false
        ))
        XCTAssertFalse(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: false,
            hasAssembledFile: false,
            delivery: nil,
            hasDownloadedChunks: false
        ))
    }

    func testReceivedDeliveryDecodesLegacyRecordWithoutDeliveryField() throws {
        let legacy = try FerryJSON.decoder().decode(
            LegacyTransferRecord.self,
            from: Data(#"{"name":"old.bin"}"#.utf8)
        )
        XCTAssertEqual(legacy.name, "old.bin")
        XCTAssertNil(legacy.delivery)

        let delivery = ReceivedDelivery(
            fileName: "173657.png",
            deliveredAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )
        let data = try FerryJSON.encoder().encode(
            LegacyTransferRecord(name: "new.bin", delivery: delivery)
        )
        let decoded = try FerryJSON.decoder().decode(
            LegacyTransferRecord.self,
            from: data
        )
        XCTAssertEqual(decoded.delivery, delivery)

        let legacyDelivery = try FerryJSON.decoder().decode(
            ReceivedDelivery.self,
            from: Data(
                #"{"fileName":"173657.png","deliveredAtUtc":"2026-12-17T09:26:40Z"}"#.utf8
            )
        )
        XCTAssertTrue(legacyDelivery.isPlaced)
        XCTAssertEqual(
            try XCTUnwrap(legacyDelivery.deliveredAtUtc),
            legacyDelivery.plannedAtUtc
        )

        let planned = ReceivedDelivery(
            fileName: "planned.png",
            plannedAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )
        let plannedData = try FerryJSON.encoder().encode(planned)
        XCTAssertEqual(
            try FerryJSON.decoder().decode(
                ReceivedDelivery.self,
                from: plannedData
            ),
            planned
        )
    }

    func testReceivedInboxMigrationCopiesWithoutOverwritingOrDeletingLegacy() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let legacy = root.appendingPathComponent("Inbox", isDirectory: true)
        let received = root.appendingPathComponent("Received", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        try Data("legacy-a".utf8).write(to: legacy.appendingPathComponent("a.txt"))
        try Data("legacy-b".utf8).write(to: legacy.appendingPathComponent("b.txt"))
        try Data("existing-a".utf8).write(to: received.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(
            at: legacy.appendingPathComponent("folder", isDirectory: true),
            withIntermediateDirectories: true
        )
        let folderChild = legacy
            .appendingPathComponent("folder", isDirectory: true)
            .appendingPathComponent("child.txt")
        try Data("folder-child".utf8).write(
            to: folderChild
        )

        let firstResult = ReceivedInboxMigration.copyRegularFiles(
            from: legacy,
            to: received
        )

        XCTAssertEqual(
            firstResult,
            .completed(
                copied: ["a (1).txt", "b.txt"],
                alreadyPresent: []
            )
        )
        XCTAssertEqual(
            try Data(contentsOf: received.appendingPathComponent("a.txt")),
            Data("existing-a".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: received.appendingPathComponent("a (1).txt")),
            Data("legacy-a".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: received.appendingPathComponent("b.txt")),
            Data("legacy-b".utf8)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: received.appendingPathComponent("folder").path
            )
        )
        XCTAssertEqual(
            try Data(contentsOf: legacy.appendingPathComponent("a.txt")),
            Data("legacy-a".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: legacy.appendingPathComponent("b.txt")),
            Data("legacy-b".utf8)
        )

        let secondResult = ReceivedInboxMigration.copyRegularFiles(
            from: legacy,
            to: received
        )
        XCTAssertEqual(
            secondResult,
            .completed(
                copied: [],
                alreadyPresent: ["a (1).txt", "b.txt"]
            )
        )
        XCTAssertEqual(
            Set(
                try FileManager.default.contentsOfDirectory(
                    atPath: received.path
                )
            ),
            Set(["a.txt", "a (1).txt", "b.txt"])
        )
    }

    func testReceivedInboxMigrationLeavesLegacyUntouchedWhenUnreadable() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let legacy = root.appendingPathComponent("Inbox")
        let received = root.appendingPathComponent("Received", isDirectory: true)
        try Data("not-a-directory".utf8).write(to: legacy)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)

        let result = ReceivedInboxMigration.copyRegularFiles(
            from: legacy,
            to: received
        )

        XCTAssertEqual(result, .unreadable)
        XCTAssertEqual(
            try Data(contentsOf: legacy),
            Data("not-a-directory".utf8)
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: received.path),
            []
        )
    }

    func testReceivedInboxMigrationDistinguishesMissingLegacyDirectory() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let received = root.appendingPathComponent("Received", isDirectory: true)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)

        let result = ReceivedInboxMigration.copyRegularFiles(
            from: root.appendingPathComponent("Inbox", isDirectory: true),
            to: received
        )

        XCTAssertEqual(result, .noLegacyDirectory)
    }

    func testReceivedInboxMigrationPartialFailureRetriesWithoutDuplicates() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let legacy = root.appendingPathComponent("Inbox", isDirectory: true)
        let received = root.appendingPathComponent("Received", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: legacy.appendingPathComponent("a.txt"))
        try Data("bravo".utf8).write(to: legacy.appendingPathComponent("b.txt"))
        let fileManager = FileManager.default

        let firstResult = ReceivedInboxMigration.copyRegularFiles(
            from: legacy,
            to: received,
            fileManager: fileManager
        ) { source, destination in
            if source.lastPathComponent == "b.txt" {
                try? Data("partial".utf8).write(to: destination)
                throw NSError(domain: "migration-test", code: 1)
            }
            try fileManager.copyItem(at: source, to: destination)
        }

        XCTAssertEqual(
            firstResult,
            .incomplete(
                copied: ["a.txt"],
                alreadyPresent: [],
                failed: ["b.txt"]
            )
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: received.path),
            ["a.txt"]
        )

        let secondResult = ReceivedInboxMigration.copyRegularFiles(
            from: legacy,
            to: received,
            fileManager: fileManager
        ) { source, destination in
            try fileManager.copyItem(at: source, to: destination)
        }

        XCTAssertEqual(
            secondResult,
            .completed(
                copied: ["b.txt"],
                alreadyPresent: ["a.txt"]
            )
        )
        XCTAssertEqual(
            Set(
                try FileManager.default.contentsOfDirectory(
                    atPath: received.path
                )
            ),
            Set(["a.txt", "b.txt"])
        )
    }

    func testReceivedRecoveryStateMachineAcrossCrashWindows() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let received = root.appendingPathComponent("Received", isDirectory: true)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        let content = Data("received-image-bytes".utf8)
        let digest = FileFingerprintBuilder.hex(SHA256.hash(data: content))
        let assembled = root.appendingPathComponent("assembled.tmp")
        try content.write(to: assembled)
        let planned = ReceivedDelivery(
            fileName: "173657.png",
            plannedAtUtc: Date(timeIntervalSince1970: 1_797_427_600)
        )

        let persistedPlan = try FerryJSON.encoder().encode(planned)
        let recoveredPlan = try FerryJSON.decoder().decode(
            ReceivedDelivery.self,
            from: persistedPlan
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: recoveredPlan,
                hasAssembledFile: true,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .movePlannedAssembly
        )

        let target = received.appendingPathComponent(planned.fileName)
        try FileManager.default.moveItem(at: assembled, to: target)

        let recoveredAfterMove = try FerryJSON.decoder().decode(
            ReceivedDelivery.self,
            from: persistedPlan
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: recoveredAfterMove,
                hasAssembledFile: false,
                hasDeliveryTarget: true,
                hasAllChunks: false
            ),
            .verifyPlannedTarget
        )
        XCTAssertNoThrow(try FileFingerprintBuilder.verify(
            fileAt: target,
            expectedLength: Int64(content.count),
            expectedSHA256: digest
        ))

        let placed = recoveredAfterMove.placed(
            at: Date(timeIntervalSince1970: 1_797_427_601)
        )
        let persistedPlaced = try FerryJSON.encoder().encode(placed)
        let recoveredPlaced = try FerryJSON.decoder().decode(
            ReceivedDelivery.self,
            from: persistedPlaced
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: recoveredPlaced,
                hasAssembledFile: false,
                hasDeliveryTarget: true,
                hasAllChunks: false
            ),
            .acknowledgeDelivery
        )
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: received.path),
            ["173657.png"]
        )
        XCTAssertEqual(try Data(contentsOf: target), content)

        let plannedAwaitingAssembly = ReceivedDelivery(
            fileName: "pending.bin",
            plannedAtUtc: Date(timeIntervalSince1970: 1_797_427_602)
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: plannedAwaitingAssembly,
                hasAssembledFile: false,
                hasDeliveryTarget: false,
                hasAllChunks: true
            ),
            .assembleWithPlannedTarget
        )
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: plannedAwaitingAssembly,
                hasAssembledFile: false,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .downloadMissingChunks
        )

        let legacyContent = Data("legacy-completed-image".utf8)
        let legacyDigest = FileFingerprintBuilder.hex(
            SHA256.hash(data: legacyContent)
        )
        let legacyAssembled = root.appendingPathComponent("legacy.tmp")
        try legacyContent.write(to: legacyAssembled)
        XCTAssertFalse(ReceivedDeliveryPolicy.shouldRemoveStaleCompleted(
            serverCompleted: true,
            hasAssembledFile: true,
            delivery: nil,
            hasDownloadedChunks: false
        ))
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: nil,
                hasAssembledFile: true,
                hasDeliveryTarget: false,
                hasAllChunks: false
            ),
            .planAndDeliver
        )
        let legacyPlan = ReceivedDelivery(
            fileName: "173658.png",
            plannedAtUtc: Date(timeIntervalSince1970: 1_797_427_603)
        )
        let legacyTarget = received.appendingPathComponent(
            legacyPlan.fileName
        )
        try FileManager.default.moveItem(
            at: legacyAssembled,
            to: legacyTarget
        )
        XCTAssertNoThrow(try FileFingerprintBuilder.verify(
            fileAt: legacyTarget,
            expectedLength: Int64(legacyContent.count),
            expectedSHA256: legacyDigest
        ))
        XCTAssertEqual(
            ReceivedDeliveryPolicy.nextAction(
                delivery: legacyPlan.placed(
                    at: Date(timeIntervalSince1970: 1_797_427_604)
                ),
                hasAssembledFile: false,
                hasDeliveryTarget: true,
                hasAllChunks: false
            ),
            .acknowledgeDelivery
        )
        XCTAssertEqual(
            Set(
                try FileManager.default.contentsOfDirectory(
                    atPath: received.path
                )
            ),
            Set(["173657.png", "173658.png"])
        )
    }

    func testSharedCredentialsAreProtectedAndCleared() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let credentials = SharedPairingCredentials(
            baseURL: URL(string: "https://ferry.test.ts.net:47820")!,
            serverName: "Ferry PC",
            token: String(repeating: "t", count: 8)
        )

        try SharedCredentialStore.save(
            credentials,
            containerURL: root
        )
        let loaded = try XCTUnwrap(
            try SharedCredentialStore.load(containerURL: root)
        )
        XCTAssertEqual(loaded.baseURL, credentials.baseURL)
        XCTAssertEqual(loaded.serverName, credentials.serverName)
        XCTAssertEqual(loaded.token, credentials.token)
        XCTAssertEqual(
            loaded.updatedAtUtc.timeIntervalSince(
                credentials.updatedAtUtc
            ),
            0,
            accuracy: 0.01
        )
        let fileURL = SharedCredentialStore.fileURL(in: root)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: fileURL.path
        )
        XCTAssertEqual(
            (attributes[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
        let values = try fileURL.resourceValues(
            forKeys: [.isExcludedFromBackupKey]
        )
        XCTAssertEqual(values.isExcludedFromBackup, true)

        SharedCredentialStore.clear(containerURL: root)
        XCTAssertNil(
            try SharedCredentialStore.load(containerURL: root)
        )
    }

    func testSharedCredentialsRejectInsecureServerURL() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let credentials = SharedPairingCredentials(
            baseURL: URL(string: "http://ferry.test.ts.net")!,
            serverName: "Ferry PC",
            token: "token"
        )
        XCTAssertThrowsError(
            try SharedCredentialStore.save(
                credentials,
                containerURL: root
            )
        ) { error in
            XCTAssertEqual(
                error as? SharedCredentialError,
                .invalidServerURL
            )
        }
    }

    func testShareBatchLeasePreventsOverlapAndAllowsExpiredTakeover() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let batchURL = root.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: batchURL,
            withIntermediateDirectories: true
        )
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        let first = try XCTUnwrap(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "extension",
                now: start,
                leaseDuration: 120
            )
        )
        XCTAssertNil(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "host",
                now: start.addingTimeInterval(30),
                leaseDuration: 120
            )
        )
        let renewed = try ShareBatchProgressStore.renew(
            batchURL: batchURL,
            lease: first,
            now: start.addingTimeInterval(30),
            leaseDuration: 120
        )
        XCTAssertEqual(renewed.token, first.token)
        XCTAssertEqual(
            renewed.expiresAtUtc,
            start.addingTimeInterval(150)
        )
        let takeover = try XCTUnwrap(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "host",
                now: start.addingTimeInterval(151),
                leaseDuration: 120
            )
        )
        XCTAssertNotEqual(takeover.token, first.token)
        XCTAssertThrowsError(
            try ShareBatchProgressStore.renew(
                batchURL: batchURL,
                lease: first,
                now: start.addingTimeInterval(152)
            )
        )
        ShareBatchProgressStore.release(
            batchURL: batchURL,
            lease: takeover
        )
        XCTAssertNil(
            ShareBatchProgressStore.readLease(batchURL: batchURL)
        )
    }

    func testShareProgressIsAtomicAndRestoresLegacyCompletedItems() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let batchURL = root.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: batchURL,
            withIntermediateDirectories: true
        )
        let first = ShareBatchItem(
            id: UUID(),
            kind: .text,
            text: "hello",
            fileName: nil,
            relativePath: nil,
            mediaType: "text/plain"
        )
        let second = ShareBatchItem(
            id: UUID(),
            kind: .image,
            text: nil,
            fileName: "photo.heic",
            relativePath: "Files/photo.heic",
            mediaType: "image/heic",
            fileSize: 123,
            lastModifiedUtc: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let batch = ShareBatch(
            id: UUID(),
            createdAtUtc: Date(timeIntervalSince1970: 1_900_000_000),
            items: [first, second]
        )
        try FerryJSON.encoder().encode(batch).write(
            to: SharedStaging.manifestURL(in: batchURL),
            options: .atomic
        )
        try JSONEncoder().encode([first.id.uuidString]).write(
            to: SharedStaging.completedURL(in: batchURL),
            options: .atomic
        )

        let now = Date(timeIntervalSince1970: 1_900_000_100)
        let lease = try XCTUnwrap(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "test",
                now: now
            )
        )
        let initial = try ShareBatchProgressStore.initialize(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            now: now
        )
        XCTAssertEqual(initial.items[0].phase, .completed)
        XCTAssertEqual(initial.items[1].phase, .pending)

        let updated = try ShareBatchProgressStore.update(
            batchURL: batchURL,
            batch: batch,
            lease: lease,
            now: now.addingTimeInterval(1)
        ) { progress in
            progress.items[1].phase = .uploading
            progress.items[1].completedChunks = [0]
        }
        XCTAssertEqual(updated.revision, 1)
        let persisted = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        XCTAssertEqual(persisted.items[1].phase, .uploading)
        XCTAssertEqual(persisted.items[1].completedChunks, [0])
    }

    func testShareRunnerWithoutCredentialsLeavesItemsPending() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let pendingRoot = SharedStaging.pendingRootURL(in: root)
        let batchID = UUID()
        let batchURL = pendingRoot.appendingPathComponent(
            batchID.uuidString,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: batchURL,
            withIntermediateDirectories: true
        )
        let batch = ShareBatch(
            id: batchID,
            createdAtUtc: Date(),
            items: [
                ShareBatchItem(
                    id: UUID(),
                    kind: .text,
                    text: "hello",
                    fileName: nil,
                    relativePath: nil,
                    mediaType: "text/plain"
                )
            ]
        )
        try FerryJSON.encoder().encode(batch).write(
            to: SharedStaging.manifestURL(in: batchURL)
        )
        let runner = ShareUploadRunner(
            containerURL: root,
            owner: "extension"
        )

        let result = await runner.processBatch(
            at: batchURL,
            allowRelay: { false }
        )

        XCTAssertEqual(result.pending, 1)
        XCTAssertFalse(result.unauthorized)
        let persisted = ShareBatchProgressStore.read(
            batchURL: batchURL,
            batch: batch
        )
        XCTAssertEqual(persisted.items[0].phase, .pending)
        XCTAssertEqual(
            persisted.items[0].error,
            "打开 Ferry 完成配对"
        )
    }

    func testShareRunnerSkipsBatchOwnedByActiveLease() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let batchID = UUID()
        let batchURL = SharedStaging.pendingRootURL(in: root)
            .appendingPathComponent(batchID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: batchURL,
            withIntermediateDirectories: true
        )
        let batch = ShareBatch(
            id: batchID,
            createdAtUtc: Date(),
            items: [
                ShareBatchItem(
                    id: UUID(),
                    kind: .text,
                    text: "busy",
                    fileName: nil,
                    relativePath: nil,
                    mediaType: "text/plain"
                )
            ]
        )
        try FerryJSON.encoder().encode(batch).write(
            to: SharedStaging.manifestURL(in: batchURL)
        )
        let lease = try XCTUnwrap(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "extension"
            )
        )
        _ = try ShareBatchProgressStore.initialize(
            batchURL: batchURL,
            batch: batch,
            lease: lease
        )
        let runner = ShareUploadRunner(
            containerURL: root,
            owner: "host"
        )

        let result = await runner.processPendingBatches(
            allowRelay: { true }
        )

        XCTAssertEqual(result.busy, 1)
        XCTAssertEqual(
            ShareBatchProgressStore.read(
                batchURL: batchURL,
                batch: batch
            ).items.first?.phase,
            .pending
        )
    }

    func testLegacyShareManifestDecodesWithoutFileMetadata() throws {
        let json = """
        {
          "id": "6C1F1D22-4B2D-4BC7-9B5B-207E884B3F58",
          "createdAtUtc": "2026-12-17T07:28:49.1234567Z",
          "items": [
            {
              "id": "A4980A3C-34E0-4ABE-9A5E-32D2D29D5966",
              "kind": "video",
              "text": null,
              "fileName": "clip.mov",
              "relativePath": "Files/clip.mov",
              "mediaType": "video/quicktime"
            }
          ]
        }
        """
        let batch = try FerryJSON.decoder().decode(
            ShareBatch.self,
            from: Data(json.utf8)
        )
        XCTAssertEqual(batch.items.count, 1)
        XCTAssertNil(batch.items[0].fileSize)
        XCTAssertNil(batch.items[0].lastModifiedUtc)
        XCTAssertEqual(batch.items[0].kind, .video)
    }

    func testShareRunnerRemovesBatchAlreadyCompletedByExtension() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let batchID = UUID()
        let batchURL = SharedStaging.pendingRootURL(in: root)
            .appendingPathComponent(batchID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: batchURL,
            withIntermediateDirectories: true
        )
        let item = ShareBatchItem(
            id: UUID(),
            kind: .text,
            text: "done",
            fileName: nil,
            relativePath: nil,
            mediaType: "text/plain"
        )
        let batch = ShareBatch(
            id: batchID,
            createdAtUtc: Date(),
            items: [item]
        )
        try FerryJSON.encoder().encode(batch).write(
            to: SharedStaging.manifestURL(in: batchURL)
        )
        let lease = try XCTUnwrap(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "extension"
            )
        )
        _ = try ShareBatchProgressStore.update(
            batchURL: batchURL,
            batch: batch,
            lease: lease
        ) { progress in
            progress.items[0].phase = .completed
        }
        ShareBatchProgressStore.release(
            batchURL: batchURL,
            lease: lease
        )
        let runner = ShareUploadRunner(
            containerURL: root,
            owner: "host"
        )

        let result = await runner.processBatch(
            at: batchURL,
            allowRelay: { false }
        )

        XCTAssertEqual(result.completed, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: batchURL.path)
        )
    }

    func testLeaseAcquisitionDoesNotRecreateRemovedBatchDirectory() throws {
        let root = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let batchURL = root.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        XCTAssertThrowsError(
            try ShareBatchProgressStore.tryAcquire(
                batchURL: batchURL,
                owner: "host"
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: batchURL.path)
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func decode<T: Decodable>(
        _ name: String,
        using decoder: JSONDecoder
    ) throws -> T {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 {
            root.deleteLastPathComponent()
        }
        let url = root
            .appendingPathComponent("contracts", isDirectory: true)
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent(name)
        return try decoder.decode(T.self, from: Data(contentsOf: url))
    }

    private func sampleCreateFileRequest() -> CreateFileRequest {
        CreateFileRequest(
            direction: .toWindows,
            name: "holiday-original.heic",
            mediaType: "image/heic",
            length: 50_331_648,
            lastModifiedUtc: Date(timeIntervalSince1970: 1_797_422_400),
            sha256: String(repeating: "a", count: 64),
            chunkSize: 33_554_432,
            chunkHashes: [
                String(repeating: "b", count: 64),
                String(repeating: "c", count: 64)
            ]
        )
    }

    private func sampleFileTransfer(
        id: UUID,
        request: CreateFileRequest,
        state: TransferState,
        createdAt: Date,
        sha256: String? = nil,
        chunkHashes: [String]? = nil,
        length: Int64? = nil,
        lastModifiedUtc: Date? = nil
    ) -> FileTransfer {
        FileTransfer(
            id: id,
            direction: request.direction,
            state: state,
            name: request.name,
            mediaType: request.mediaType,
            length: length ?? request.length,
            lastModifiedUtc: lastModifiedUtc ?? request.lastModifiedUtc,
            sha256: sha256 ?? request.sha256,
            chunkSize: request.chunkSize,
            chunkHashes: chunkHashes ?? request.chunkHashes,
            completedChunks: [],
            createdAtUtc: createdAt,
            error: nil
        )
    }
}

private struct LegacyTransferRecord: Codable {
    let name: String
    let delivery: ReceivedDelivery?
}
