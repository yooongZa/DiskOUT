import Foundation

/// Each case has an independent seed. DISKOUT_PROPERTY_SEED replays that one case.
struct HistoryInput: RandomNumberGenerator {
    let seed: UInt64
    private var state: UInt64

    init(seed: UInt64) {
        self.seed = seed
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var word = state
        word = (word ^ (word >> 30)) &* 0xbf58476d1ce4e5b9
        word = (word ^ (word >> 27)) &* 0x94d049bb133111eb
        return word ^ (word >> 31)
    }

    mutating func index(_ count: Int) -> Int { Int(next() % UInt64(count)) }
    mutating func bit() -> Bool { index(2) == 1 }

    func require(_ ok: Bool, _ message: @autoclosure () -> String,
                 file: StaticString = #fileID, line: UInt = #line) {
        guard ok else {
            fputs("FAIL \(file):\(line) DISKOUT_PROPERTY_SEED=\(seed) \(message())\n", stderr)
            exit(1)
        }
    }

    /// For short traces try subsequences in increasing length, preserving delivery order.
    /// Each replay starts with fresh state; the first failure is a shortest failing subsequence.
    func checkTrace<Event>(_ events: [Event], named name: String, passes: ([Event]) -> Bool) {
        guard !passes(events) else { return }
        precondition(events.count <= 12)
        for length in 0...events.count {
            for mask in 0..<(1 << events.count) where mask.nonzeroBitCount == length {
                let trace = events.indices.filter { mask & (1 << $0) != 0 }.map { events[$0] }
                require(passes(trace), "\(name) minimal trace=\(trace)")
            }
        }
        require(false, "\(name) inconsistent replay: \(events)")
    }
}

@main
enum HistoryProperties {
    static func main() {
        let seeds: [UInt64]
        if let raw = ProcessInfo.processInfo.environment["DISKOUT_PROPERTY_SEED"] {
            guard let seed = UInt64(raw) else {
                fputs("DISKOUT_PROPERTY_SEED requires an unsigned decimal integer\n", stderr)
                exit(2)
            }
            seeds = [seed]
        } else {
            seeds = Array(0..<256)
        }
        for seed in seeds {
            var input = HistoryInput(seed: seed)
            diskProperties(&input)
            presentationProperties(&input)
        }
        print("DiskOUT history properties passed for \(seeds.count) seed(s)")
    }
}
