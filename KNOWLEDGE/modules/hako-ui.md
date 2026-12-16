# Hako UI, design provenance and the generator hazard

## Ownership

`ApplicationLibrary/Views/HakoStyle/` is the iPhone-only presentation boundary — **54**
Swift files. `HakoPageContent` is the primary route seam, and
`SFI/HakoPhoneRootView.swift` is the only entry point. The whole Hako presentation is
reachable from exactly one call site, the page switch in `HakoPageContent`.

`hakoTitle` and `hakoPrimary` live in two small extensions inside the namespace rather
than in the shared `NavigationPage`, so that the iPad sidebar, the iPad tab bar and the
Mac sidebar keep upstream's vocabulary.

## Three provenance references that are not interchangeable

| Reference | SHA | What it is | Resolvable here? |
|---|---|---|---|
| `hako-ui` | `c1935cff77246f97498400f5a0a7f430cfabbd55` | the fork's own **port reference line**; what the parity/migration audits compare against | yes — via tag `archive/hako-design-v1` (the branch is gone) |
| `Hako-Client` (GPL-3.0, `TokenPLS/Hako-Client`) | `62aa2f2fedffd46c245d5a87d2258c24bef3cd82` | the **original visual design source** the design system was extracted from | **no** — different repository |
| `iphone-hako-ui-freeze-v1` | annotated tag → `fc7f77b82a7ca432294addfa001fcacfd5776223` | a reviewed freeze of the *old* phone surface | yes, but see below |

Files whose headers name `Hako-Client`/`62aa2f2f` — i.e. files carrying **extracted
design**, not ported structure: `HakoTheme`, `HakoSurface`, `HakoRow`, `HakoCard`,
`HakoStatus`, `HakoEmptyState`, `HakoHomeView`, `HakoPrimaryShell`, `HakoData`.

Files whose provenance is recorded against `hako-ui@c1935cf`: the migration and parity
tooling (`audit_hako_lossless_parity.py`, `check_generated_headers.py`,
`check_platform_structure.py`, `original_type_names.py`).

### AI caution: the freeze tag is not a regression baseline

`iphone-hako-ui-freeze-v1` points at a commit on the abandoned `hako-ui` line and is
**not an ancestor of HEAD**. The product branch descends from `upstream/dev`
(`089d35e6`) and deliberately diverges from the tag — for example `SFI/MainView.swift`
at HEAD is byte-identical to upstream's and differs from the tag's version (`0297c8e`).
The tag's own guard script path exists only under `docs/pending/`, and its
`FIXED_UPSTREAM_SHA` (`3cc0835f…`) is absent from this object store, so the guard cannot run
here at all.

Use the tag as provenance for a **superseded** surface. Never as a "current code must
equal this" comparison.

## The generator hazard — read this before running any migration script

The largest single source of churn in this repository's history is one defect class:
**the migration generators collapse platform conditionals.** Roughly two dozen commits
in the history say "restore the guards" for this reason.

Mechanism, **re-verified at the current baseline**:

- `scripts/dev/swift_directives.py` `resolve()` (line 221) deletes `#if`/`#endif` pairs and
  keeps one branch.
- `port_hako_components.py` (1 call), `port_hako_secondary.py` (2) and
  `port_tools_and_more.py` (1) **all still call `resolve()`**.
- The shared-target gate that prevents this — `swift_directives.py` `preserve()` (line 340) —
  is used by **only one** generator (`migrate_secondary_page.py`, 2 calls).

Consequences that have actually happened, and are recorded in the repository:

- `MIGRATION-SAFETY-CONTRACT.md` documents that `port_tools_and_more.py --regenerate`
  reverted every restored `#if !os(tvOS)` guard and reintroduced ungated
  `import UIKit`, **with exit status 0**.
- Until `fd27efe`, the generators silently overwrote files rather than refusing.

So a generator can return success while making the tree less correct. The rules that
follow:

