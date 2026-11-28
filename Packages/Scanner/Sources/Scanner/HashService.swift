import Foundation
import CryptoKit

/// SHA-256 hashing of files via streamed `FileHandle.read(upToCount:)` so we never
/// load whole files into memory. CryptoKit is hardware-accelerated on Apple Silicon
/// (~2 GB/s); we're disk-bound long before CPU-bound.
public enum HashService {
    /// Default first-block size for the prefilter pass. 64 KB is a starting
    /// point that has not been tuned against real-world file sets.
    public static let defaultFirstBlockBytes: Int = 64 * 1024
    public static let streamingChunkBytes: Int = 1024 * 1024

    /// Hash only the first `blockBytes` of a file. Used as the prefilter in the
    /// three-pass duplicate-detection pipeline — cheap discriminator against most
    /// false positives from the size-only bucket.
    public static func firstBlockHash(
        of url: URL,
        blockBytes: Int = defaultFirstBlockBytes
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let chunk = try handle.read(upToCount: blockBytes) ?? Data()
        return Data(SHA256.hash(data: chunk))
    }

    /// Full-file SHA-256 via streamed chunks. Never holds the whole file in memory.
    public static func fullHash(
        of url: URL,
        chunkBytes: Int = streamingChunkBytes
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Capture any mid-read error so we can rethrow it after the loop. Previously this
        // was swallowed (`catch { return false }`), making a truncated/failed read
        // indistinguishable from a clean EOF — the caller would receive a digest computed
        // over partial data. Rethrowing lets DuplicateDetector's catch record a HashFailure.
        var readError: (any Error)?
        while autoreleasepool(invoking: {
            do {
                if let chunk = try handle.read(upToCount: chunkBytes), !chunk.isEmpty {
                    hasher.update(data: chunk)
                    return true
                }
                return false // clean EOF
            } catch {
                readError = error
                return false // stop the loop; the captured error is rethrown below
            }
        }) {}
        if let readError { throw readError }
        return Data(hasher.finalize())
    }
}
