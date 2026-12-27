import Foundation

/// Fixed-capacity FIFO ring buffer with O(1) append and monotonic sequence tracking.
/// Eliminates O(n) `insert(at: 0)` shifts and duplicate sequence-log arrays.
struct RingBuffer<Element: Sendable>: Sendable {
    private var storage: [Element?]
    private var head: Int = 0
    private(set) var count: Int = 0
    private(set) var latestSeq: UInt64 = 0
    let capacity: Int

    init(capacity: Int) {
        precondition(capacity > 0, "RingBuffer capacity must be positive")
        self.capacity = capacity
        self.storage = Array(repeating: nil, count: capacity)
    }

    var isEmpty: Bool { count == 0 }

    @discardableResult
    mutating func append(_ element: Element) -> UInt64 {
        storage[head] = element
        head = (head + 1) % capacity
        if count < capacity { count += 1 }
        latestSeq &+= 1
        return latestSeq
    }

    /// Returns newest elements first, optionally bounded to `limit`.
    func newestFirst(limit: Int? = nil) -> [Element] {
        let take = min(count, limit ?? count)
        guard take > 0 else { return [] }
        var out: [Element] = []
        out.reserveCapacity(take)
        for offset in 1...take {
            let idx = (head - offset + capacity) % capacity
            if let value = storage[idx] {
                out.append(value)
            }
        }
        return out
    }

    /// Returns elements appended strictly after `sinceSeq` in chronological (oldest-first) order.
    func delta(sinceSeq: UInt64) -> [Element] {
        guard latestSeq > sinceSeq else { return [] }
        let missing = Int(min(UInt64(count), latestSeq - sinceSeq))
        guard missing > 0 else { return [] }
        var out: [Element] = []
        out.reserveCapacity(missing)
        for offset in stride(from: missing, through: 1, by: -1) {
            let idx = (head - offset + capacity) % capacity
            if let value = storage[idx] {
                out.append(value)
            }
        }
        return out
    }

    mutating func removeAll(where shouldBeRemoved: (Element) -> Bool) {
        guard count > 0 else { return }
        let kept = newestFirst().reversed().filter { !shouldBeRemoved($0) }
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
        for item in kept {
            storage[head] = item
            head = (head + 1) % capacity
            count += 1
        }
    }

    mutating func clear() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
    }
}

/// Bitmask of state domains mutated since the last coalesced UI flush.
/// Allows AppKit controllers to skip unrelated view reloads (e.g. sidebar rebuilds on console ticks).
struct StoreDirtyFlags: OptionSet, Sendable {
    let rawValue: UInt16

    static let tabs    = Self(rawValue: 1 << 0)
    static let space   = Self(rawValue: 1 << 1)
    static let shield  = Self(rawValue: 1 << 2)
    static let agents  = Self(rawValue: 1 << 3)
    static let logs      = Self(rawValue: 1 << 4)
    static let handoff   = Self(rawValue: 1 << 5)
    static let downloads = Self(rawValue: 1 << 6)
    static let theme     = Self(rawValue: 1 << 7)
    static let data      = Self(rawValue: 1 << 8)
    static let bookmarks = Self(rawValue: 1 << 9)
    static let history   = Self(rawValue: 1 << 10)

    static let all: Self = [.tabs, .space, .shield, .agents, .logs, .handoff, .downloads, .theme, .data, .bookmarks, .history]
}
