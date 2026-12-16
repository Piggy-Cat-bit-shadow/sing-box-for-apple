#!/usr/bin/env python3
"""Static gate for the iPhone Hako UI repair round.

The six Hako audits found defects that static parsing had not covered: dropped sheets and
observers, local controls left live in remote mode, toolbar actions only compiled for iOS 26,
two-alert collisions, and optimistic state that never rolled back. This gate checks that each
of those wiring links is present on the resolved iOS source. It is a static check: it proves
the source shape, not compilation, runtime rendering, or device behaviour.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import swift_directives  # noqa: E402

HAKO = "ApplicationLibrary/Views/HakoStyle/"
FILES = {
    "sheet": HAKO + "HakoSheetContent.swift",
    "root": "SFI/HakoPhoneRootView.swift",
    "page": "SFI/HakoPageContent.swift",
    "picker": HAKO + "HakoProfilePickerSheet.swift",
    "home": HAKO + "HakoHomeView.swift",
    "mac_app": HAKO + "HakoMacAppView.swift",
    "log": HAKO + "HakoLogView.swift",
    "terminal_content": HAKO + "HakoTerminalSessionContentView.swift",
    "terminal_container": HAKO + "HakoTerminalSessionContainerView.swift",
    "ghostty": HAKO + "HakoGhosttyConfigurationView.swift",
    "edit_profile": HAKO + "HakoEditProfileView.swift",
    "new_profile": HAKO + "HakoNewProfileView.swift",
    "packet_tunnel": HAKO + "HakoPacketTunnelView.swift",
    "font_picker": HAKO + "HakoFontPickerView.swift",
    "usbip": HAKO + "HakoUSBIPServerView.swift",
    "taildrop_hako": HAKO + "HakoTaildropView.swift",
    "taildrop_shared": "ApplicationLibrary/Views/Tools/TaildropView.swift",
    "ondemand": HAKO + "HakoOnDemandRulesView.swift",
    "connection_view": HAKO + "HakoConnectionListView.swift",
    "connection_model": "ApplicationLibrary/Views/Connections/ConnectionListViewModel.swift",
    "group_view": HAKO + "HakoGroupListView.swift",
    "group_model": "ApplicationLibrary/Views/Groups/GroupListViewModel.swift",
    "group_action_state": "Library/Network/GroupActionState.swift",
    "group_row": HAKO + "HakoData.swift",
    "environment": "Library/Network/ExtensionEnvironments.swift",
    "report_shared": HAKO + "HakoReportShared.swift",
    "crash_list": HAKO + "HakoCrashReportListView.swift",
}


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return "\n".join(re.sub(r"//.*", "", line) for line in text.split("\n"))


def read(root: str, relative: str, platform: str | None = "ios") -> str:
    with open(os.path.join(root, relative), encoding="utf-8") as handle:
        text = handle.read()
    if platform is not None:
        text = swift_directives.resolve(text, platform)
    return strip_comments(text)


def method_body(text: str, marker: str) -> str:
    start = text.find(marker)
    if start < 0:
        return ""
    brace = text.find("{", start)
    if brace < 0:
        return ""
    depth = 0
    for index in range(brace, len(text)):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[brace + 1:index]
    return ""


def evaluate(root: str) -> tuple[list[str], list[str], list[str]]:
    passed: list[str] = []
    failed: list[str] = []
    evidence: list[str] = []
    missing = [relative for relative in FILES.values()
               if not os.path.isfile(os.path.join(root, relative))]
    if missing:
        return passed, [f"missing-input: {missing}"], evidence
    try:
        src = {key: read(root, relative) for key, relative in FILES.items()}
        shared = {
            key: read(root, FILES[key], None)
            for key in ("taildrop_shared", "connection_model", "group_model", "group_action_state", "environment")
        }
        crash_list_raw = read(root, FILES["crash_list"], None)
    except (OSError, UnicodeDecodeError, swift_directives.DirectiveError) as error:
        return passed, [f"tool-error: {error}"], evidence

    def check(name: str, ok: bool, detail: str) -> None:
        if ok:
            passed.append(name)
            evidence.append(f"{name}: {detail}")
        else:
            failed.append(f"{name}: {detail}")

    check("remote-profile-import",
          "HakoImportRemoteProfileSheet" in src["sheet"]
          and "HakoNewProfileView(.init(name: request.name, url: request.url))" in src["sheet"]
          and "pendingImportRemoteProfile" in src["root"]
          and ".sheet(item: pendingRemoteImport" in src["root"]
          and "HakoImportRemoteProfileSheet(request)" in src["root"],
          "the root presents the pending remote import through the Hako editor")
    check("remote-control-home",
          "environments.remoteServer != nil" in src["page"]
          and "RemoteDashboardView(commandClient: environments.commandClient, cardConfiguration: cardConfiguration)" in src["page"]
          and "HakoHomeView(" in src["page"],
          "remote control routes Home to the remote dashboard, local Home stays for local mode")
    check("legacy-picker-add",
          src["picker"].count("HakoNewProfileSheetContent()") >= 2
          and src["picker"].count("showNewProfile = true") >= 2
          and "hako.profile.add" in src["picker"],
          "iOS 15-25 picker carries Add Configuration and the new-profile sheet")
    check("home-proxy-and-cards",
          "showsHTTPProxyCard" in src["home"]
          and "enabledCards.contains(.httpProxy)" in src["home"]
          and "profile.status.isConnectedStrict" in src["home"]
          and src["root"].count("reloadSystemProxy()") >= 4
          and ".sheet(isPresented: $showCardManagement, onDismiss:" in src["mac_app"]
          and "environments.profileUpdate.send()" in src["mac_app"],
          "Home proxy gate, cold-launch proxy reload and card-sheet reload are wired")
    check("logs-export-and-search",
          src["log"].count("prepareLogFile(export: true)") >= 2
          and "showFileExporter = true" not in src["log"]
          and "onChangeCompat(of: viewModel.isSearching)" in src["log"]
          and 'viewModel.searchText = ""' in src["log"],
          "both To File actions use export: true and a dismissed search clears its query")
    check("terminal-loading-theme",
          ".running && !viewModel.hasReceivedOutput" in src["terminal_content"]
          and "backgroundColor" in src["terminal_content"]
          and "overlayColorScheme" in src["terminal_content"]
          and "Color(terminalColor)" in src["terminal_content"]
          and "sessionManager.sessions.isEmpty" in src["terminal_container"]
          and "ProgressView()" in src["terminal_container"],
          "terminal shows loading until output, overlays an empty session, and follows its theme")
    check("ghostty-symbol-bar",
          "alwaysShowSymbolBar" in src["ghostty"]
          and "Always Show Symbol Bar" in src["ghostty"]
          and "SharedPreferences.tailscaleSSHAlwaysShowSymbolBar.set" in src["ghostty"]
          and "SharedPreferences.tailscaleSSHAlwaysShowSymbolBar.get()" in src["ghostty"],
          "the iOS symbol-bar setting is loaded, shown and persisted")
    condition = method_body(src["home"], "private var condition: String?")
    check("profile-failure-and-edit",
          src["page"].count("profileLoadFailure: environments.profileLoadFailure") >= 2
          and condition.find("if let profileLoadFailure") >= 0
          and 0 <= condition.find("if let profileLoadFailure") < condition.find("if !tunnelIsInstalled")
          and "onChangeCompat(of: profile.path)" in src["edit_profile"]
          and "onChangeCompat(of: profile.autoUpdateInterval)" in src["edit_profile"],
          "the no-profile Home branch and inline editor show saved edits and load failures")
    check("tunnel-font-usbip",
          re.search(r"guard let profile = environments\.extensionProfile else \{\s*return true\s*\}", src["packet_tunnel"]) is not None
          and 'onSelect("")' in src["font_picker"]
          and "if !server.readOnly" in src["usbip"],
          "no-profile tunnel prefs persist, a deleted font clears selection, read-only USB/IP hides its footer")
    check("taildrop-one-alert",
          ".alert(pageAlert)" in shared["taildrop_shared"]
          and "private var pageAlert: Binding<AlertState?>" in shared["taildrop_shared"]
          and "get: { alert ?? inbox.alert }" in shared["taildrop_shared"]
          and ".alert($inbox.alert)" not in shared["taildrop_shared"]
          and ".alert($alert)" not in shared["taildrop_shared"]
          and "pageAlert.wrappedValue == nil" in src["taildrop_hako"]
          and "inbox.alert == nil" in src["taildrop_hako"],
          "both Taildrop copies present one alert binding and queue the next failed send")
    check("ondemand-rules",
          "private let onDelete: (() -> Void)?" in src["ondemand"]
          and "onDelete:" in src["ondemand"]
          and "Delete Rule" in src["ondemand"]
          and "moveRule(" in src["ondemand"]
          and "contextMenu" in src["ondemand"]
          and "isValidIPAddress" in src["ondemand"]
          and "editMode" not in src["ondemand"],
          "rules can be moved, deleted from the editor, and invalid DNS conditions cannot save")
    check("activity-groups-disconnect",
          "markServiceDisconnected()" in src["connection_view"]
          and "commandClient.isConnected" in src["connection_view"]
          and ".disabled(viewModel.dataModel.filteredConnections.isEmpty)" not in src["connection_view"]
          and "func markServiceDisconnected()" in shared["connection_model"]
          and "markServiceDisconnected()" in src["group_view"]
          and "commandClient.isConnected" in src["group_view"]
          and "func markServiceDisconnected()" in shared["group_model"]
          and "confirmedSelections" in shared["group_model"]
          and "latencyTests" in shared["group_model"]
          and "expandRequests" in shared["group_model"]
          and "requestID: UInt64" in shared["group_model"]
          and "restoreConfirmedSelection" in shared["group_model"]
          and "LatencyTestTracker" in shared["group_action_state"]
          and "GroupExpandRequestTracker" in shared["group_action_state"]
          and "guard token.generation == generation" in shared["group_action_state"]
          and "fail(requestID:" in shared["group_action_state"]
          and "applyStream(groupTag:" in shared["group_action_state"]
          and "confirmedValue(for groupTag:" in shared["group_action_state"]
          and "current.requestID == requestID" in shared["group_action_state"]
          and "begin(groupTag:" in shared["group_action_state"]
          and "expandRequests.confirmedValue(for: tag) ?? previous" in shared["group_model"]
          and "searchCollapsedGroups" in src["group_view"]
          and "isMemberOnlyMatch" in src["group_view"]
          and "groupSearchText" in src["group_view"]
          and "groupSearchText" in shared["environment"]
          and "isEnabled: !isTesting" in src["group_row"],
          "activity/proxies clear on loss, roll back optimistic state, count overlapping tests and keep filter state")
    check("profile-import-lifetime",
          ".onAppear" in src["new_profile"]
          and ".onDisappear" in src["new_profile"]
          and "guard !viewModel.pickerPresented else { return }" in src["new_profile"]
          and "let stagedURL = viewModel.fileURL" in src["new_profile"]
          and "ImportedFileStaging.removeStagedFile(at: stagedURL)" in src["new_profile"]
          and "stagingGeneration &+= 1" in src["new_profile"]
          and "Task.isCancelled, isViewVisible, generation == stagingGeneration" in src["new_profile"]
          and "while viewModel.isSaving" in src["new_profile"]
          and "let previous = viewModel.fileURL" in src["new_profile"]
          and "ImportedFileStaging.removeStagedFile(at: previous)" in src["new_profile"],
          "manual-create JSON staging is cleaned on exit, after a running save finishes, and when staging finishes after exit")
    check("profile-staging-swap",
          "isStagingFile = true" in src["new_profile"]
          and "if !viewModel.isSaving, !isStagingFile" in src["new_profile"]
          and ".disabled(viewModel.isSaving || isStagingFile)" in src["new_profile"]
          and "shouldDeferReplacedCleanup(isSaving: viewModel.isSaving)" in src["new_profile"]
          and "while viewModel.isSaving" in src["new_profile"]
          and "ImportedFileStaging.removeStagedFile(at: previous)" in src["new_profile"]
          and "if generation == stagingGeneration" in src["new_profile"],
          "file replacement disables Create while staging and defers the old copy's cleanup during a save")
    check("report-hang",
          "var kind: String? = nil" in src["report_shared"]
          and "CrashReportMetadata.hangKind" in src["report_shared"]
          and "kind: report.kind" in crash_list_raw
          and "CrashReportMetadata.hangKind" in src["crash_list"],
          "hang reports keep their kind in the Hako crash list")
    return passed, failed, evidence


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=None)
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root or os.path.dirname(os.path.dirname(HERE)))
    passed, failed, evidence = evaluate(root)
    for line in passed:
        print(f"[PASS] {line}")
    for line in failed:
        print(f"[FAIL] {line}")
    if failed:
        return 1
    print(f"\nPASS {len(passed)}  FAIL 0")
    for line in evidence:
        print(f"  {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
