#!/usr/bin/env python3
"""Negative cases for `check_apple_profile_import.py`.

Each case copies the eight files the gate reads, breaks one link of the import chain, and
requires the named check to fail. A gate that cannot fail is not a gate.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "check_apple_profile_import.py")
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

from check_apple_profile_import import FILES  # noqa: E402


def prepare(workspace: str) -> str:
    for relative in FILES.values():
        source = os.path.join(ROOT, relative)
        target = os.path.join(workspace, relative)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(source, target)
    return workspace


def run(root: str) -> tuple[int, str]:
    proc = subprocess.run([sys.executable, CHECK, "--root", root],
                          capture_output=True, text=True, encoding="utf-8", errors="replace")
    return proc.returncode, proc.stdout + proc.stderr


def mutate(root: str, relative: str, old: str, new: str) -> None:
    path = os.path.join(root, relative)
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    if old not in text:
        raise AssertionError(f"{relative}: mutation anchor {old!r} not found")
    with open(path, "w", encoding="utf-8", newline="") as handle:
        handle.write(text.replace(old, new))


def main() -> int:
    cases = [
        ("picker-not-copy-mode", FILES["picker"], "asCopy: true", "asCopy: false",
         "copy-picker-mode"),
        ("import-entry-reverted", FILES["menu"], ".copyDocumentPicker(", ".fileImporter(",
         "hako-import-entry"),
        ("manual-entry-reverted", FILES["editor"], ".copyDocumentPicker(", ".fileImporter(",
         "hako-manual-entry"),
        ("sandbox-read-requires-scope", FILES["view_model"],
         "readStringWithRequiredAccess(", "withRequiredSecurityScopedAccess(", "shared-save-import"),
        ("sandbox-helper-loses-direct-read", FILES["access"],
         "if isInsideAppOwnedDirectory", "if false", "sandbox-access-helper"),
        ("upstream-picker-removed", FILES["shared_menu"],
         ".fileImporter(", ".copyDocumentPicker(", "upstream-picker-preserved"),
    ]
    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="jiejiebox-profile-import-gate-") as workspace:
        prepare(workspace)
        code, output = run(workspace)
        if code == 0:
            print("[ ok ] positive: unchanged files pass")
        else:
            failures.append(f"positive: exit {code}\n{output}")
            print(f"[FAIL] positive: exit {code}")
        for label, relative, old, new, expected in cases:
            path = os.path.join(workspace, relative)
            with open(path, encoding="utf-8") as handle:
                original = handle.read()
            try:
                mutate(workspace, relative, old, new)
                code, output = run(workspace)
            finally:
                with open(path, "w", encoding="utf-8", newline="") as handle:
                    handle.write(original)
            if code == 1 and f"[FAIL] {expected}" in output:
                print(f"[ ok ] {label}: {expected} -> FAIL")
            else:
                failures.append(f"{label}: expected {expected} FAIL, got exit {code}\n{output}")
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
