import Foundation
import Synchronization

/// 单生产单消费（SPSC）无锁 Float32 环形缓冲（容量为 2 的幂）。
/// 适用于 CoreAudio 回调线程与 DSP 实时处理线程之间零锁传递音频帧。
public final class LockFreeRingBuffer: @unchecked Sendable {
    public let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    public init(powerOfTwoCapacity capacity: Int) {
        precondition(capacity > 0 && (capacity & (capacity - 1)) == 0, "容量必须为 2 的幂")
        self.capacity = capacity
        mask = capacity - 1
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    public var availableToRead: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        return max(0, w - r)
    }

    public var availableToWrite: Int {
        max(0, capacity - availableToRead)
    }

    @discardableResult
    public func write(_ source: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let free = max(0, capacity - (w - r))
        let toWrite = min(count, free)
        guard toWrite > 0 else { return 0 }

        let start = w & mask
        let firstPart = min(toWrite, capacity - start)
        storage.advanced(by: start).update(from: source, count: firstPart)
        if firstPart < toWrite {
            storage.update(from: source.advanced(by: firstPart), count: toWrite - firstPart)
        }
        writeIndex.store(w + toWrite, ordering: .releasing)
        return toWrite
    }

    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        let avail = max(0, w - r)
        let toRead = min(count, avail)
        guard toRead > 0 else { return 0 }

        let start = r & mask
        let firstPart = min(toRead, capacity - start)
        destination.update(from: storage.advanced(by: start), count: firstPart)
        if firstPart < toRead {
            destination.advanced(by: firstPart).update(from: storage, count: toRead - firstPart)
        }
        readIndex.store(r + toRead, ordering: .releasing)
        return toRead
    }

    public func readOne() -> Float? {
        var value: Float = 0
        return read(into: &value, count: 1) == 1 ? value : nil
    }

    public func drop(count: Int) {
        guard count > 0 else { return }
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        let skipped = min(count, max(0, w - r))
        readIndex.store(r + skipped, ordering: .releasing)
    }

    public func reset() {
        let w = writeIndex.load(ordering: .acquiring)
        readIndex.store(w, ordering: .releasing)
    }
}
