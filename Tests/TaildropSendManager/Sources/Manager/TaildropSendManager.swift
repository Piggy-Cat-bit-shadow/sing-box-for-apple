import Foundation
    @MainActor
    public final class TaildropSendManager {
        public struct SendingSession: Identifiable {
            public let id: UUID
            public let endpointTag: String
            public let peerName: String
            public var files: [TaildropSendFile]
            public var finished = false
            public var errorMessage: String?
        }

        public private(set) var sendingSessions: [SendingSession] = []

        private var activeSessions: [UUID: TaildropSendSession] = [:]

        public init() {}

        public func sessions(endpointTag: String) -> [SendingSession] {
            sendingSessions.filter { $0.endpointTag == endpointTag }
        }

        public func hasSessions(endpointTag: String) -> Bool {
            sendingSessions.contains { $0.endpointTag == endpointTag }
        }

        public func isSending(endpointTag: String) -> Bool {
            sendingSessions.contains { $0.endpointTag == endpointTag && !$0.finished }
        }

        public func hasFailedSessions(endpointTag: String) -> Bool {
            sendingSessions.contains { $0.endpointTag == endpointTag && $0.errorMessage != nil }
        }

        public var failedSessionCount: Int {
            sendingSessions.filter { $0.errorMessage != nil }.count
        }

        public func start(endpointTag: String, peerStableID: String, peerName: String, urls: [URL]) async throws {
            let opened = try await Task.detached {
                try Self.open(urls)
            }.value
            let sessionID = UUID()
            sendingSessions.append(SendingSession(
                id: sessionID,
                endpointTag: endpointTag,
                peerName: peerName,
                files: opened
            ))
            let onProgress: @Sendable (Int32, Int64) -> Void = { [weak self] fileIndex, sentBytes in
                Task { @MainActor in
                    self?.mutateFile(sessionID: sessionID, fileIndex: fileIndex) { file in
                        file.sentBytes = sentBytes
                    }
                }
            }
            let onFileCompleted: @Sendable (Int32, Int64) -> Void = { [weak self] fileIndex, sentBytes in
                Task { @MainActor in
                    self?.mutateFile(sessionID: sessionID, fileIndex: fileIndex) { file in
                        file.completed = true
                        file.sentBytes = sentBytes
                    }
                }
            }
            let onFinish: @Sendable (String?) -> Void = { [weak self] errorMessage in
                Task { @MainActor in
                    self?.finish(sessionID: sessionID, errorMessage: errorMessage)
                }
            }
            do {
                let session = try await Task.detached {
                    try TaildropSendSession.start(
                        endpointTag: endpointTag,
                        peerStableID: peerStableID,
                        files: opened,
                        onProgress: onProgress,
                        onFileCompleted: onFileCompleted,
                        onFinish: onFinish
                    )
                }.value
                guard let row = sendingSessions.first(where: { $0.id == sessionID }) else {
                    session.close()
                    return
                }
                if !row.finished {
                    activeSessions[sessionID] = session
                }
            } catch {
                sendingSessions.removeAll { $0.id == sessionID }
                for file in opened {
                    file.close()
                }
                throw error
            }
        }

        public func cancel(sessionID: UUID) {
            activeSessions.removeValue(forKey: sessionID)?.close()
            sendingSessions.removeAll { $0.id == sessionID }
        }

        private func finish(sessionID: UUID, errorMessage message: String?) {
            activeSessions.removeValue(forKey: sessionID)
            let position = sendingSessions.firstIndex { $0.id == sessionID }
            guard let position else { return }
            guard !sendingSessions[position].finished else { return }
            sendingSessions[position].finished = true
            if let message, !message.isEmpty {
                sendingSessions[position].errorMessage = message
            }
        }

        private func mutateFile(sessionID: UUID, fileIndex: Int32, _ mutate: (inout TaildropSendFile) -> Void) {
            let sessionPosition = sendingSessions.firstIndex { $0.id == sessionID }
            guard let sessionPosition else { return }
            let filePosition = Int(fileIndex)
            guard sendingSessions[sessionPosition].files.indices.contains(filePosition) else { return }
            mutate(&sendingSessions[sessionPosition].files[filePosition])
        }

        private nonisolated static func open(_ urls: [URL]) throws -> [TaildropSendFile] {
            var opened: [TaildropSendFile] = []
            for url in urls {
                do {
                    try opened.append(url.withSecurityScopedAccess {
                        try TaildropSendFile(url, name: url.lastPathComponent)
                    })
                } catch {
                    for file in opened {
                        file.close()
                    }
                    throw error
                }
            }
            return opened
        }
    }

