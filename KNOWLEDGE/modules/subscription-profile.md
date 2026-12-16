# Profiles, imports, subscriptions

Profile import/export/UI belongs in the shared profile/database/network services; Hako supplies phone presentation. The fork's subscription work preserves usage metadata across parse, refresh/merge, persistence and display. `Tests/HakoSubscriptionUsage` is a SwiftPM package intended to test this seam with linked real sources plus stubs.

## Import presentation is a product trap, and it is gated

The phone's profile import must **not** be presented inside the modal form. `6240a74` routed
Hako profile imports outside it, and `747a5d8` added a guard for the rule. The reasoning is the
SwiftUI form-embedding class of bug: a navigation destination presented inside a `Form` inherits
the form's layout and pushes the row content into a container that cannot express it.

`audit_apple_ui_boundary.py` carries this as the `form-pages-are-not-embedded` check, which is
green at this baseline. This is one of the few places the knowledge base records UI structure on
purpose, because it encodes a known product trap rather than a layout preference.

## Test route

`run-subscription-usage-tests.sh` and `link-test-sources.sh` define the local test route. At this
Windows baseline Swift tooling cannot execute the package: its sources are git symlinks and the
checkout has no symlink support, so `swift test` fails at compile regardless of toolchain. The
suite is therefore `BLOCKED_BY_ENVIRONMENT`, and historical green claims must not be promoted to
current execution evidence. See `modules/tests-audits.md`.

## Data semantics

Remote refresh policy and usage values may be absent or stale by design; UI must distinguish unavailable data from a successful zero value.

The three count strings that were missing at the previous baseline — `%lld groups`,
`%lld active`, `%lld unread` — are present now, and the wider localization defect behind them is
recorded in `modules/localization-branding.md`. `String(localized:)` returning its own key on a
miss is why those labels rendered English without any error.

## 2026-12-16 task-scoped refresh: iPhone self-signed profile import

**Scope and target.** This section is a task-scoped update at `9ed67b24ff3fffa573478a5ebe79844adbda9d23`
(including `2285d4f7b9bb29e6bcb9065db615017afc897e46` and the `cf9453d` Hako repair), not a full re-baseline of the knowledge
line. Source, project tree and executable gates are the evidence; no physical iPhone/iPad/Mac was
present on the construction host (`NEEDS_DEVICE`).

### Failure phases and the copy-mode fix

- **Picker phase (pending device-verification hypothesis).** The user-reported symptom is that,
  after a self-signed install, tapping a file in the picker produced no visible response. Source
  inspection shows both iPhone Hako profile imports (Add Configuration -> Import from File, and
  manual Create -> Choose JSON) used SwiftUI `.fileImporter`, whose underlying picker opens in
  place (`asCopy: false`). A plausible explanation consistent with the report is that a re-signed
  self-signed build cannot complete that open-in-place selection/callback; this task did not
  observe the device callback on hardware, so the exact failure mechanism remains
  `NEEDS_DEVICE`, not an established device fact. The implemented mitigation moves both entries
  to copy mode and stages/reads the app-owned copy.
- **Read phase.** The returned in-app copy is inside the app's own container, where
  `startAccessingSecurityScopedResource()` returns false. The shared read helper previously treated
  a false scope result as an error even for an app-owned copy; external provider URLs still need
  the required security-scoped access and a balanced stop.
- **Fix (`2285d4f`).** `ApplicationLibrary/Views/Abstract/CopyDocumentPicker.swift` constructs
  `UIDocumentPickerViewController(forOpeningContentTypes:allowedContentTypes, asCopy: true)` with
  an explicit delegate, single selection by default, and pick/cancel callbacks; cancel dismisses
  without an error and the picker can be reopened.
  `HakoNewProfileMenuView` (`.profile`/`.json`) and `HakoNewProfileView` (`.json`) use it on iOS.
  JSON selections are first copied to `tmp/ProfileImports/<UUID>/<original name>` through
  `Library/Shared/ImportedFileStaging.swift`, then handed to `LocalImportRequest`; BPF selections
  are read with `readDataWithRequiredAccess`. Successful creation cleans the staged copy.
  `Library/Shared/URL+SecurityScopedAccess.swift` reads app-owned container/tmp/App Group URLs
  directly, and keeps required security-scoped access with a balanced stop for external URLs.
  `NewProfileViewModel` uses `readStringWithRequiredAccess`; it still validates (`checkConfig`)
  before writing, reports errors, and leaves no partial profile behind. Manual Create also removes
  its staged JSON when the editor disappears without saving, and if the asynchronous staging
  finishes after the editor has already disappeared (`HakoNewProfileView` generation/visibility
  guard in `4a7dc8e`). If a save is already running when the editor disappears, cleanup waits
  until `viewModel.isSaving` becomes false, so the save's asynchronous read cannot race the
  staged copy's deletion (`72bf368`). Selecting a replacement file disables Create while staging;
  if a save captured the previous copy before the replacement finishes, removal of that previous
  copy is deferred until the save ends (`9ed67b2`).

