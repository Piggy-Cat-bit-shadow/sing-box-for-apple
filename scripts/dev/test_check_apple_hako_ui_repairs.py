#!/usr/bin/env python3
"""Negative cases for `check_apple_hako_ui_repairs.py`."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "check_apple_hako_ui_repairs.py")
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

from check_apple_hako_ui_repairs import FILES  # noqa: E402


def run(root: str) -> tuple[int, str]:
    proc = subprocess.run([sys.executable, CHECK, "--root", root], capture_output=True,
                          text=True, encoding="utf-8", errors="replace")
    return proc.returncode, proc.stdout + proc.stderr


def main() -> int:
    cases = [
        ("remote-import-sheet", "sheet", "HakoNewProfileView(.init(name: request.name, url: request.url))", "EmptyView()"),
        ("remote-import-root", "root", ".sheet(item: pendingRemoteImport", ".sheet(item: $showGroups"),
        ("remote-home-branch", "page", "environments.remoteServer != nil", "false"),
        ("legacy-picker-add", "picker", "showNewProfile = true", "showNewProfile = false"),
        ("home-proxy-gate", "home", "enabledCards.contains(.httpProxy)", "true"),
        ("home-card-reload", "mac_app", ".sheet(isPresented: $showCardManagement, onDismiss:", ".sheet(isPresented: $showCardManagement"),
        ("logs-to-file", "log", "prepareLogFile(export: true)", "prepareLogFile()"),
        ("terminal-running-blank", "terminal_content", ".running && !viewModel.hasReceivedOutput", ".connecting"),
        ("ghostty-symbol-bar", "ghostty", "Always Show Symbol Bar", "Symbol Bar"),
        ("home-load-failure", "page", "profileLoadFailure: environments.profileLoadFailure", "profileLoadFailure: nil"),
        ("edit-profile-path", "edit_profile", "onChangeCompat(of: profile.path)", "onChangeCompat(of: profile.name)"),
        ("tunnel-no-profile", "packet_tunnel", "return true\n        }", "return false\n        }"),
        ("font-delete", "font_picker", 'onSelect("")', 'onSelect("x")'),
        ("usbip-readonly", "usbip", "if !server.readOnly", "if server.readOnly"),
        ("taildrop-shared-alert", "taildrop_shared", ".alert(pageAlert)", ".alert($inbox.alert)"),
        ("ondemand-delete", "ondemand", "Delete Rule", "Remove Rule"),
        ("activity-disconnect", "connection_view", "markServiceDisconnected()", "finishLoading()"),
        ("group-disconnect", "group_view", "markServiceDisconnected()", "finishLoading()"),
        ("group-selection-state", "group_model", "confirmedSelections", "pendingSelections"),
        ("latency-generation", "group_action_state", "guard token.generation == generation", "guard true"),
        ("expand-request-identity", "group_action_state", "current.requestID == requestID", "current.requestID != requestID"),
        ("expand-confirmed-rollback", "group_model", "expandRequests.confirmedValue(for: tag) ?? previous", "previous"),
        ("profile-exit-cleanup", "new_profile", "guard !viewModel.pickerPresented else { return }", "guard true else { return }"),
        ("profile-save-exit-race", "new_profile", "while viewModel.isSaving", "if false"),
        ("profile-swap-create-gate", "new_profile", "if !viewModel.isSaving, !isStagingFile", "if !viewModel.isSaving"),
        ("profile-swap-cleanup-defer", "new_profile", "shouldDeferReplacedCleanup(isSaving: viewModel.isSaving)", "false"),
        ("report-hang", "crash_list", "kind: report.kind", "kind: nil"),
    ]
    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="jiejiebox-hako-ui-gate-") as workspace:
        for relative in FILES.values():
            target = os.path.join(workspace, relative)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(os.path.join(ROOT, relative), target)
        code, output = run(workspace)
        if code == 0:
            print("[ ok ] positive: unchanged files pass")
        else:
            failures.append(f"positive: exit {code}\n{output}")
            print(f"[FAIL] positive: exit {code}")
        for label, key, old, new in cases:
            path = os.path.join(workspace, FILES[key])
            with open(path, encoding="utf-8") as handle:
                original = handle.read()
            try:
                mutated = original.replace(old, new)
                if mutated == original:
                    raise AssertionError(f"{FILES[key]}: anchor {old!r} not found")
                with open(path, "w", encoding="utf-8", newline="") as handle:
                    handle.write(mutated)
                code, output = run(workspace)
            finally:
                with open(path, "w", encoding="utf-8", newline="") as handle:
                    handle.write(original)
            if code == 1 and "[FAIL]" in output:
                print(f"[ ok ] {label}: gate -> FAIL")
            else:
                failures.append(f"{label}: expected exit 1, got {code}\n{output}")
                print(f"[FAIL] {label}: exit {code}")
    if failures:
        print(f"{len(failures)} case(s) did not behave as designed:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print("every negative case failed the gate as designed, and the positive case passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
