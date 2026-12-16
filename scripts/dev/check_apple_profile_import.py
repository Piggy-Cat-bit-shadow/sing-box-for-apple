#!/usr/bin/env python3
"""Static gate for the iPhone profile-import fix.

The self-sign defect is a sequence, not one line:

  * SwiftUI `fileImporter` creates its picker with `asCopy: false`; a re-signed build cannot
    complete that open-in-place selection, so tapping a file does nothing;
  * once the picker is switched to copy mode, the returned URL is inside the app's own
    container, where `startAccessingSecurityScopedResource()` returns false - the old required
    scope read therefore rejected a readable copy;
  * a JSON selection stored for the editor must be staged in the app's container before the
    picker dismisses, so a later save does not depend on the provider URL's lifetime.

This gate reads the iOS-resolved source (platform conditionals decided by `swift_directives`),
strips comments, and checks each link in that chain. It also checks that the upstream iPad/macOS
entries still use their original SwiftUI file importer. It is a static check: it proves the shape
of the source, not compilation or device behaviour.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import swift_directives  # noqa: E402

FILES = {
    "picker": "ApplicationLibrary/Views/Abstract/CopyDocumentPicker.swift",
    "menu": "ApplicationLibrary/Views/HakoStyle/HakoNewProfileMenuView.swift",
    "editor": "ApplicationLibrary/Views/HakoStyle/HakoNewProfileView.swift",
    "view_model": "ApplicationLibrary/Views/Profile/NewProfileViewModel.swift",
    "shared_view": "ApplicationLibrary/Views/Profile/NewProfileView.swift",
    "shared_menu": "ApplicationLibrary/Views/Profile/NewProfileMenuView.swift",
    "access": "Library/Shared/URL+SecurityScopedAccess.swift",
    "staging": "Library/Shared/ImportedFileStaging.swift",
}


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return "\n".join(re.sub(r"//.*", "", line) for line in text.split("\n"))


def source(root: str, key: str, platform: str | None = "ios") -> str:
    path = os.path.join(root, FILES[key])
    with open(path, encoding="utf-8") as handle:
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
    missing: list[str] = []
    for key, relative in FILES.items():
        if not os.path.isfile(os.path.join(root, relative)):
            missing.append(f"{relative} is missing")
    if missing:
        return passed, [f"missing-input: {missing}"], evidence

    try:
        picker = source(root, "picker")
        menu = source(root, "menu")
        editor = source(root, "editor")
        view_model = source(root, "view_model")
        shared_view = source(root, "shared_view", None)
        shared_menu = source(root, "shared_menu", None)
        access = source(root, "access")
        access_macos = source(root, "access", "macos")
        staging = source(root, "staging", None)
        menu_macos = source(root, "menu", "macos")
        editor_macos = source(root, "editor", "macos")
    except (OSError, UnicodeDecodeError, swift_directives.DirectiveError) as error:
        return passed, [f"tool-error: {error}"], evidence

    # 1. The one UIKit picker is constructed in copy mode and its delegate is explicit.
    constructors = re.findall(
        r"UIDocumentPickerViewController\s*\(\s*forOpeningContentTypes:\s*[^,]+,\s*asCopy:\s*([^)]+)\)",
        picker,
    )
    cancel_body = method_body(picker, "func documentPickerWasCancelled")
    pick_body = method_body(picker, "didPickDocumentsAt")
    copy_ok = (
        len(constructors) == 1
        and constructors[0].strip() == "true"
        and "UIDocumentPickerDelegate" in picker
        and "picker.delegate = context.coordinator" in picker
        and "allowsMultipleSelection" in picker
        and "isPresented = false" in pick_body
        and "onPick(urls)" in pick_body
        and cancel_body != ""
        and "isPresented = false" in cancel_body
        and "onPick" not in cancel_body
    )
    (passed if copy_ok else failed).append(
        "copy-picker-mode: CopyDocumentPicker constructs UIDocumentPickerViewController with "
        "asCopy: true and handles pick/cancel through its delegate"
        if copy_ok
        else "copy-picker-mode: expected exactly one asCopy: true UIDocumentPickerViewController "
        f"construction with delegate pick/cancel handling; found {constructors}"
    )
    evidence.append(f"{FILES['picker']}: asCopy constructor values={constructors}")

    # 2. The phone's Add Configuration -> Import from File entry uses that picker, stages JSON,
    #    reads BPF through the sandbox-safe helper, cleans the staged copy and keeps QR scanning.
    menu_ok = (
        menu.count(".copyDocumentPicker(") == 1
        and ".fileImporter" not in menu
        and "allowedContentTypes: [.profile, .json]" in menu
        and "allowsMultipleSelection: false" in menu
        and "url.stageProfileImport(" in menu
        and "LocalImportRequest(name: fileName, fileURL: stagedURL)" in menu
        and "url.readDataWithRequiredAccess(" in menu
        and "ProfileContent.from(data)" in menu
        and "removeStagedFile(at: localImportRequest?.fileURL)" in menu
        and "QRScannerView" in menu
        and "handleQRScanResult" in menu
        and "guard let url = urls.first else { return }" in menu
        and 'AlertState(action: "read imported profile file", error: error)' in menu
    )
    (passed if menu_ok else failed).append(
        "hako-import-entry: iPhone Import from File uses the copy-mode picker, stages JSON, "
        "reads BPF safely, cleans up and keeps the QR path"
        if menu_ok
        else "hako-import-entry: the iPhone Import from File path is missing one of "
        "copyDocumentPicker/staging/BPF safe read/cleanup/QR/error/cancel-empty guard, or still "
        "uses fileImporter on iOS"
    )
    evidence.append(f"{FILES['menu']}: iOS fileImporter={menu.count('.fileImporter')} "
                    f"copyDocumentPicker={menu.count('.copyDocumentPicker(')}")

    # 3. The phone's manual Create -> Choose JSON entry uses the same picker and stages its file.
    editor_ok = (
        editor.count(".copyDocumentPicker(") == 1
        and ".fileImporter" not in editor
        and "allowedContentTypes: [.json]" in editor
        and "allowsMultipleSelection: false" in editor
        and "url.stageProfileImport(" in editor
        and "viewModel.fileURL = stagedURL" in editor
        and "removeStagedFile(at: viewModel.fileURL)" in editor
        and "guard let url = urls.first else { return }" in editor
        and 'AlertState(action: "read imported profile file", error: error)' in editor
    )
    (passed if editor_ok else failed).append(
        "hako-manual-entry: manual Create -> Choose JSON uses the copy-mode picker and stages the "
        "selection before assigning fileURL"
        if editor_ok
        else "hako-manual-entry: HakoNewProfileView is missing copyDocumentPicker/staging/cleanup/"
        "error handling, or still uses fileImporter on iOS"
    )
    evidence.append(f"{FILES['editor']}: iOS fileImporter={editor.count('.fileImporter')} "
                    f"copyDocumentPicker={editor.count('.copyDocumentPicker(')}")

    # 4. The shared save reads a sandbox copy directly and keeps checkConfig before writing.
    check_at = view_model.find("try checkConfig(configContent)")
    write_at = view_model.find("configContent.write(to: profileConfig")
    view_model_ok = (
        "readStringWithRequiredAccess(" in view_model
        and "withRequiredSecurityScopedAccess(" not in view_model
        and "withRequiredSecurityScopedAccess(" not in menu
        and "withRequiredSecurityScopedAccess(" not in editor
        and check_at >= 0
        and write_at > check_at
        and 'AlertState(action: "create profile", error: error)' in view_model
    )
    (passed if view_model_ok else failed).append(
        "shared-save-import: NewProfileViewModel reads through the sandbox-safe helper, validates "
        "before writing and keeps the create-profile error alert"
        if view_model_ok
        else "shared-save-import: NewProfileViewModel/Hako handlers do not read through the "
        "sandbox-safe helper or lost validation-before-write/error feedback"
    )
    evidence.append(f"{FILES['view_model']}: readStringWithRequiredAccess="
                    f"{view_model.count('readStringWithRequiredAccess(')}")

    # 5. The access helper distinguishes app-owned copies from external security-scoped URLs.
    helper_ok = (
        "isInsideAppOwnedDirectory" in access
        and "if isInsideAppOwnedDirectory" in access
        and "return try withRequiredSecurityScopedAccess(or: error(), body)" in access
        and "NSHomeDirectory()" in access
        and "FileManager.default.temporaryDirectory" in access
        and "FilePath.sharedDirectory" in access
        and "requiresSecurityScopedAccess(for: self" in access
        and "guard startAccessingSecurityScopedResource() else" in access
        and "defer { stopAccessingSecurityScopedResource() }" in access
        and "readDataWithRequiredAccess" in access
        and "stageProfileImport(" in access
        and "ImportedFileStaging.write(" in access
        and "NSHomeDirectory()" not in access_macos
        and "public static func requiresSecurityScopedAccess" in staging
        and "public static func write(" in staging
        and "public static func removeStagedFile" in staging
    )
    (passed if helper_ok else failed).append(
        "sandbox-access-helper: app-owned copies are read directly, external URLs keep required "
        "security-scoped access, and staging writes only under the app's temporary directory"
        if helper_ok
        else "sandbox-access-helper: URL access classification or ImportedFileStaging lost the "
        "sandbox/external split or security-scope release"
    )
    evidence.append(f"{FILES['access']}: iOS NSHomeDirectory={'NSHomeDirectory()' in access} "
                    f"macOS NSHomeDirectory={'NSHomeDirectory()' in access_macos}")

    # 6. The upstream iPad/macOS entries and the Hako non-iOS compile path remain unchanged.
    preserved_ok = (
        shared_view.count(".fileImporter(") >= 2
        and shared_menu.count(".fileImporter(") >= 2
        and ".fileImporter" in menu_macos
        and ".fileImporter" in editor_macos
    )
    (passed if preserved_ok else failed).append(
        "upstream-picker-preserved: iPad/macOS NewProfileView/NewProfileMenuView keep their "
        "SwiftUI file importers and Hako keeps its macOS compile arm"
        if preserved_ok
        else "upstream-picker-preserved: an upstream iPad/macOS fileImporter or the Hako macOS "
        "compile arm was removed"
    )

    return passed, failed, evidence


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=None, help="Apple checkout to audit")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root or os.path.dirname(os.path.dirname(HERE)))
    passed, failed, evidence = evaluate(root)
    if args.json:
        import json
        print(json.dumps({"root": root, "passed": passed, "failed": failed,
                          "evidence": evidence}, indent=2, ensure_ascii=False))
    else:
        print(f"Jiejiebox Apple profile-import static gate\nroot: {root}\n")
        for line in passed:
            print(f"[PASS] {line}")
        for line in failed:
            print(f"[FAIL] {line}")
        print()
        print(f"PASS {len(passed)}  FAIL {len(failed)}")
    return 0 if not failed else 1


if __name__ == "__main__":
    sys.exit(main())
