import XCTest

/// Static hand-off checks for the host-testable `ConnectionListState`.
///
/// The state tests prove the rules; these checks prove the shipping `ConnectionDataModel` and
/// `CommandClient` are actually wired to them. They read the files in the repository (walking up
/// from this test), so a host build that materialises the package elsewhere must keep that
/// directory shape - `scripts/run-screen-state-tests.sh` does.
final class ConnectionListWiringTests: XCTestCase {
    private func repositorySource(_ relativePath: String, file: String = #filePath) throws -> String {
        var directory = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        while true {
            let candidate = directory.appendingPathComponent(relativePath)
            if let source = try? String(contentsOfFile: candidate.path, encoding: .utf8) {
                return source
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        throw NSError(domain: "ConnectionListWiringTests", code: 1)
    }

    private func normalized(_ source: String) -> String {
        source.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private func assertContains(_ source: String, _ snippet: String, _ message: String) {
        let haystack = normalized(source)
        let needle = normalized(snippet)
        XCTAssertTrue(haystack.contains(needle), "\(message): missing `\(snippet)`")
    }

    private func occurrences(of needle: String, in source: String) -> Int {
        normalized(source).components(separatedBy: normalized(needle)).count - 1
    }

    func testShippingModelOwnsRowsLoadingAndLeaseInTheSharedState() throws {
        let source = try repositorySource("ApplicationLibrary/Views/Connections/ConnectionListViewModel.swift")

        assertContains(source, "private var listState = ConnectionListState<Connection>()", "the model must use the shared state")
        assertContains(source, "public var filteredConnections: [Connection] { listState.rows }", "rows must come from the state")
        assertContains(source, "public var isLoading: Bool { listState.isLoading }", "loading must come from the state")
        assertContains(source, "let token = listState.beginObservation()", "observe must acquire a lease")
        assertContains(source, "defer { listState.endObservation(token) }", "observe must retire its lease")
        assertContains(source, "guard !Task.isCancelled, listState.accepts(token) else { break }", "late/cancelled observations must be fenced")
        assertContains(source, "updateFilteredConnections(connections, token: token)", "a snapshot must carry the lease")
        assertContains(source, "listState.receive(rows, token: token, isSameRows: { $0.elementsEqual($1, by: { $0 === $1 }) })", "the snapshot must replace/retain rows through the state")
        assertContains(source, "listState.markServiceDisconnected()", "the Hako disconnect hook must clear through the state")
    }

    func testShippingCommandClientPublishesEmptyBeforeRecoveryAndFencesOldListWork() throws {
        let source = try repositorySource("Library/Network/CommandClient.swift")

        XCTAssertTrue(
            occurrences(of: "discardConnectionsForDisconnectedService()", in: source) >= 4,
            "definition plus closeConnection, reportConnectError and disconnected must invalidate the list"
        )
        XCTAssertTrue(
            occurrences(of: "resetConnectionsForNewAttempt()", in: source) >= 2,
            "startConnection must reset a previous attempt's snapshot"
        )
        assertContains(source, "if connections?.isEmpty != true { connections = [] }", "a loss/failure must publish an authoritative empty snapshot")
        assertContains(source, "if let existing = connections, !existing.isEmpty { connections = [] }", "a new attempt must clear stale rows but keep first-load nil")
        assertContains(source, "self.connectionListGeneration == listToken", "a late query must compare the list generation")
        assertContains(source, "commandClient.connectionListGeneration == listToken", "an old client callback must compare the list generation")
        assertContains(source, "await self?.performConnection(token: token, listToken: listToken, statusInterval: statusInterval)", "the attempt must pass its list generation and status interval to the task")
        XCTAssertTrue(
            occurrences(of: "clientHandler(self, connectionToken: token, listToken: listToken)", in: source) >= 2,
            "both local and remote handlers must carry the list generation"
        )
        assertContains(
            source,
            "guard recovery.recoverIfNeeded(wasLive: wasLive) else { return } startConnection()",
            "the loss recovery must start the admitted attempt directly instead of being refused as 'already connecting'"
        )
    }

    func testBothEntryPointsObserveTheSharedModelAndHakoKeepsItsSeparateDisconnectHandling() throws {
        let official = try repositorySource("ApplicationLibrary/Views/Connections/ConnectionListView.swift")
        assertContains(official, "await viewModel.dataModel.observe()", "the official Connections page must keep observing the shared model")
        XCTAssertFalse(
            normalized(official).contains("markServiceDisconnected"),
            "the official page should recover through the shared state, not through a Hako-only hook"
        )
        XCTAssertFalse(
            normalized(official).contains("Perceptions({ viewModel.commandClient.isConnected })"),
            "the official page was not given the Hako isConnected observer; its UX stays its own"
        )

        let hako = try repositorySource("ApplicationLibrary/Views/HakoStyle/HakoConnectionListView.swift")
        assertContains(hako, "await viewModel.dataModel.observe()", "the Hako page must keep observing the shared model")
        XCTAssertTrue(
            occurrences(of: "viewModel.dataModel.markServiceDisconnected()", in: hako) >= 2,
            "both Hako branches keep their isConnected disconnect handling"
        )
    }
}
