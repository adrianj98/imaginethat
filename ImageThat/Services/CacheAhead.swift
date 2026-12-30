import Foundation

/// Fills the network cache with the rest of the video being watched. The
/// player only reads a minute or so ahead, and the cache only keeps what is
/// read, so without this a long video is never stored whole.
public enum CacheAhead {
    /// Filling stops when the disk has less than this left.
    public static let minFreeDisk: Int64 = 20 << 30

    /// Cached pieces end on ciphertext offsets, which don't map exactly to
    /// plaintext ones; reading slightly past the edge lands in the next piece.
    private static let nudge: Int64 = 64 << 10

    /// Where the first uncached part at or after `position` starts, as
    /// fractions of the file; nil when everything from there on is held.
    public static func nextGap(in ranges: [ClosedRange<Double>], from position: Double) -> Double? {
        var at = min(max(position, 0), 1)
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound })
        where range.lowerBound <= at && range.upperBound > at {
            at = range.upperBound
        }
        return at < 1 ? at : nil
    }

    /// How much of the file `ranges` holds, 0...1.
    public static func heldFraction(_ ranges: [ClosedRange<Double>]) -> Double {
        min(1, ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound })
    }

    /// Whether a file this big can be kept without pushing most other files,
    /// or itself, out of the cache, or filling the disk.
    public static func hasRoom(fileSize: Int64) -> Bool {
        let limit = GocryptfsNetworkCache.maxBytes
        if limit > 0, fileSize > limit / 2 { return false }
        let values = try? GocryptfsNetworkCache.directory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return false }
        return free > minFreeDisk
    }

    /// Has the engine fetch the piece of the file at `position`: it reads the
    /// network in pieces of several MB, so asking for one byte stores the
    /// whole piece. Returns false when that stored nothing new, as for a vault
    /// on a local disk. Blocks on the network.
    static func fetchPiece(_ bridge: GocryptfsBridge, path: String, at position: Double) throws -> Bool {
        let size = try bridge.fileSize(path: path)
        guard size > 0 else { return false }
        let offset = min(Int64(position * Double(size)) + nudge, size - 1)
        _ = try bridge.readRange(path: path, offset: offset, length: 1)
        guard let gap = nextGap(in: bridge.cachedRanges(path: path), from: position) else { return true }
        return gap > position
    }
}
