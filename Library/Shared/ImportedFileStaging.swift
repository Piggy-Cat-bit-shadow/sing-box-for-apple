import Foundation

/// File-system side of importing a profile from a document the user picked.
///
/// `UIDocumentPickerViewController(forOpeningContentTypes:asCopy: true)` hands the app a copy, but
/// that copy lives in a temporary provider-owned location whose lifetime the picker controls. The
/// editor opens in a separate step and may save seconds later, and the selected file can be a
/// provider document (iCloud Drive, On My iPhone, a third-party provider) rather than a local file.
/// This type takes an app-owned copy before the selection is handed to the editor, so the later
/// read never depends on the picker URL or on a security scope having stayed open.
public enum ImportedFileStaging {
    public static let directoryName = "ProfileImports"

    /// A save may still be reading the previous staged copy while a replacement selection finishes.
    /// In that case the replaced copy must stay on disk until the save has completed.
    public static func shouldDeferReplacedCleanup(isSaving: Bool) -> Bool {
        isSaving
    }

    public static func stagingRoot(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> URL {
        temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Writes one staged copy under a fresh per-selection directory and returns its URL.
    ///
    /// The source name is preserved (so the editor shows the same file name) after reducing it to
    /// its last path component. A failed write removes the fresh directory, so a retry starts from
    /// an empty state.
    @discardableResult
    public static func write(
        _ data: Data,
        sourceFileName: String,
        root: URL = ImportedFileStaging.stagingRoot()
    ) throws -> URL {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = directory.appendingPathComponent(safeFileName(sourceFileName))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// Whether `url` is the kind of per-selection copy this type writes.
    public static func isStagedFile(_ url: URL, root: URL = ImportedFileStaging.stagingRoot()) -> Bool {
        isContained(url, in: root)
    }

    /// Whether `url` already lies under one of the directories the app owns and can read without a
    /// security scope. Path components are compared, so a sibling such as `ProfileImports-other`
    /// cannot pass a prefix check and `/var` vs `/private/var` is normalized by the same call.
    public static func requiresSecurityScopedAccess(for url: URL, ownedDirectories: [URL]) -> Bool {
        !ownedDirectories.contains { isContained(url, in: $0) }
    }

    /// Removes only the per-selection directory this type created; a URL outside the staging root,
    /// the root itself, or an arbitrary file is left untouched.
    public static func removeStagedFile(at url: URL?, root: URL = ImportedFileStaging.stagingRoot()) {
        guard let url else { return }
        let file = url.standardizedFileURL
        let directory = file.deletingLastPathComponent()
        let parent = directory.deletingLastPathComponent()
        let normalizedRoot = root.standardizedFileURL
        guard samePath(parent, normalizedRoot), !samePath(directory, normalizedRoot) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    public static func isContained(_ url: URL, in directory: URL) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = directory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return target.count >= base.count && Array(target.prefix(base.count)) == base
    }

    private static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            == rhs.standardizedFileURL.resolvingSymlinksInPath().pathComponents
    }

    private static func safeFileName(_ name: String) -> String {
        let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        if leaf.isEmpty || leaf == "." || leaf == ".." {
            return "imported-profile"
        }
        return leaf
    }
}