1. **Never re-run a generator over a file that has been manually repaired** without
   first diffing the generator's output against the current file.
2. A generated candidate is a *candidate*. The explicit replacement/hash authorization
   in the tooling exists to stop a regeneration from reversing later manual repairs.
3. `#if` guards in `HakoStyle/*.swift` are not decoration. `ApplicationLibrary` is built
   for tvOS as well, so all 54 Hako files must compile on a platform that never routes
   to them. That is why the platform-guard gates exist.
4. Prefer `migrate_secondary_page.py` (which uses `preserve()`) over the other port
   scripts when regenerating, and never regenerate a whole directory.

The hazard is not historical: the same six commits that repaired the migration's damage
(`9adb1f8`, `f03efe6`, `631c4fc`, `5855501`, `7b7d638`, `7b7d638`'s neighbours) are in the
delta this refresh absorbed.

## Generated vs hand-written

**32 of the 54** files carry a header naming `scripts/dev/migrate_secondary_page.py` and saying
"re-run that rather than editing here". Other headers name
`restore_file_level_guards.py`, `port_tools_and_more.py`, `port_hako_pages.py`,
`port_hako_components.py`, `restore_picker_guards.py`, `make_hako_profile_picker.py`.

Two provenance gaps to keep:

- One header names `scripts/dev/restore_terminal_guards.py`, **which does not exist** in the
  checkout. That file's provenance line cannot be re-run. Treat it as hand-maintained.
- `check_generated_headers.py` verifies that every generated header names a source path that
  exists at the pinned original. At this baseline it reports **33 portable headers, 0 naming a
  path that does not exist**. Run it after any regeneration.

## Evidence boundary

| Tool | Establishes | Does not establish |
|---|---|---|
| `audit_hako_lossless_parity.py` | designated UI tokens per page; byte-parity for the 9 design-system files | pixel parity, layout, touch behaviour — and it **cannot distinguish an intentional key rename from a removed string** (see below) |
| `audit_apple_ui_boundary.py` | routing, isolation, upstream-file parity, project membership, branding | compilation, rendering |
| `check_hako_macos_parse.py` / `gate_hako_platform_imports.py` | platform-guard decisions for **ios and macos** | anything about tvOS (no condition table) |
| `dup_module_scope.py` | candidate duplicate module-scope names | whether they are defects |

### The parity audit is red at this baseline, and the reason matters

Re-run at this refresh: `coverage: 4 of 6 page(s) compared`, `lost UI tokens: 2`, verdict
`PARTIAL`, exit 1. The two "lost" tokens are `'Remote control'` (Home) and
`'Out of Memory Report'` (Tools), and **both were renamed to upstream's spelling on purpose**
by `467f8ea`, which fixed a half-English zh-Hans interface:

```text
HakoHomeView:           "Remote control"        -> "Remote Control"   (upstream key, zh-Hans 远程控制)
HakoOOMReportListView:  "Out of Memory Report"  -> "OOM Report"       (upstream key, 内存不足报告)
```

`String(localized:)` answers a miss by returning the key, so the old spellings compiled, ran,
and rendered English in every locale. The audit compares literal substrings as a set and has no
concept of a key rename, so it sees a removal. The same run also flags `HakoData.swift`
(952 lines vs the original's 920) and `HakoRow.swift` (874 vs 855) in the design-system byte
comparison, and compares `HakoPrimaryShell.swift` by tokens with a recorded reason.

**Do not "restore" the old strings to make this gate green** — that re-breaks localization.
The previous baseline recorded this gate as green with `0` lost tokens; that greenness is
gone, and it was not a UI improvement that removed it.

### AI caution: a non-zero exit is not automatically a defect

Two gates are red **by decision**, not by regression:

- `check_hako_macos_parse.py --platform tvos` — exits 1 with 54 files `NOT CHECKED`,
  because `swift_directives.PLATFORMS` has no `tvos` entry.
- `report_hako_platform_api.py --check` / `gate_hako_platform_imports.py --check` —
  exit 1 with **62** `undecidable on tvos` entries (61 at the previous baseline) for the same
  reason.

Every one of those sits inside a region tvOS provably never compiles. This is
**accepted because the tvOS *UI* is out of scope**, and it is recorded in
`docs/HAKO-ROUND9-REMAINING-FAILURES.md`. `--platform ios` is green
(`checked=54 errors=0 undecidable=0`). Do not "fix" these by registering tvOS as a
platform unless the scope decision changes.

`dup_module_scope.py` **now exits 0** with `module-scope names declared in the shared tree: 0`
and "no module-scope name is declared both in HakoStyle/ and outside it". The previous baseline
recorded it as a false red returning 1 with 18 legal findings; that state no longer exists.
The enforced gate on the same tree (`audit_apple_ui_boundary.py` check
`shared-declaration-duplicates`) also passes.

`docs/APPLE-HAKO-VISUAL-ACCEPTANCE.md` holds the hardware checklist and remains
`NEEDS_DEVICE`.

## 2026-12-16 task-scoped refresh: full Hako UI audit repairs

**Scope and target.** This is a task-scoped update at `9ed67b24ff3fffa573478a5ebe79844adbda9d23`
on `main` (with `cf9453d`, `05a423d` and `2285d4f` in its chain), not a full re-baseline of the
2026-10-12 knowledge line. At the target the Hako directory contains **56** Swift files;
`HakoStyle/` remains the iPhone-only presentation boundary and `SFI/HakoPhoneRootView.swift` the
only phone entry. The iPhone-only ownership rule and the generator hazard above still apply.

### Defects repaired in `cf9453d`

Six read-only audits (views/actions/Home/Activity/Settings/Tools) plus source verification found
wiring/state defects that static parity did not catch:

- **Profile/Home:** the pending remote-profile import (`environments.pendingImportRemoteProfile`)
  now has a Hako sheet (`HakoImportRemoteProfileSheet` -> `HakoNewProfileView`) presented by
  `HakoPhoneRootView`; remote-control mode now branches Home to the shared `RemoteDashboardView`
  instead of local tunnel/profile controls; the iOS 15-25 profile picker carries the Update All /
  Add Configuration actions and `HakoNewProfileSheetContent`; Home Cards dismissal posts
  `profileUpdate` so card configuration reloads; `showsHTTPProxyCard` respects enabled cards and
  the connected-strict gate; cold-launch/root observation refreshes the proxy snapshot; edit-profile
  change tracking includes iCloud path and auto-update interval; no-profile Home passes and prefers
  `profileLoadFailure`.
- **Logs/connections/groups:** Logs "To File" calls `prepareLogFile(export: true)` at both menu
  sites (no premature `showFileExporter` write) and a dismissed search clears the hidden query;
  Activity and Proxies observe `commandClient.isConnected` and call the new
  `markServiceDisconnected()` reset; Close All Connections is no longer disabled by an empty
  filtered list; Proxies search expansion is a local search override (not mutating real group
  expansion), search text persists in `ExtensionEnvironments.groupSearchText`, group selection and
  expansion roll back to confirmed state on failure, overlapping latency tests are reference
  counted, and the per-member test control disables while testing.
- **Terminal/tools/settings:** terminal shows loading for `.running && !hasReceivedOutput`, overlays
  an empty session container, follows the terminal background/overlay color scheme; Ghostty's iOS
  "Always Show Symbol Bar" setting is loaded/toggled/persisted; Taildrop folds `inbox.alert` and
  local `alert` into one binding in both the Hako and shared views and advances failed-send alerts;
  On Demand rules gain context-menu Move Up/Down, editor Delete Rule, DNS/URL validation and
  normalization; the tunnel page persists switches when no profile is installed; deleting a
  selected imported font clears the parent selection; read-only USB/IP servers hide the provider
  footer; Hang report kind survives the crash list.
- **Shared-file boundary:** the shared fixes are on the audit's reviewed list:
  `ApplicationLibrary/Views/Tools/TaildropView.swift` (single alert binding),
  `ApplicationLibrary/Views/Groups/GroupListViewModel.swift`,
  `ApplicationLibrary/Views/Connections/ConnectionListViewModel.swift`,
  `Library/Network/ExtensionEnvironments.swift` and
  `Library/Network/SelectionOrdering.swift` (`resetForNewConnection`, which keeps request IDs
  monotonic while dropping pending/revision state). No Hako symbol was added to an
  upstream-reachable shared page.
- **Review follow-up in `4a7dc8e` (Codex round):** latency-test spinners are now reference counted
  behind a per-connection generation (`LatencyTestTracker`), so a task that finishes after a
  disconnect/reconnect cannot clear a newer test's spinner; group expansion failures roll back
  only when their operation identity is still the latest (`GroupExpandRequestTracker`), so a fast
  expand/collapse/expand sequence cannot let an older failure clear the newest request; and the
  manual-create staged JSON copy is removed when the editor disappears, including when staging
  finishes after exit. The pure state types live in `Library/Network/GroupActionState.swift`;
  `GroupActionStateTests` was added to the CI-run HakoSubscriptionUsage `CoreTests` suite.
- **Second review follow-up in `72bf368`:** the latest expand failure now restores the daemon's
  last confirmed value (`confirmedValue(for:)`), not the previous optimistic value, so a double
  failed expand/collapse tap lands on the server-confirmed state; stream snapshots update the
  confirmed value and keep a different pending operation overlaid. Manual-create exit cleanup
  waits while `viewModel.isSaving` is true, so the save's asynchronous read cannot race deletion
  of the staged JSON copy. The Hako gate adds `profile-save-exit-race` and
  `expand-confirmed-rollback` negatives (25 total).
- **Third review follow-up in `9ed67b2`:** Create is disabled while a replacement JSON is staging,
  and when a replacement finishes while a save is running, removal of the saved-captured previous
  copy waits for `viewModel.isSaving` to end; host staging test adds the save-A/replacement-B
  counterexample (7 checks). Hako gate adds `profile-swap-create-gate` and
  `profile-swap-cleanup-defer` negatives (27 total).

### Evidence and limits

- New gate `scripts/dev/check_apple_hako_ui_repairs.py`: **15 checks PASS** (remote import sheet,
  remote-control Home, legacy picker Add, home proxy/cards, logs export/search, terminal loading/
  theme, Ghostty symbol bar, profile failure/edit tracking, tunnel/font/USBIP, Taildrop single
  alert, On Demand rules, Activity/Proxies disconnect and rollback, hang report metadata,
  profile-import staging lifetime).
- Its negative suite `scripts/dev/test_check_apple_hako_ui_repairs.py` runs the positive tree plus
  **27 mutations**, each failing the gate as designed.
- Existing `check_apple_hako_activity.py` (observer and pendingSettingsPage) and its 3 negative
  cases still pass; profile-import gate and negative suite still pass; selected boundary audits
  (`no-reverse-dependency`, `shared-declaration-duplicates`, `project-membership`,
  `form-pages-are-not-embedded`, `hako-page-coverage`, `hako-feature-preservation`,
  `reverse-routing-derived`, `hako-type-has-caller`) pass; Swift structure check is balanced for
  all changed files; Hako iOS/macOS parse is `56/0/0`.
- **Not established here:** these are static source-shape and syntax checks, not Swift type
  checking, App Store/TestFlight build, runtime rendering or device behavior. CI build results and
  the no-device boundary are recorded in the task ledger; `docs/APPLE-HAKO-VISUAL-ACCEPTANCE.md`
  and iPhone UI behavior remain `NEEDS_DEVICE`.
