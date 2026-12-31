import Foundation

/// Defaults for opt-in diagnostic recordings.
///
/// The v0.1.69 diagnostic build trains TestFlight and self-signed IPAs are the two
/// distribution channels whose builders set `TESTFLIGHT` / `SELFSIGN` respectively.
/// Those channels start Power Report by default so a fresh install can capture the
/// first tunnel start without requiring the tester to find the switch first. A normal
/// App Store archive, a Debug build, and every stored explicit preference keep the
/// upstream behaviour. Only the default changes: turning Power Report off writes
/// `false` and is never overwritten by this value.
public enum DiagnosticDefaults {
    public static var powerReportEnabled: Bool {
        #if TESTFLIGHT || SELFSIGN
            true
        #else
            false
        #endif
    }
}
