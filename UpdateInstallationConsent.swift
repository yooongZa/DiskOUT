import Foundation

/// Consent belongs to one update presentation and never survives cancellation or relaunch.
struct UpdateInstallationConsent {
    private(set) var session: UUID?
    private var requestedInstall = false
    // Sparkle's ready callback has no presentation ID. After overlapping presentations, use
    // Sparkle's confirmation UI for every ready callback until the driver dismisses the session.
    private var overlappingPresentations = false

    mutating func begin() -> UUID {
        let token = UUID()
        if session != nil { overlappingPresentations = true }
        session = token
        requestedInstall = false
        return token
    }

    mutating func record(install: Bool, for token: UUID) {
        guard session == token else { return }
        requestedInstall = install
    }

    mutating func invalidate(session token: UUID? = nil) {
        if let token, session != token { return }
        if token == nil { overlappingPresentations = false }
        session = nil
        requestedInstall = false
    }

    mutating func consumeInstallRequest() -> Bool {
        guard !overlappingPresentations else { return false }
        let shouldInstall = session != nil && requestedInstall
        invalidate()
        return shouldInstall
    }
}
