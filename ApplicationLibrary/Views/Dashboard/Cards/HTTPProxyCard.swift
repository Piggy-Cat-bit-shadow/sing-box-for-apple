import Library
import SwiftUI

public struct HTTPProxyCard: View {
    /// The card surface this card is drawn on, if the caller supplied one.
    ///
    /// HAKO is the phone's presentation layer and is not the shared component's own
    /// language, so the surface is the caller's choice rather than this type's default. A
    /// caller that says nothing gets the standard surface, which is what this card looked like
    /// before the phone's page asked for anything - so `OverviewView` and the desktop's
    /// card grid, which share this type, are untouched by the phone's styling.
    ///
    /// Only the wrapper differs between the two. The row, the toggle, the bindings and the
    /// toggle action below are one implementation, evaluated the same way in both cases. The
    /// builder is populated by the page that owns the surface, so no HAKO type is named here.
    @EnvironmentObject private var profile: ExtensionProfile
    @Binding private var systemProxyAvailable: Bool
    @Binding private var systemProxyEnabled: Bool
    private let surfaceBuilder: DashboardCardSurfaceBuilder?
    private let onToggle: (Bool) async -> Void

    public init(
        systemProxyAvailable: Binding<Bool>,
        systemProxyEnabled: Binding<Bool>,
        surface: DashboardCardSurfaceBuilder? = nil,
        onToggle: @escaping (Bool) async -> Void
    ) {
        _systemProxyAvailable = systemProxyAvailable
        _systemProxyEnabled = systemProxyEnabled
        surfaceBuilder = surface
        self.onToggle = onToggle
    }

    @ViewBuilder
    public var body: some View {
        if let surfaceBuilder {
            surfaceBuilder(AnyView(cardContent))
        } else {
            standardSurface
        }
    }

    /// The surface this card has always had, unchanged: `DashboardCardView` at its own
    /// metrics. This is the default, and the one the phone is the only caller *not* to use.
    private var standardSurface: some View {
        DashboardCardView(title: "") {
            content
        }
    }

    /// The inner content the page-owned surface wraps.
    ///
    /// `DashboardCardView`'s own padding and width, so nothing but the surface changes when a
    /// caller supplies a builder.
    private var cardContent: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The card's one row: the icon and name, and the switch. The only implementation of
    /// this card's content, shared by both surfaces.
    private var content: some View {
        HStack {
            DashboardCardHeader(icon: "network", title: "System HTTP Proxy")
            Spacer()
            Toggle(isOn: $systemProxyEnabled) {}
                .labelsHidden()
            #if os(macOS)
                .toggleStyle(.switch)
            #endif
                .onChangeCompat(of: systemProxyEnabled) { newValue in
                    Task {
                        await onToggle(newValue)
                    }
                }
        }
    }
}
