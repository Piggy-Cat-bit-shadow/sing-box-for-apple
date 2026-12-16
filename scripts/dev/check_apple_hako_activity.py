#!/usr/bin/env python3
"""Static gate for the Hako Activity sheet's data-model observer.

`ConnectionDataModel` starts with `isLoading = true`. Only `observe()` clears it and publishes
rows; the Hako copy of `ConnectionListView` dropped the `.task { await dataModel.observe() }`
that upstream wires, so the phone's Connection sheet stayed on the loading spinner forever.
This gate checks both copies keep the observer and that upstream's remains untouched.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import swift_directives  # noqa: E402

HAKO = "ApplicationLibrary/Views/HakoStyle/HakoConnectionListView.swift"
UPSTREAM = "ApplicationLibrary/Views/Connections/ConnectionListView.swift"
ROOT = "SFI/HakoPhoneRootView.swift"
SETTINGS = "ApplicationLibrary/Views/HakoStyle/HakoSettingView.swift"


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return "\n".join(re.sub(r"//.*", "", line) for line in text.split("\n"))


def resolved(root: str, relative: str, platform: str = "ios") -> str:
    with open(os.path.join(root, relative), encoding="utf-8") as handle:
        return strip_comments(swift_directives.resolve(handle.read(), platform))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", default=None)
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root or os.path.dirname(os.path.dirname(HERE)))
    failures: list[str] = []
    evidence: list[str] = []
    try:
        hako_ios = resolved(root, HAKO, "ios")
        hako_macos = resolved(root, HAKO, "macos")
        upstream = strip_comments(open(os.path.join(root, UPSTREAM), encoding="utf-8").read())
        root_ios = resolved(root, ROOT, "ios")
        settings_ios = resolved(root, SETTINGS, "ios")
    except (OSError, UnicodeDecodeError, swift_directives.DirectiveError) as error:
        print(f"[FAIL] missing-input: {error}", file=sys.stderr)
        return 2
    observe = "await viewModel.dataModel.observe()"
    for name, text in (("ios", hako_ios), ("macos", hako_macos)):
        if observe not in text or ".task" not in text:
            failures.append(f"HakoConnectionListView ({name}) has no .task calling {observe}")
        if ".onDisappear" not in text or "viewModel.disconnect()" not in text:
            failures.append(f"HakoConnectionListView ({name}) lost its onDisappear disconnect")
        if "HakoConnectionDataObserver" not in text:
            failures.append(f"HakoConnectionListView ({name}) lost HakoConnectionDataObserver")
        evidence.append(f"{HAKO} ({name}): observe={observe in text} task={'.task' in text}")
    if observe not in upstream or ".task" not in upstream:
        failures.append(f"{UPSTREAM} lost its dataModel.observe() .task")
    evidence.append(f"{UPSTREAM}: observe={observe in upstream}")
    settings_ok = (
        ".environment(\\.pendingSettingsPage, $pendingSettingsPage)" in root_ios
        and "pendingSettingsPage = page" in root_ios
        and "selection = .settings" in root_ios
        and "pendingSettingsPage?.wrappedValue" in settings_ios
    )
    if not settings_ok:
        failures.append(
            "HakoPhoneRootView does not pass a requested SettingsPage through "
            "pendingSettingsPage to HakoSettingView"
        )
    evidence.append(
        f"{ROOT}: pendingSettingsPage env="
        f"{'.environment(\\.pendingSettingsPage, $pendingSettingsPage)' in root_ios} "
        f"assignment={'pendingSettingsPage = page' in root_ios}"
    )
    if failures:
        for line in failures:
            print(f"[FAIL] {line}")
        return 1
    print("PASS: Hako connection list observes ConnectionDataModel and More receives pending settings routes")
    for line in evidence:
        print(f"  {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
