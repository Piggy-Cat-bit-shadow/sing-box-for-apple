import Foundation

public extension URL {
    /// Best-effort security-scoped access:
    /// - If `startAccessingSecurityScopedResource()` succeeds, access is relinquished via `stop...` when `body` completes.
    /// - If it fails, `body` still runs (useful for non-security-scoped but otherwise accessible URLs).
    @discardableResult
    func withSecurityScopedAccess<T>(_ body: () throws -> T) rethrows -> T {
        let didStart = startAccessingSecurityScopedResource()
        defer {
            if didStart {
                stopAccessingSecurityScopedResource()
            }
        }
        return try body()
    }

    /// Async best-effort variant of `withSecurityScopedAccess`.
    @discardableResult
    func withSecurityScopedAccess<T>(_ body: () async throws -> T) async rethrows -> T {
        let didStart = startAccessingSecurityScopedResource()
        defer {
            if didStart {
                stopAccessingSecurityScopedResource()
            }
        }
        return try await body()
    }

    /// Required security-scoped access:
    /// - If `startAccessingSecurityScopedResource()` fails, throws `error` and does not run `body`.
    /// - Otherwise, guarantees a balanced `stop...` when `body` completes.
    @discardableResult
    func withRequiredSecurityScopedAccess<T>(
        or error: @autoclosure () -> any Error,
        _ body: () throws -> T
    ) throws -> T {
        guard startAccessingSecurityScopedResource() else {
            throw error()
        }
        defer { stopAccessingSecurityScopedResource() }
        return try body()
    }

    /// Async required variant of `withRequiredSecurityScopedAccess`.
    @discardableResult
    func withRequiredSecurityScopedAccess<T>(
        or error: @autoclosure () -> any Error,
        _ body: () async throws -> T
    ) async throws -> T {
        guard startAccessingSecurityScopedResource() else {
            throw error()
        }
        defer { stopAccessingSecurityScopedResource() }
        return try await body()
    }

    /// Whether this URL is already inside a directory this process owns and can read without a
    /// security scope: the app container on iOS, the temporary directory, and the App Group
    /// directory the app writes profiles into.
    var isInsideAppOwnedDirectory: Bool {
        !ImportedFileStaging.requiresSecurityScopedAccess(for: self, ownedDirectories: appOwnedDirectories)
    }

    /// Reads a file selected by a picker or an editor.
    ///
    /// A document picker asked for a copy returns a file inside the app's container, where
    /// `startAccessingSecurityScopedResource()` legitimately fails because there is no scope to
    /// start. Requiring it there rejected a readable copy. App-owned copies are read directly; an
    /// external URL keeps the required security-scope rule and releases it when `body` completes.
    @discardableResult
    func withRequiredReadAccess<T>(
        or error: @autoclosure () -> any Error,
        _ body: () throws -> T
    ) throws -> T {
        if isInsideAppOwnedDirectory {
            return try body()
        }
        return try withRequiredSecurityScopedAccess(or: error(), body)
    }

    func readDataWithRequiredAccess(or error: @autoclosure () -> any Error) throws -> Data {
        try withRequiredReadAccess(or: error()) { try Data(contentsOf: self) }
    }

    func readStringWithRequiredAccess(or error: @autoclosure () -> any Error) throws -> String {
        try withRequiredReadAccess(or: error()) { try String(contentsOf: self) }
    }

    /// Copies the selected file into a stable app-owned staging location while any needed
    /// security-scoped access is held, and returns the staged URL.
    func stageProfileImport(or error: @autoclosure () -> any Error) throws -> URL {
        let data = try readDataWithRequiredAccess(or: error())
        return try ImportedFileStaging.write(data, sourceFileName: lastPathComponent)
    }

    private var appOwnedDirectories: [URL] {
        #if os(iOS)
            let directories: [URL] = [
                URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                FileManager.default.temporaryDirectory,
                FilePath.sharedDirectory,
            ]
        #else
            let directories: [URL] = [
                FileManager.default.temporaryDirectory,
                FilePath.sharedDirectory,
            ]
        #endif
        // Keep the classification deterministic even though the current roots do not overlap.
        var unique: [URL] = []
        for directory in directories where !unique.contains(where: {
            ImportedFileStaging.isContained(directory, in: $0)
        }) {
            unique.append(directory)
        }
        return unique
    }
}
