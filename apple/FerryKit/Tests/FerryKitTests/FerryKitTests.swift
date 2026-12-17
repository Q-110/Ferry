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
        XCTAssertEqual(hiddenState.staleID, snapshotA)
        XCTAssertNil(hiddenState.visibleID)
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
