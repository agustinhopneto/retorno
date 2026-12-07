import Foundation
import Synchronization

/// Lock-free single-producer / single-consumer ring buffer of interleaved stereo Float frames.
/// The input callback writes, the output callback reads; neither allocates or locks.
final class StereoRingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeCount = Atomic<Int>(0)
    private let readCount = Atomic<Int>(0)

    init(minimumFrames: Int) {
        var size = 1
        while size < minimumFrames { size <<= 1 }
        capacity = size
        mask = size - 1
        storage = .allocate(capacity: size * 2)
        storage.initialize(repeating: 0, count: size * 2)
    }

    deinit { storage.deallocate() }

    var availableFrames: Int {
        writeCount.load(ordering: .acquiring) - readCount.load(ordering: .acquiring)
    }

    /// Writes up to `frames` frames; frames that do not fit are dropped.
    func write(_ source: UnsafePointer<Float>, frames: Int) {
        let written = writeCount.load(ordering: .relaxed)
        let read = readCount.load(ordering: .acquiring)
        let count = min(frames, capacity - (written - read))
        guard count > 0 else { return }
        let start = written & mask
        let first = min(count, capacity - start)
        (storage + start * 2).update(from: source, count: first * 2)
        if count > first {
            storage.update(from: source + first * 2, count: (count - first) * 2)
        }
        writeCount.store(written + count, ordering: .releasing)
    }

    /// Reads up to `frames` frames and returns how many were read.
    func read(into destination: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let read = readCount.load(ordering: .relaxed)
        let written = writeCount.load(ordering: .acquiring)
        let count = min(frames, written - read)
        guard count > 0 else { return 0 }
        let start = read & mask
        let first = min(count, capacity - start)
        destination.update(from: storage + start * 2, count: first * 2)
        if count > first {
            (destination + first * 2).update(from: storage, count: (count - first) * 2)
        }
        readCount.store(read + count, ordering: .releasing)
        return count
    }

    /// Drops frames from the read side. Consumer only.
    func skip(frames: Int) {
        let read = readCount.load(ordering: .relaxed)
        let written = writeCount.load(ordering: .acquiring)
        readCount.store(read + min(frames, written - read), ordering: .releasing)
    }

    /// Only call while neither callback is running.
    func reset() {
        writeCount.store(0, ordering: .relaxed)
        readCount.store(0, ordering: .relaxed)
    }
}
