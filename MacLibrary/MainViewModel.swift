import AppKit
import ApplicationLibrary
import Libbox
import Library
import Perception
import SwiftUI

@MainActor
@Perceptible
public class MainViewModel: BaseViewModel {
    public var selection: NavigationPage
    public var importProfile: ProfileContent?
    public var importRemoteProfile: ImportRemoteProfile?

    public init(selection: NavigationPage = .dashboard) {
        self.selection = selection
        super.init()
    }

    public func onAppear(environments: ExtensionEnvironments) {
        environments.postReload()
        #if !DEBUG
            if Variant.useSystemExtension {
                checkApplicationPath()
            }
        #endif
    }

    public func onControlActiveStateChange(_ newValue: ControlActiveState, environments: ExtensionEnvironments) {
        if newValue != .inactive {
            environments.postReload()
        }
    }

    public func onSelectionChange(_ newValue: NavigationPage, environments: ExtensionEnvironments) {
        if newValue == .logs {
            environments.connect()
        }
    }

    public func openSettings() {
        selection = .settings
    }

    public func openURL(_ url: URL, environments: ExtensionEnvironments) {
        if url.schemeAction == "taildrop" {
            environments.pendingTaildropEndpointTag = url.schemeQueryValue("endpoint") ?? ""
            selection = .tools
        } else if url.host == "import-remote-profile" {
            do {
                importRemoteProfile = try parseRemoteProfileImportLink(url.absoluteString)
            } catch {
                alert = AlertState(action: "parse remote profile import link", error: error)
            }
        } else if url.pathExtension == "bpf" {
            Task {
                await importURLProfile(url)
            }
        } else {
            alert = AlertState(errorMessage: String(localized: "Handled unknown URL \(url.absoluteString)"))
        }
    }

    private func importURLProfile(_ url: URL) async {
        do {
            importProfile = try await url.withSecurityScopedAccess {
                try await .from(readURL(url))
            }
        } catch {
            alert = AlertState(action: "import profile from URL", error: error)
        }
    }

    private nonisolated func readURL(_ url: URL) async throws -> Data {
        try Data(contentsOf: url)
    }

    private func checkApplicationPath() {
        let directoryName = URL(filePath: Bundle.main.bundlePath).deletingLastPathComponent().pathComponents.last
        if directoryName != "Applications" {
            alert = AlertState(
                title: String(localized: "Wrong application location"),
                message: String(localized: "This app needs to be placed under the Applications folder to work."),
                primaryButton: .default(String(localized: "Move to Applications")) { [self] in
                    moveToApplications()
                },
                secondaryButton: .cancel(String(localized: "Quit")) {
                    NSWorkspace.shared.selectFile(Bundle.main.bundlePath, inFileViewerRootedAtPath: "")
                    NSApp.terminate(nil)
                }
            )
        }
    }

    private func moveToApplications() {
        let source = Bundle.main.bundlePath
        let appName = URL(filePath: source).lastPathComponent
        let dest = "/Applications/\(appName)"

        // # Why this is no longer one `rm -rf` followed by one `mv`
        //
        // It was `do shell script "rm -rf '<dest>'; mv '<source>' '<dest>'"`, which has three
        // separate failures:
        //
        //   the deletion came first, so a move that fails - a different volume, a permission, a
        //   target that is in use - left the reader with NO installation, including the working one
        //   that was already in /Applications;
        //
        //   neither path was escaped. A single quote anywhere in either path ended the shell word
        //   early and let the rest of the path be parsed as shell syntax by a command running as
        //   root; a double quote or backslash ended the AppleScript string literal the same way;
        //
        //   nothing was reported when the move half failed, because `do shell script` only reports
        //   the last command's status, and `rm -rf` had already succeeded.
        //
        // The order below keeps the old installation until the new one is in place: move it aside,
        // move the new one in, and only then delete the backup. If any move fails, the backup is
        // restored. Both paths are quoted for the shell and the whole payload is encoded for the
        // AppleScript literal, so a path with quotes cannot become syntax.
        let script = "do shell script \(Self.appleScriptLiteral(Self.installScript(source: source, destination: dest))) with administrator privileges"

        var error: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else { return }
        appleScript.executeAndReturnError(&error)

        if let error {
            let msg = error[NSAppleScript.errorMessage] as? String ?? "Unknown error"
            alert = AlertState(errorMessage: msg)
            return
        }

        let url = URL(filePath: dest)
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
        NSApp.terminate(nil)
    }

    /// Quotes one path as a single shell word.
    ///
    /// A single-quoted word is literal in `sh` except for `'` itself, which cannot appear inside it;
    /// the standard spelling closes the quote, emits an escaped quote and reopens it.
    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Encodes a value as an AppleScript string literal.
    ///
    /// The payload is itself a quoted literal inside `do shell script`, so a `"` or `\` has to
    /// survive both the AppleScript parser and the shell. Backslashes are doubled first so the
    /// second replacement cannot produce an escape the first one already consumed. The payload
    /// deliberately contains no newlines: an AppleScript literal cannot carry one.
    private static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// The install itself: keep the old bundle until the new one is in place, then delete it.
    ///
    /// Every statement is written out in full and joined with `; `, because an `if`/`then`/`fi` is
    /// one statement and cannot be split by the separator. `exit 1` makes `do shell script` raise,
    /// with the `echo ... >&2` text as the message the reader sees.
    private static func installScript(source: String, destination: String) -> String {
        let statements = [
            "dest=\(shellQuoted(destination))",
            "src=\(shellQuoted(source))",
            // A sibling of the destination, so the old bundle is moved by a rename on the same
            // volume rather than copied.
            "backup=\"$dest.jiejiebox-replaced\"",
            // A backup left behind by an interrupted run is not the installation this run is
            // replacing; the destination is intact at this point, so it can be dropped.
            "if [ -e \"$backup\" ]; then rm -rf \"$backup\" || exit 1; fi",
            // The old installation is moved aside, never deleted yet.
            "if [ -e \"$dest\" ]; then mv \"$dest\" \"$backup\" || exit 1; fi",
            // Anything that recreated the destination between the two moves is not the bundle
            // being replaced, and the backup above makes removing it recoverable.
            "if [ -e \"$dest\" ]; then rm -rf \"$dest\" || exit 1; fi",
            "if mv \"$src\" \"$dest\"; then rm -rf \"$backup\"; "
                + "else if [ -e \"$backup\" ]; then rm -rf \"$dest\"; "
                + "mv \"$backup\" \"$dest\" || echo \"the previous installation could not be restored from $backup\" >&2; fi; "
                + "echo \"could not move the application to $dest\" >&2; exit 1; fi",
        ]
        return statements.joined(separator: "; ")
    }
}
