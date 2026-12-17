import Foundation

public enum IncomingChunkValidator {
    public static func validateAndInstall(
        incoming: URL,
        destination: URL,
        expectedLength: Int,
        expectedSHA256: String
    ) throws {
        do {
            try FileFingerprintBuilder.verify(
                fileAt: incoming,
                expectedLength: Int64(expectedLength),
                expectedSHA256: expectedSHA256
            )
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: incoming, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
