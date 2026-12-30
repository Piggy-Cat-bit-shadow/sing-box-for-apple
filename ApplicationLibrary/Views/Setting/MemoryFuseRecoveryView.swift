#if os(iOS)
    import Library
    import Perception
    import SwiftUI

    /// App-internal recovery surface. It does not depend on notification permission: the same
    /// notice and manual Reconnect action remain visible when alerts are denied.
    struct MemoryFuseRecoveryView: View {
        @EnvironmentModel private var environments: ExtensionEnvironments
        @StateObject private var integration = MemoryFuseAppIntegration.shared
        @Environment(\.openURL) private var openURL

        var body: some View {
            FormView {
                if let notice = integration.notice {
                    Section("VPN Safety Recovery") {
                        Label(notice.title, systemImage: "exclamationmark.shield.fill")
                            .foregroundStyle(.orange)
                        Text(notice.appMessage)
                        Button {
                            Task { await integration.reconnectManually(profile: environments.extensionProfile) }
                        } label: {
                            Label("Reconnect manually", systemImage: "arrow.clockwise.circle.fill")
                        }
                        .disabled(integration.isReconnecting || environments.extensionProfile == nil)
                        if integration.isReconnecting {
                            HStack {
                                ProgressView()
                                Text("Starting a fresh manual session…")
                            }
                        }
                        if let errorMessage = integration.errorMessage {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                        }
                        Text("Reconnect is one-time. On Demand, widgets and settings shortcuts cannot clear protection.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Memory-Fuse Protection Policy") {
                    Text(integration.abnormalExitText)
                    Text(integration.directTrafficText)
                        .foregroundStyle(.secondary)
                    Text("Memory-fuse protection is active for this build. Automatic reconnect stays paused until you choose Reconnect manually.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Safety Notifications") {
                    Text(integration.purposeText)
                    Toggle("I understand: notifications are optional foreground safety notices", isOn: Binding(
                        get: { integration.purposeAccepted },
                        set: { integration.setPurposeAccepted($0) }
                    ))
                    Toggle("Notify me about safety recovery", isOn: Binding(
                        get: { integration.notificationsEnabled },
                        set: { enabled in
                            Task { await integration.setNotificationsEnabled(enabled) }
                        }
                    ))
                    .disabled(!integration.purposeAccepted)
                    Text(integration.permissionSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let url = integration.settingsURL {
                        Button("Open Notification Settings") {
                            openURL(url)
                        }
                    }
                }
            }
            .navigationTitle("Memory Fuse Recovery")
            .task {
                let profile = environments.extensionProfile
                await integration.bootstrap(profile: profile)
                await integration.reconcile(.foreground, profile: profile)
            }
        }
    }
#endif
