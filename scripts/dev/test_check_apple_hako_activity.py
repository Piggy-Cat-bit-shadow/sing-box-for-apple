#!/usr/bin/env python3
"""Negative cases for `check_apple_hako_activity.py`."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "check_apple_hako_activity.py")
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

from check_apple_hako_activity import HAKO, SETTINGS, UPSTREAM  # noqa: E402


def run(root: str) -> tuple[int, str]:
    proc = subprocess.run([sys.executable, CHECK, "--root", root], capture_output=True,
                          text=True, encoding="utf-8", errors="replace")
    return proc.returncode, proc.stdout + proc.stderr


def main() -> int:
    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="jiejiebox-hako-activity-gate-") as workspace:
        for relative in (HAKO, UPSTREAM, "SFI/HakoPhoneRootView.swift", SETTINGS):
            target = os.path.join(workspace, relative)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(os.path.join(ROOT, relative), target)
        code, output = run(workspace)
        if code == 0:
            print("[ ok ] positive: unchanged files pass")
        else:
            failures.append(f"positive: exit {code}\n{output}")
            print(f"[FAIL] positive: exit {code}")
        for label, relative, old in (
            ("hako-observer-removed", HAKO, "await viewModel.dataModel.observe()"),
            ("upstream-observer-removed", UPSTREAM, "await viewModel.dataModel.observe()"),
            ("pending-settings-env-removed", "SFI/HakoPhoneRootView.swift",
             ".environment(\\.pendingSettingsPage, $pendingSettingsPage)"),
        ):
            path = os.path.join(workspace, relative)
            with open(path, encoding="utf-8") as handle:
                original = handle.read()
            try:
                mutated = original.replace(old, "await Task.yield()")
                if mutated == original:
                    raise AssertionError(f"{relative}: anchor {old!r} not found")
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
