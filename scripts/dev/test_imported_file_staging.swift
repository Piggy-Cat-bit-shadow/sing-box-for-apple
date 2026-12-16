import Foundation

/// Executable checks for `Library/Shared/ImportedFileStaging.swift`.
///
/// Compile the real source with this harness (no symlinks or package description needed):
///
///     swiftc Library/Shared/ImportedFileStaging.swift scripts/dev/test_imported_file_staging.swift \
///         -o /tmp/imported-file-staging-tests && /tmp/imported-file-staging-tests
@main
struct ImportedFileStagingTests {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(
            "jiejiebox-imported-file-staging-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? fm.removeItem(at: base) }
        let root = ImportedFileStaging.stagingRoot(in: base)

        // A staged copy keeps the provider file name and bytes, and lives under the staging root.
        let payload = Data("{\"outbounds\":[]}".utf8)
        let first = try ImportedFileStaging.write(payload, sourceFileName: "config.json", root: root)
        let firstData = try Data(contentsOf: first)
        precondition(fm.fileExists(atPath: first.path))
        precondition(firstData == payload, "staged bytes differ from the selection")
        precondition(first.lastPathComponent == "config.json")
        precondition(ImportedFileStaging.isStagedFile(first, root: root))

        // A name with path separators is reduced to a leaf, never escaping the per-selection dir.
        let second = try ImportedFileStaging.write(
            Data("second".utf8),
            sourceFileName: "../../outside/evil.json",
            root: root
        )
        precondition(second.lastPathComponent == "evil.json")
        precondition(ImportedFileStaging.isContained(second, in: root))
        precondition(second.path.hasPrefix(root.standardizedFileURL.path))

        // A sibling whose name shares the root's prefix is not inside it.
        let sibling = base
            .appendingPathComponent("ProfileImports-other", isDirectory: true)
            .appendingPathComponent("x")
        precondition(!ImportedFileStaging.isContained(sibling, in: root))

        // Classification: app-owned roots need no security scope; an external file still does.
        let external = base.appendingPathComponent("outside.json")
        try Data("keep".utf8).write(to: external)
        precondition(!ImportedFileStaging.requiresSecurityScopedAccess(for: second, ownedDirectories: [root]))
        precondition(ImportedFileStaging.requiresSecurityScopedAccess(for: external, ownedDirectories: [root]))

        // Cleanup removes only the staged per-selection directory and never an outside file/root.
        ImportedFileStaging.removeStagedFile(at: external, root: root)
        precondition(fm.fileExists(atPath: external.path), "cleanup removed a file outside staging")
        ImportedFileStaging.removeStagedFile(at: first, root: root)
        precondition(!fm.fileExists(atPath: first.path))
        precondition(fm.fileExists(atPath: second.path))
        precondition(fm.fileExists(atPath: root.path), "cleanup removed the staging root")
        ImportedFileStaging.removeStagedFile(at: root, root: root)
        precondition(fm.fileExists(atPath: root.path), "cleanup removed the staging root itself")

        // Save captured A, then a replacement B finishes while the save is still running:
        // A must remain readable until the save completes, even though B is now current.
        let stagedA = try ImportedFileStaging.write(Data("A".utf8), sourceFileName: "A.json", root: root)
        let stagedB = try ImportedFileStaging.write(Data("B".utf8), sourceFileName: "B.json", root: root)
        let saveCapturedA = stagedA
        let shouldDeferReplacementRemoval = ImportedFileStaging.shouldDeferReplacedCleanup(isSaving: true)
        precondition(shouldDeferReplacementRemoval)
        if !shouldDeferReplacementRemoval {
            ImportedFileStaging.removeStagedFile(at: saveCapturedA, root: root)
        }
        let savedData = try Data(contentsOf: saveCapturedA)
        precondition(savedData == Data("A".utf8),
                     "replacement cleanup deleted the file a save had captured")
        ImportedFileStaging.removeStagedFile(at: saveCapturedA, root: root)
        precondition(!fm.fileExists(atPath: saveCapturedA.path))
        precondition(fm.fileExists(atPath: stagedB.path))
        ImportedFileStaging.removeStagedFile(at: stagedB, root: root)

        print("PASS ImportedFileStaging: 7 checks")
    }
}
