import Foundation

/// Notification targets belong to one app session and one physical appearance, never a path alone.
struct ManualDiskIdentity: Codable, Equatable, Sendable {
    let session: UUID
    let wholeDiskBSD: String
    let generation: UInt64
    let mediaRegistryEntryID: UInt64

    func matches(_ current: ManualDiskIdentity?) -> Bool { self == current }
}

/// Captured from the original Eject All request, never reconstructed from a display name.
struct ManualEjectRetryTarget: Equatable, Sendable {
    let path: String
    let name: String
    let identity: ManualDiskIdentity
    let mountedVolumeBSDs: Set<String>

    func matches(_ current: ManualDiskIdentity?, mountedVolumeBSDs currentVolumes: Set<String>) -> Bool {
        identity.matches(current) && mountedVolumeBSDs == currentVolumes
    }
}

/// A command owns its reservation through confirmation dialogs and real OS completion.
final class ManualDiskCommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: UUID?

    func reserve() -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard owner == nil else { return nil }
        let token = UUID()
        owner = token
        return token
    }

    func release(_ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        if owner == token { owner = nil }
    }

    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return owner != nil
    }
}

enum ManualDiskOutcome: Equatable, Sendable {
    case pending, ejected, forced, mounted, absent, reselect, canceled, failed

    var title: String {
        switch self {
        case .pending: return String(localized: "Waiting for macOS…")
        case .ejected: return String(localized: "Ejected")
        case .forced: return String(localized: "Ejected with force")
        case .mounted: return String(localized: "Mounted")
        case .absent: return String(localized: "Disk is no longer mounted")
        case .reselect: return String(localized: "Select the disk again")
        case .canceled: return String(localized: "Eject canceled")
        case .failed: return String(localized: "Disk operation failed")
        }
    }
    var succeeded: Bool { self == .ejected || self == .forced || self == .mounted }
}

/// Late OS evidence may settle a timeout; a stale waiter must never overwrite that evidence.
final class ManualDiskResultLedger: @unchecked Sendable {
    struct Entry: Equatable {
        let name: String
        let outcome: ManualDiskOutcome
    }
    /// Derive all parts of a presentation from a single read, even if callbacks are still arriving.
    struct Summary {
        let entries: [Entry]

        var pending: [String] { names(with: .pending) }
        var forced: [String] { names(with: .forced) }
        var failed: [String] { names(with: .failed) }
        var reselect: [String] { names(with: .reselect) }
        var succeeded: [String] { entries.filter { $0.outcome.succeeded }.map(\.name) }

        private func names(with outcome: ManualDiskOutcome) -> [String] {
            entries.filter { $0.outcome == outcome }.map(\.name)
        }

        var title: String {
            let outcomes = entries.map(\.outcome)
            if outcomes.contains(.pending) { return ManualDiskOutcome.pending.title }
            if outcomes.contains(.failed) {
                return outcomes.contains(where: \.succeeded)
                    ? String(localized: "Some disk operations failed") : ManualDiskOutcome.failed.title
            }
            for outcome in [ManualDiskOutcome.reselect, .forced, .ejected, .mounted, .absent, .canceled] where outcomes.contains(outcome) {
                return outcome.title
            }
            return String(localized: "No disk operation performed")
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var ejectTargets: [String: ManualEjectRetryTarget] = [:]
    private let onChange: ((ManualDiskResultLedger) -> Void)?

    init(onChange: ((ManualDiskResultLedger) -> Void)? = nil) {
        self.onChange = onChange
    }

    func rememberEjectTarget(_ target: ManualEjectRetryTarget) {
        lock.lock(); defer { lock.unlock() }
        ejectTargets[target.path] = target
    }

    /// Re-evaluate after late callbacks. Pending requests and unidentified failures cannot retry.
    var failedEjectTargets: [ManualEjectRetryTarget] {
        lock.lock(); defer { lock.unlock() }
        guard !entries.values.contains(where: { $0.outcome == .pending }) else { return [] }
        return ejectTargets.values.filter { entries[$0.path]?.outcome == .failed }
            .sorted { $0.path < $1.path }
    }

    func record(key: String, name: String, outcome: ManualDiskOutcome) {
        let entry = Entry(name: name, outcome: outcome)
        lock.lock()
        if let previous = entries[key],
           previous == entry
            || (previous.outcome.succeeded && !(previous.outcome == .ejected && outcome == .forced))
            || (outcome == .pending && previous.outcome != .pending) {
            lock.unlock()
            return
        }
        entries[key] = entry
        lock.unlock()
        onChange?(self)
    }

    var snapshot: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.sorted { $0.key < $1.key }.map(\.value)
    }

    var summary: Summary { Summary(entries: snapshot) }
    var title: String { summary.title }
}
