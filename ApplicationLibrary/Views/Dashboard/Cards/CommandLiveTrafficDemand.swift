import Library
import SwiftUI

/// Holds a live-traffic lease for exactly as long as SwiftUI keeps this view's task alive.
/// `.task` is cancelled on disappearance, so its `defer` releases the lease even when teardown
/// happens during backgrounding; repeated presentations cannot leave demand behind.
private struct CommandLiveTrafficDemandModifier: ViewModifier {
    let commandClient: CommandClient

    func body(content: Content) -> some View {
        content.task {
            let lease = commandClient.acquireLiveTrafficLease()
            defer {
                commandClient.releaseLiveTrafficLease(lease)
            }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 3_600_000_000_000)
                } catch {
                    break
                }
            }
        }
    }
}

extension View {
    func commandLiveTrafficDemand(_ commandClient: CommandClient) -> some View {
        modifier(CommandLiveTrafficDemandModifier(commandClient: commandClient))
    }
}
