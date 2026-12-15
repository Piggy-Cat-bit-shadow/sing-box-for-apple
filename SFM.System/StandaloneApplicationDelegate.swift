import AppKit
import Foundation
import Libbox
import Library
import MacLibrary

class StandaloneApplicationDelegate: ApplicationDelegate {
    func applicationWillFinishLaunching(_: Foundation.Notification) {
        #if JIEJIE_NATIVE_TUN
            // The certificate-free native-TUN release product. There is no System
            // Extension and no RootHelper to install, and `useSystemExtension` must stay
            // false: every settings page keys the NE/helper presentation on it, and this
            // build's privileged peer is the administrator-installed launchd service.
            //
            // Nothing is started here on purpose. The GUI's normal `ExtensionProfile.load`
            // path returns the native profile, and `start()` talks to the service only when
            // the user asks for a tunnel. Launching the app must not create a VPN profile.
        #else
            Variant.useSystemExtension = true
            setXPCDialer(CommandXPCDialer.shared)
            Task {
                await setupSystemExtension()
                await HelperServiceManager.updateRootHelperIfNeeded()
                UserServiceEndpointPublisher.shared.start()
            }
        #endif
    }

    #if !JIEJIE_NATIVE_TUN
        private nonisolated func setupSystemExtension() async {
            do {
                if await SystemExtension.isInstalled() {
                    if let result = try await SystemExtension.install() {
                        if result == .willCompleteAfterReboot {
                            return
                        }
                    }
                }
            } catch {
                NSLog("setup system extension error: \(error.localizedDescription)")
            }
        }
    #endif
}