### Preserved behavior and changed boundaries

- iPad/macOS `NewProfileView` and `NewProfileMenuView` keep their SwiftUI `.fileImporter`; QR scan,
  subscription, remote-profile and manual input paths are preserved.
- No change was made to document type declarations, `LSSupportsOpeningDocumentsInPlace`, Share
  Extension, signing entitlements, Bundle ID or App Group. The system Files app BPF open path is
  still a source-level route (`HakoPhoneRootView.openURL` / `SFI/MainView.openURL` use security-
  scoped Data reads) with a separate device evidence gap.
- Cancel/reopen, invalid JSON/BPF errors, staging cleanup and app-owned versus external URL access
  are covered by the static/executable gates below; actual Files/iCloud provider callbacks and
  save-then-relaunch loading remain `NEEDS_DEVICE` / `IOS-FI-01` / `IOS-FI-04`.
- **Shared model compatibility:** the task also fixes shared `GroupListViewModel`,
  `ConnectionListViewModel`, `SelectionOrdering`, `ExtensionEnvironments` and `TaildropView`
  (connection-generation latency tokens, expansion/selection rollback by operation identity,
  disconnect snapshot/loading cleanup, persisted Proxies search, single Taildrop alert binding).
  These are runtime behavior fixes shared with other consumers where those components are used;
  no JSON field/default, ABI or persistence format changes, so existing configurations remain
  compatible.

### Evidence index

| Evidence | Result at the task target | Class |
|---|---|---|
| `scripts/dev/check_apple_profile_import.py` | 6 checks PASS: copy-mode picker, Hako import/manual entries, shared save helper, sandbox access helper, upstream iPad/macOS picker preserved | `VERIFIED_STATIC` |
| `scripts/dev/test_check_apple_profile_import.py` | positive + 6 negative mutations behaved as designed | `VERIFIED_STATIC` |
| `check_apple_hako_ui_repairs.py` / `test_...` (follow-up `4a7dc8e`/`72bf368`/`9ed67b2`) | 15 checks PASS incl. staged-import exit/save/swap cleanup; positive + 27 negative mutations | `VERIFIED_STATIC` |
| Host `test_imported_file_staging.swift` (`9ed67b2`) | 7 checks PASS, incl. save-captured A remaining readable while replacement B completes | `VERIFIED_HOST` |
| `Tests/HakoSubscriptionUsage/Tests/CoreTests/GroupActionStateTests.swift` | old latency completion cannot clear a post-reconnect test; first expand failure cannot clear the third request; double failure restores server-confirmed expansion; stream overlay/confirmation (5 tests); added to the CI-run HakoSubscriptionUsage suite | `VERIFIED_UNIT` when the suite runs on macOS CI |
| `scripts/dev/test_imported_file_staging.swift` (Swift 6.3.3 on the Windows host) | staging/ownership/cleanup executable check PASS | host executable check |
| `audit_apple_ui_boundary.py --only form-pages-are-not-embedded` | PASS; profile editor is presented outside the modal Form | `VERIFIED_STATIC` |
| Hako iOS/macOS parse check | `checked=56 errors=0 undecidable=0` for both resolved platforms | `VERIFIED_STATIC` |
| Archived task evidence | `C:\Deepseek\审核交付\JiejieBox\iPhone自签IPA文件导入修复-2026-12-16\证据\` (`00` root-cause note, `01`-`26` logs and SHA-256 manifests) | task archive |

**Not established here:** real device picker callbacks, iCloud/Files provider behavior, re-signed
installation on an iPhone, and the system Files-app BPF open. Record those under `IOS-FI-01` /
`IOS-FI-04` until device evidence exists.
