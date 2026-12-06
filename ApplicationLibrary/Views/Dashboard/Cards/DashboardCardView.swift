import SwiftUI

public struct DashboardCardView<Content: View>: View {
    private let title: String
    @ViewBuilder private let content: () -> Content

    /// Which surface this card is drawn on, if the page supplied one. Read from the container
    /// rather than passed by each card, so that every card on one page is guaranteed to agree -
    /// see `DashboardCardSurfaceBuilder`.
    @Environment(\.dashboardCardSurface) private var surfaceBuilder

    public init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    @ViewBuilder
    public var body: some View {
        if let surfaceBuilder {
            surfaceBuilder(AnyView(paddedContent))
        } else {
            standardSurface
        }
    }

    /// The surface the dashboard grid has always drawn: `cardStyle()` at this card's own metrics.
    @ViewBuilder
    private var standardSurface: some View {
        paddedContent
            .cardStyle()
    }

    private var paddedContent: some View {
        VStack(alignment: .leading, spacing: title.isEmpty ? 0 : 12) {
            if !title.isEmpty {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(tvOS)
            .padding(EdgeInsets(top: 20, leading: 26, bottom: 20, trailing: 26))
        #else
            .padding(16)
        #endif
    }
}
