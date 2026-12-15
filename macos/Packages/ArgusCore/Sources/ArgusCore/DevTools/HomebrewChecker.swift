import Foundation

/// One outdated Homebrew formula or cask.
public struct OutdatedPackage: Sendable, Equatable, Codable {
    public var name: String
    public var installedVersion: String
    public var currentVersion: String

    public init(name: String, installedVersion: String, currentVersion: String) {
        self.name = name
        self.installedVersion = installedVersion
        self.currentVersion = currentVersion
    }
}

/// Checks for outdated Homebrew packages via the local `brew` CLI (no private APIs).
public struct HomebrewChecker: Sendable {
    public init() {}

    /// Outdated formulas/casks. TODO(M3): Implement — run `brew outdated --json=v2`
    /// (Foundation Subprocess or Process), decode the JSON report into
    /// `[OutdatedPackage]`, cache the result, and refresh only on a user-triggered
    /// request (never auto-spam `brew` — it is slow). Surface in the popover and
    /// dashboard "Updates" tab.
    public func outdatedPackages() async throws -> [OutdatedPackage] {
        return []
    }
}
