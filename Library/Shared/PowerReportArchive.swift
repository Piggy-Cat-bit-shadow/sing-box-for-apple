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
    public static let maxPreviewBytes: UInt64 = 2 * 1024 * 1024
    private static let previewHeadBudget: UInt64 = maxPreviewBytes / 4
    private static let previewMarkerReserve: UInt64 = 4096

    static var reportsDirectory: URL {
        FilePath.workingDirectory.appendingPathComponent("power_reports", isDirectory: true)
    }

    /// Normal archives and the two recovery-quarantine families that the Go recorder writes as
    /// siblings of power_reports. Quarantined rows keep their identity and state; they are never
    /// relabelled as complete archives.
    static func artifactContainers() -> [(url: URL, quarantineState: PowerReportState?)] {
        let parent = reportsDirectory.deletingLastPathComponent()
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )) ?? []
        var containers: [(url: URL, quarantineState: PowerReportState?)] = []
        for url in urls {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let name = url.lastPathComponent
            if name == "power_reports" {
                containers.append((url, nil))
            } else if name.hasPrefix(incompleteDraftPrefix) {
                containers.append((url, .incompleteDraft))
            } else if name.hasPrefix(unarchivedDraftPrefix) {
                containers.append((url, .unarchivedDraft))
            }
        }
        return containers
    }

    static func state(for artifactURL: URL, quarantineState: PowerReportState? = nil) -> PowerReportState {
        if let quarantineState {
            return quarantineState
        }
        let marker = artifactURL.appendingPathComponent(completionMarkerFileName)
        return FileManager.default.fileExists(atPath: marker.path) ? .complete : .incompleteArchive
    }

    static func removeAllArtifacts() {
        for container in artifactContainers() {
            try? FileManager.default.removeItem(at: container.url)
        }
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
