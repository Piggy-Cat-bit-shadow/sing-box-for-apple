import Foundation

public struct PowerReportMetadata: Codable, Sendable {
    public var source: String?
    public var bundleIdentifier: String?
    public var processName: String?
    public var processPath: String?
    public var startedAt: String?
    public var appVersion: String?
    public var appMarketingVersion: String?
    public var coreVersion: String?
    public var goVersion: String?
    public var deviceOrigin: String?
}

public enum PowerReportState: String, Sendable {
    case complete
    case incompleteArchive
    case incompleteDraft
    case unarchivedDraft

    public var isComplete: Bool { self == .complete }

    public var displayName: String {
        switch self {
        case .complete:
            return String(localized: "Complete")
        case .incompleteArchive:
            return String(localized: "Incomplete Report")
        case .incompleteDraft:
            return String(localized: "Incomplete Draft")
        case .unarchivedDraft:
            return String(localized: "Unarchived Draft")
        }
    }
}

public enum PowerReportArchive {
    static let timelineFileName = "timeline.jsonl"
    static let eventsFileName = "events.jsonl"
    static let completionMarkerFileName = "report.complete"
    static let incompleteDraftPrefix = "power_draft.incomplete-"
    static let unarchivedDraftPrefix = "power_draft.unarchived-"
    public static let reportStatusFileName = "report.status.json"
    public static let maxPreviewBytes: UInt64 = 2 * 1024 * 1024
    private static let previewHeadBudget: UInt64 = maxPreviewBytes / 4
    private static let previewMarkerReserve: UInt64 = 4096

    static var reportsDirectory: URL {
        FilePath.workingDirectory.appendingPathComponent("power_reports", isDirectory: true)
    }

    /// Normal archives are children of the one `power_reports` container. Go's recovery instead
    /// renames the whole `power_draft` directory to a `power_draft.incomplete-*` (or
    /// `.unarchived-*`) sibling: its `metadata.json`, `events.jsonl` and `timeline.jsonl` are
    /// direct children, so the quarantine directory ITSELF is the report. Enumerating it as a
    /// container would filter every real report file out as "not a directory".
    static func artifactURLs() -> [(url: URL, state: PowerReportState)] {
        let fileManager = FileManager.default
        let parent = reportsDirectory.deletingLastPathComponent()
        var artifacts: [(url: URL, state: PowerReportState)] = []
        let siblings = (try? fileManager.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )) ?? []
        for url in siblings {
            guard quarantineState(forDirectoryName: url.lastPathComponent) != nil,
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else {
                continue
            }
            artifacts.append((url, state(for: url)))
        }
        let archived = (try? fileManager.contentsOfDirectory(
            at: reportsDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )) ?? []
        for url in archived {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            artifacts.append((url, state(for: url)))
        }
        return artifacts
    }

    static func quarantineState(forDirectoryName name: String) -> PowerReportState? {
        if name.hasPrefix(incompleteDraftPrefix) { return .incompleteDraft }
        if name.hasPrefix(unarchivedDraftPrefix) { return .unarchivedDraft }
        return nil
    }

    /// Derived from the actual completion marker: the directory name is never the completeness
    /// proof. Quarantined names only say where Go's recovery put the directory.
    static func state(for artifactURL: URL) -> PowerReportState {
        let marker = artifactURL.appendingPathComponent(completionMarkerFileName)
        let complete = FileManager.default.fileExists(atPath: marker.path)
        if quarantineState(forDirectoryName: artifactURL.lastPathComponent) != nil {
            return complete ? .unarchivedDraft : .incompleteDraft
        }
        return complete ? .complete : .incompleteArchive
    }

    static func removeAllArtifacts() {
        for artifact in artifactURLs() {
            try? FileManager.default.removeItem(at: artifact.url)
        }
    }

    /// Offline-reader annotation matching the desktop reader's `report.status.json` fields.
    /// `complete` and `hasCompletionMarker` are facts about the real completion marker; this
    /// document is never a completion marker and is never written into the report directory.
    public struct PowerReportStatusDocument: Codable, Equatable, Sendable {
        public let name: String
        public let complete: Bool
        public let hasCompletionMarker: Bool
        public let inQuarantine: Bool
        public let state: String
        public let message: String
    }

    /// nil for a complete canonical archive (no annotation needed). A canonical directory missing
    /// its marker and both quarantine families get an explicit status; only an explicit
    /// `complete=false,hasCompletionMarker=false` document lets the reader accept a missing JSONL
    /// member or a partial trailing record. Nothing here writes `report.complete`.
    static func statusDocument(for artifactURL: URL) -> PowerReportStatusDocument? {
        let name = artifactURL.lastPathComponent
        switch state(for: artifactURL) {
        case .complete:
            return nil
        case .incompleteDraft:
            return PowerReportStatusDocument(
                name: name, complete: false, hasCompletionMarker: false, inQuarantine: true,
                state: "incompleteDraft",
                message: "recording is incomplete: no report.complete marker; preserved data is a trusted prefix only"
            )
        case .unarchivedDraft:
            return PowerReportStatusDocument(
                name: name, complete: true, hasCompletionMarker: true, inQuarantine: true,
                state: "unarchivedComplete",
                message: "recording is complete but its canonical archive could not be created"
            )
        case .incompleteArchive:
            return PowerReportStatusDocument(
                name: name, complete: false, hasCompletionMarker: false, inQuarantine: false,
                state: "missingCompletionMarker",
                message: "report directory has no report.complete marker"
            )
        }
    }

    /// Stages the exact directory an export zips. The source is never touched: imports/filters
    /// and the status annotation exist only in the copy. The live ZIP path (Tools and Hako both
    /// call `createReportZip`) uses this, so a quarantined directory's direct files survive and
    /// the offline reader can recognise the incomplete draft.
    ///
    /// `createReportZip` is shared with OOM and crash report exports. Only a Power Report export
    /// may include a Power draft status document: pass `includePowerReportStatus: true` only from
    /// the Power path. OOM/crash directories have no `report.complete` either, so deriving this
    /// from the directory alone would label them as incomplete Power drafts.
    ///
    /// This is public because `createReportZip` lives in the ApplicationLibrary module, while
    /// this archive type is in the Library module.
    @discardableResult
    public static func prepareExportStaging(reportID: String,
                                            fileURL: URL,
                                            cacheSubdirectory: String,
                                            includeConfig: Bool,
                                            includeLog: Bool,
                                            includePowerReportStatus: Bool) throws -> URL
    {
        let fileManager = FileManager.default
        let tempDir = FilePath.cacheDirectory.appendingPathComponent(cacheSubdirectory, isDirectory: true)
        try? fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let strippedURL = tempDir.appendingPathComponent(reportID, isDirectory: true)
        try? fileManager.removeItem(at: strippedURL)
        try fileManager.copyItem(at: fileURL, to: strippedURL)
        try? fileManager.removeItem(at: strippedURL.appendingPathComponent(ReportArchive.readMarkerFileName))
        if !includeConfig {
            try? fileManager.removeItem(at: strippedURL.appendingPathComponent(ReportArchive.configFileName))
        }
        if !includeLog {
            try? fileManager.removeItem(at: strippedURL.appendingPathComponent(ReportArchive.goLogFileName))
            try? fileManager.removeItem(at: strippedURL.appendingPathComponent(ReportArchive.nativeLogFileName))
        }
        let statusURL = strippedURL.appendingPathComponent(reportStatusFileName)
        try? fileManager.removeItem(at: statusURL)
        if includePowerReportStatus, let status = statusDocument(for: fileURL) {
            var data = try JSONEncoder().encode(status)
            data.append(0x0A)
            try data.write(to: statusURL, options: .atomic)
        }
        return strippedURL
    }

    /// Readable preview for any report text file. Small files are returned unchanged. Larger files
    /// keep a bounded complete-line head (including the startup baseline) and complete trailing
    /// lines, with an explicit machine-readable truncation marker between them. Tail decoding drops
    /// only incomplete UTF-8 leading continuation bytes before trimming a partial first line; it
    /// never turns a valid multi-megabyte report into an empty view merely because the byte offset
    /// landed inside a multi-byte scalar.
    public static func previewContent(for fileURL: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return ""
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size == 0 {
            return ""
        }
        if size <= maxPreviewBytes {
            try? handle.seek(toOffset: 0)
            guard let data = try? handle.readToEnd() else {
                return ""
            }
            return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }

        let headBudget = Int(min(previewHeadBudget, size))
        try? handle.seek(toOffset: 0)
        guard let rawHead = try? handle.read(upToCount: headBudget) else {
            return ""
        }
        let headText = decodeTrimmingTrailingUTF8(rawHead)
        let headComplete: String
        if let newline = headText.lastIndex(of: "\n") {
            headComplete = String(headText[...newline])
        } else {
            headComplete = ""
        }
        let headBytes = UInt64(headComplete.utf8.count)
        let tailBudget = maxPreviewBytes - headBytes - previewMarkerReserve
        let rawTailStart = size > tailBudget + 3 ? size - tailBudget - 3 : 0
        try? handle.seek(toOffset: rawTailStart)
        guard let rawTail = try? handle.readToEnd() else {
            return ""
        }
        let decodedTail = decodeDroppingLeadingUTF8Continuations(rawTail)
        let tailComplete: String
        if let newline = decodedTail.firstIndex(of: "\n") {
            tailComplete = String(decodedTail[decodedTail.index(after: newline)...])
        } else {
            tailComplete = ""
        }
        let tailBytes = UInt64(tailComplete.utf8.count)
        let tailStartByte = size - tailBytes
        let omittedBytes = max(0, Int64(size) - Int64(headBytes) - Int64(tailBytes))
        let marker = "{\"_powerReportPreview\":{\"truncated\":true,\"limitBytes\":\(maxPreviewBytes),"
            + "\"totalBytes\":\(size),\"headBytes\":\(headBytes),\"tailStartByte\":\(tailStartByte),"
            + "\"tailBytes\":\(tailBytes),\"omittedBytes\":\(omittedBytes),"
            + "\"message\":\"Content is truncated; showing the startup head and complete trailing lines.\"}}\n"
        return headComplete + marker + tailComplete
    }

    private static func decodeTrimmingTrailingUTF8(_ data: Data) -> String {
        var candidate = data
        for _ in 0 ..< 4 {
            if let text = String(data: candidate, encoding: .utf8) {
                return text
            }
            if candidate.isEmpty {
                break
            }
            candidate.removeLast()
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeDroppingLeadingUTF8Continuations(_ data: Data) -> String {
        var candidate = data
        for _ in 0 ..< 4 {
            if let text = String(data: candidate, encoding: .utf8) {
                return text
            }
            guard let first = candidate.first else {
                break
            }
            // A UTF-8 continuation byte is 10xxxxxx. A raw tail seek can land on one of the up to
            // three continuation bytes of a multi-byte scalar; dropping only those preserves the
            // following complete scalar and its line.
            if first & 0xC0 == 0x80 {
                candidate.removeFirst()
            } else {
                break
            }
        }
        return String(decoding: candidate, as: UTF8.self)
    }

    static func metadataURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathComponent(ReportArchive.metadataFileName)
    }

    static func configURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathComponent(ReportArchive.configFileName)
    }

    static func timelineURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathComponent(timelineFileName)
    }

    static func eventsURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathComponent(eventsFileName)
    }

    static func goLogURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathComponent(ReportArchive.goLogFileName)
    }

    public static func readMetadata(for artifactURL: URL) -> PowerReportMetadata? {
        guard let data = try? Data(contentsOf: metadataURL(for: artifactURL)) else {
            return nil
        }
        return try? JSONDecoder().decode(PowerReportMetadata.self, from: data)
    }

    static func profileFiles(for artifactURL: URL) -> [URL] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: artifactURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: .skipsHiddenFiles
        ) else {
            return []
        }
        let excluded: Set<String> = [ReportArchive.metadataFileName, ReportArchive.configFileName, timelineFileName, eventsFileName, ReportArchive.goLogFileName]
        return files
            .filter { !excluded.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Writes one power report, through the same writer a real one uses. Ported from `hako-ui`.
    @discardableResult
    public static func writeArchivedReport(
        metadata: PowerReportMetadata,
        date: Date,
        configContent: String? = nil,
        goLog: String? = nil,
        timeline: String? = nil,
        events: String? = nil,
        extraFiles: [String: Data] = [:]
    ) throws -> URL {
        let directory = reportsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifactURL = ReportArchive.nextAvailableArtifactURL(in: directory, for: date)
        try ReportArchive.writeArtifact(
            at: artifactURL,
            metadataData: try JSONEncoder().encode(metadata),
            textFiles: [
                ReportArchive.configFileName: configContent ?? "",
                ReportArchive.goLogFileName: goLog ?? "",
                timelineFileName: timeline ?? "",
                eventsFileName: events ?? "",
            ],
            extraFiles: extraFiles
        )
        return artifactURL
    }

    static func removeArtifact(at artifactURL: URL) {
        ReportArchive.removeArtifact(at: artifactURL)
    }

    static func reportDate(for artifactURL: URL) -> Date? {
        ReportArchive.parseArtifactDate(for: artifactURL)
    }
}
