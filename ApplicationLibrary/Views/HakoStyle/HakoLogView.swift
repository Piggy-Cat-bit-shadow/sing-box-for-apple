//
//  HakoLogView.swift
//  ApplicationLibrary
//
//  The phone's Logs page, from `hako-ui` @ `c1935cf`.
//
//  # Why this is a copy rather than a wrapper
//
//  The reference's change is a rewrite of the page rather than a decoration of it: `LogView.swift`
//  is 621 lines upstream and 654 in the reference, and the reference version is the
//  page. A wrapper would have had to reimplement it anyway.
//
//  So the page lives here, in the fork's own namespace, reachable only from the phone. Upstream's
//  `ApplicationLibrary/Views/Log/LogView.swift` stays upstream's, which is
//  what keeps an iPad and a Mac on upstream's presentation.
//
//  # What is deliberately not here
//
//  The pages this one leads to. Every one of them is still upstream's: the reference's change to each
//  is a single modifier or a single row, and the page a user lands on is what this slice delivers.
//  The list, with what each needs, is in `docs/HAKO-LOSSLESS-PARITY-AUDIT.md`.
//
//  Generated from `c1935cf` by `scripts/dev/port_tools_and_more.py`. That script resolves the
//  reference's platform conditionals for iPhone and drops the declarations the shared tree already
//  owns; re-run it rather than editing here, or the next run will disagree with this file.
//

import Perception
import Library
import SwiftUI

    import UniformTypeIdentifiers

#if canImport(UIKit)
    import UIKit
#endif


public struct HakoLogView: View {
    @EnvironmentModel private var environments: ExtensionEnvironments

    public init() {}

    public var body: some View {
        WithPerceptionTracking {
        HakoLogViewContent(commandClient: environments.commandClient, initialSearchText: environments.logSearchText)
            // Logs is pushed inside the Tools tab, so it wears the detail chrome: a
            // circular back control, an inline centred title, and no root tab bar. It
            // previously had none of the three, which is how it ended up with the
            // platform's chevron while every page that adopted the design system had a
            // disc.
            .hakoNavigationChrome(title: String(localized: "Logs"))
        }
    }
}

private struct HakoLogViewContent: View {
    @EnvironmentModel private var environments: ExtensionEnvironments
    /// The shell's own page selection.
    ///
    /// Appearing is not proof that this page is the one on screen: the tab shell keeps a tab's
    /// navigation stack alive, so a Logs page can be pushed, left behind by a tab switch, and still be
    /// in the hierarchy. The selection is the state of record, and it is what the store is told.
    @Environment(\.selection) private var selection
    @StateObject private var viewModel: LogViewModel

        @State private var remoteServers: [RemoteServer] = []


    init(commandClient: CommandClient, initialSearchText: String = "") {
        _viewModel = StateObject(wrappedValue: LogViewModel(commandClient: commandClient, searchText: initialSearchText))
    }

    var body: some View {
        WithPerceptionTracking {


            contentWithToolbar
                .onDisappear {
                    viewModel.setPageVisible(false)
                    environments.logSearchText = viewModel.searchText
                }
                .alert($viewModel.alert)
                .background(
                    HakoLogExportView(
                        dataModel: viewModel.dataModel,
                        alert: $viewModel.alert
                    )
                )

                .onAppear {
                    viewModel.setPageVisible(selection.wrappedValue == .logs)
                    if !viewModel.searchText.isEmpty {
                        viewModel.isSearching = true
                    }
                    Task { await reloadRemoteServers() }
                }
                .onChangeCompat(of: viewModel.isSearching) { searching in
                    if !searching && !viewModel.searchText.isEmpty {
                        viewModel.searchText = ""
                    }
                }
                .onChangeCompat(of: selection.wrappedValue) { page in
                    viewModel.setPageVisible(page == .logs)
                }
                .onReceive(NotificationCenter.default.publisher(for: .remoteServersUpdated)) { _ in
                    Task { await reloadRemoteServers() }
                }


        }
    }


        private var searchableContent: some View {
            HakoLogContentInnerView(dataModel: viewModel.dataModel, viewModel: viewModel)
                .applySearchable(text: $viewModel.searchText, isSearching: $viewModel.isSearching, shouldShow: viewModel.isSearching)
        }

        /// The iOS 15 fallback must be excluded from macOS builds entirely: with
        /// `if #available(iOS 16.0, *)` the else branch is compile-time dead on macOS,
        /// where the compiler permits unavailable declarations, so the Xcode 27 SDK
        /// resolved the HStack's ViewBuilder.buildBlock to the macOS 26-only
        /// `TupleContent` overload. That type still lands in this view's `Body`
        /// associated type witness, and demangling it aborts on macOS < 26
        /// (TestFlight crash in swift_getAssociatedTypeWitness).
        @ViewBuilder
        private var contentWithToolbar: some View {

                if #available(iOS 16.0, *) {
                    groupedToolbarContent
                } else {
                    // iOS 15 renders only one trailing toolbar entry; group all buttons into a single item
                    searchableContent.toolbar {
                        ToolbarItem {
                            HStack {
                                toolbarButtons
                                logMenu
                            }
                        }
                    }
                }


        }

        private var groupedToolbarContent: some View {
            searchableContent.toolbar {
                ToolbarItemGroup {
                    toolbarButtons
                    logMenu
                }
            }
        }

        @ViewBuilder
        private var toolbarButtons: some View {
            if #available(iOS 17.0, macOS 14.0, *) {
                Button(action: viewModel.toggleSearch) {
                    Label("Search", systemImage: "magnifyingglass")
                }
            }
            Button(action: viewModel.togglePause) {
                Label(
                    viewModel.isPaused ? NSLocalizedString("Resume", comment: "Resume log auto-scroll") : NSLocalizedString("Pause", comment: "Pause log auto-scroll"),
                    systemImage: viewModel.isPaused ? "play.circle" : "pause.circle"
                )
            }
        }

        private var logMenu: AnyView {
            // The original's own condition, restored: the outer gate is `#if !os(tvOS)` because
            // `HakoLogMenuView` is declared under that condition - as the original's `LogMenuView` is, at
            // `up-hako@c1935cf .../Log/LogView.swift:153-335` - and the inner `#if canImport(UIKit)` is what
            // selects between the `UIViewRepresentable` button and the plain menu. Two conditions, one
            // question each: the outer one is "does this type exist here", the inner one is "which variant".
            // Gating only on `canImport(UIKit)` asked the tvOS compiler for `HakoLogMenuView`, which does not
            // exist there.
            #if !os(tvOS)
                #if canImport(UIKit)
                    if #available(iOS 16.0, *) {
                        return AnyView(HakoLogMenuButton(
                            viewModel: viewModel,
                            remoteServers: remoteServers,
                            activeRemoteServerID: environments.remoteServer?.id,
                            onSelectLocalDevice: { environments.exitRemoteControl() },
                            onSelectRemoteServer: { server in
                                guard environments.remoteServer?.id != server.id else { return }
                                environments.enterRemoteControl(server)
                            }
                        ))
                    } else {
                        // UIViewRepresentable views collapse to zero size in iOS 15 toolbars
                        return AnyView(HakoLogMenuView(viewModel: viewModel, remoteServers: remoteServers))
                    }
                #else
                    return AnyView(HakoLogMenuView(viewModel: viewModel))
                #endif
            #endif
        }


            /// The remote-control servers the log menu may switch to.
            ///
            /// A failed read is reported rather than flattened into an empty list: the menu would
            /// otherwise lose every server entry and show only "Local Device", which is the
            /// command client's own state misreported as a configuration state. The sibling pages
            /// that read the same list report the failure the same way (`HakoRemoteControlView`,
            /// `HakoAppView`).
            private func reloadRemoteServers() async {
                do {
                    remoteServers = try await RemoteServerManager.list()
                } catch {
                    remoteServers = []
                    viewModel.alert = AlertState(action: "load remote server list", error: error)
                }
            }


}


        #if canImport(UIKit)
        private struct HakoLogMenuButton: UIViewRepresentable {
            let viewModel: LogViewModel
            let remoteServers: [RemoteServer]
            let activeRemoteServerID: Int64?
            let onSelectLocalDevice: () -> Void
            let onSelectRemoteServer: (RemoteServer) -> Void
            @Environment(\.colorScheme) private var colorScheme

            func makeUIView(context _: Context) -> UIButton {
                let button = UIButton(type: .system)
                let config = UIImage.SymbolConfiguration(scale: .large)
                button.setImage(UIImage(systemName: "line.3.horizontal.circle", withConfiguration: config), for: .normal)
                if #available(iOS 26.0, *) {
                    button.tintColor = colorScheme == .dark ? .white : .black
                }
                button.showsMenuAsPrimaryAction = true
                button.menu = createMenu()
                button.setContentHuggingPriority(.required, for: .horizontal)
                button.setContentCompressionResistancePriority(.required, for: .horizontal)
                return button
            }

            func updateUIView(_ uiView: UIButton, context _: Context) {
                uiView.menu = createMenu()
                if #available(iOS 17.0, *) {
                    uiView.tintColor = colorScheme == .dark ? .white : .black
                }
            }

            private func createMenu() -> UIMenu {
                let logLevelActions = [
                    UIAction(
                        title: NSLocalizedString("Default", comment: "Log level filter default option"),
                        state: viewModel.selectedLogLevel == nil ? .on : .off
                    ) { _ in
                        viewModel.selectedLogLevel = nil
                    },
                ] + LogLevel.allCases.map { level in
                    UIAction(
                        title: level.name,
                        state: viewModel.selectedLogLevel == level.rawValue ? .on : .off
                    ) { _ in
                        viewModel.selectedLogLevel = level.rawValue
                    }
                }

                let logLevelMenu = UIMenu(
                    title: NSLocalizedString("Log Level", comment: ""),
                    image: UIImage(systemName: "slider.horizontal.3"),
                    children: logLevelActions
                )

                let saveActions = [
                    UIAction(
                        title: NSLocalizedString("To Clipboard", comment: ""),
                        image: UIImage(systemName: "doc.on.clipboard")
                    ) { _ in
                        viewModel.dataModel.copyToClipboard()
                    },
                    UIAction(
                        title: NSLocalizedString("To File", comment: ""),
                        image: UIImage(systemName: "arrow.down.doc")
                    ) { _ in
                        Task { await viewModel.dataModel.prepareLogFile(export: true) }
                    },
                    UIAction(
                        title: NSLocalizedString("Share", comment: ""),
                        image: UIImage(systemName: "square.and.arrow.up")
                    ) { _ in
                        Task { await viewModel.dataModel.prepareLogFile() }
                    },
                ]

                let saveMenu = UIMenu(
                    title: NSLocalizedString("Save", comment: ""),
                    image: UIImage(systemName: "square.and.arrow.down"),
                    children: saveActions
                )

                let clearAction = UIAction(
                    title: NSLocalizedString("Clear Logs", comment: "Clear all logs"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in
                    viewModel.dataModel.clearLogs()
                }

                var children: [UIMenuElement] = [logLevelMenu, saveMenu, clearAction]

                if !remoteServers.isEmpty {
                    let remoteControlActions = [
                        UIAction(
                            title: NSLocalizedString("Local Device", comment: ""),
                            state: activeRemoteServerID == nil ? .on : .off
                        ) { _ in
                            onSelectLocalDevice()
                        },
                    ] + remoteServers.map { server in
                        UIAction(
                            title: server.displayName,
                            state: server.id == activeRemoteServerID ? .on : .off
                        ) { _ in
                            onSelectRemoteServer(server)
                        }
                    }

                    children.append(UIMenu(
                        title: NSLocalizedString("Remote Control", comment: ""),
                        options: .displayInline,
                        children: remoteControlActions
                    ))
                }

                return UIMenu(children: children)
            }
        }
        #endif


    // `#if !os(tvOS)`, as the original has it (`up-hako@c1935cf .../Log/LogView.swift:153-335`: the
    // condition opens at `:153` and closes at `:335`, one line past this struct's closing brace).
    // `RemoteControlMenuItems`, used at the end of `body`, is declared under `os(iOS) || os(macOS)`
    // (`ApplicationLibrary/Views/RemoteControl/RemoteControlMenuItems.swift:5`), so that one line takes the
    // narrower condition of its own - recorded there rather than widened here.
    #if !os(tvOS)
        private struct HakoLogMenuView: View {
            let viewModel: LogViewModel
            var remoteServers: [RemoteServer] = []

            var body: some View {
                WithPerceptionTracking {
                Menu {
                    if #unavailable(iOS 16.0) {
                        // iOS 15 renders a bare Picker inline; wrap it to match the iOS 16+ submenu
                        Menu {
                            logLevelPicker
                        } label: {
                            Label("Log Level", systemImage: "slider.horizontal.3")
                        }
                    } else {
                        logLevelPicker
                    }
                    Menu {
                        Button {
                            viewModel.dataModel.copyToClipboard()
                        } label: {
                            Label("To Clipboard", systemImage: "doc.on.clipboard")
                        }
                        Button {
                            Task { await viewModel.dataModel.prepareLogFile(export: true) }
                        } label: {
                            Label("To File", systemImage: "arrow.down.doc")
                        }
                        Button {
                            Task { await viewModel.dataModel.prepareLogFile() }
                        } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                    }
                    Button(role: .destructive) {
                        viewModel.dataModel.clearLogs()
                    } label: {
                        Label(NSLocalizedString("Clear Logs", comment: "Clear all logs"), systemImage: "trash")
                    }
                    // `RemoteControlMenuItems` is declared under `os(iOS) || os(macOS)`
                    // (`.../RemoteControl/RemoteControlMenuItems.swift:5`), which is narrower than this
                    // struct's own `#if !os(tvOS)`, so the row takes its declaration's condition.
                    #if os(iOS) || os(macOS)
                        RemoteControlMenuItems(servers: remoteServers)
                    #endif
                } label: {
                    Label("Others", systemImage: "line.3.horizontal.circle")
                }
                }
            }

            private var logLevelPicker: some View {
                Picker(selection: Binding(
                    get: { viewModel.selectedLogLevel },
                    set: { viewModel.selectedLogLevel = $0 }
                )) {
                    Text(NSLocalizedString("Default", comment: "Log level filter default option")).tag(Int?.none)
                    ForEach(LogLevel.allCases) { level in
                        Text(level.name).tag(Int?.some(level.rawValue))
                    }
                } label: {
                    Label("Log Level", systemImage: "slider.horizontal.3")
                }
            }
        }
    #endif


private struct HakoLogContentInnerView: View {
    @EnvironmentModel private var environments: ExtensionEnvironments
    @ObservedObject var dataModel: LogDataModel
    @ObservedObject var viewModel: LogViewModel
    @Environment(\.colorScheme) private var colorScheme
    private let logFont = Font.system(.caption2, design: .monospaced)

    var body: some View {
        WithPerceptionTracking {
        content
            .background(HakoProductPalette.system.canvas)
        }
    }

    @ViewBuilder
    private var content: some View {
        if Variant.screenshotMode {
            previewContent
        } else if dataModel.isEmpty {
            emptyContent
        } else if dataModel.visibleLogs.isEmpty {
            emptyContent
        } else {
            logScrollView
        }
    }

    private var previewContent: some View {
        let logList = [
            "(packet-tunnel) log server started",
            "INFO[0000] router: updated default interface en0, index 11",
            "inbound/tun[0]: started at utun3",
            "sing-box started (1.666s)",
        ]


            let previewLogs = logList.map { message in
                LogEntry(level: 4, message: message)
            }
            return LogTextView(
                logs: previewLogs,
                font: logFont,
                shouldAutoScroll: false,
                searchText: ""
            )

    }

    /// What the page says when there is nothing to show.
    ///
    /// The four states stay distinct - no logs yet, logs arrived but none match, connecting to a
    /// remote, and a service that is not running - because they need different things from the
    /// user. The two that are not connected keep connecting the service when they appear, which is
    /// the behaviour they had before; only their presentation changed.
    private var emptyContent: some View {
        Group {
            if dataModel.isConnected {
                if dataModel.initialLogsReceived {
                    HakoEmptyState(
                        symbol: "text.alignleft",
                        title: "Empty logs",
                        message: "Logs will appear here as the service writes them."
                    )
                } else {
                    HakoEmptyState(symbol: "ellipsis", title: "Loading...", isBusy: true)
                }
            } else if environments.remoteServer != nil {
                HakoEmptyState(
                    symbol: "antenna.radiowaves.left.and.right",
                    title: "Connecting..."
                )
                .onAppear {
                    environments.connect()
                }
            } else if FilePath.isUsingProcessLocalDirectory {
                // The command client cannot connect because this signature has no container shared
                // with the tunnel - not because the service is stopped. Reporting "not started" here
                // was wrong, and was read on a device as "the core never ran" while the tunnel was
                // connected.
                //
                // The copy is a catalog key like every other state on this page. It was written as
                // a Chinese title over a Chinese/English message, which is what a reader sees in
                // every language - an English reader could not read the title at all. The catalog
                // carries both translations now, so each locale gets its own sentence.
                HakoEmptyState(
                    symbol: "exclamationmark.triangle",
                    title: "Status Channel Unavailable",
                    message: "This signature shares no App Group with the tunnel, so logs and statistics cannot be read; the VPN may still be connected."
                )
            } else {
                HakoEmptyState(
                    symbol: "bolt.slash",
                    title: "Service not started",
                    message: "Start sing-box to see its logs."
                )
                .onAppear {
                    environments.connect()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var logScrollView: some View {


            // The log surface. Not a row per line - the text view is what makes a long log
            // cheap to scroll and cheap to select - but the surface it sits on is the client's,
            // so a log page is a page with a log on it rather than text floating in the canvas.
            HakoCardSurface(
                fill: HakoProductPalette.system.card,
                separator: HakoProductPalette.system.separator,
                cornerRadius: HakoTheme.Radius.groupedSection
            ) {
                LogTextView(
                    logs: dataModel.visibleLogs,
                    font: logFont,
                    shouldAutoScroll: !viewModel.isPaused,
                    searchText: viewModel.searchText
                )
            }
            .padding(.horizontal, HakoTheme.Layout.cardHorizontalInset)
            .padding(.vertical, HakoTheme.Spacing.cardGap)

    }


}


    private extension View {
        func applySearchable(text: Binding<String>, isSearching: Binding<Bool>, shouldShow: Bool) -> some View {
            if #available(iOS 17.0, macOS 14.0, *) {
                if shouldShow {
                    return AnyView(searchable(text: text, isPresented: isSearching))
                } else {
                    return AnyView(self)
                }
            } else {
                return AnyView(searchable(text: text))
            }
        }
    }

    /// Observes the data model directly: presentation state (`showFileExporter`,
    /// `logFileURL`) lives on `LogDataModel`, which the surrounding view does not
    /// observe, so closure-based bindings would only pick up changes on the next
    /// unrelated re-render — leaving the exporter/share sheet stuck until then.
    private struct HakoLogExportView: View {
        @ObservedObject var dataModel: LogDataModel
        @Binding var alert: AlertState?
        @State private var showShareSheet = false

        var body: some View {
            WithPerceptionTracking {
            Color.clear
                .fileExporter(
                    isPresented: $dataModel.showFileExporter,
                    document: dataModel.logFileURL.map { HakoLogTextDocument(url: $0) },
                    contentType: .plainText,
                    defaultFilename: "logs.txt"
                ) { result in
                    let url = dataModel.logFileURL
                    Task { await dataModel.cleanupLogFile(url) }
                    if case let .failure(error) = result {
                        alert = AlertState(action: "export log file", error: error)
                    }
                }
                .sheet(isPresented: $showShareSheet) {
                    if let url = dataModel.logFileURL {
                        // The original's own split, restored. The migration kept an iOS-only declaration
                        // and dropped the reference's guard, so macOS was asked to parse a reference to a
                        // type the macOS SDK does not provide. The macOS arm is the original's, renamed
                        // into the Hako namespace the same way its sibling was: a guarded reference with an
                        // empty sheet on macOS would compile and present nothing, which is not the
                        // original's behaviour and not an acceptable substitute for it.
                        #if canImport(UIKit)
                            HakoShareViewController(activityItems: [url])
                        #elseif canImport(AppKit)
                            HakoShareView(items: [url], alert: $alert)
                        #endif
                    }
                }
                .onChange(of: dataModel.logFileURL) { newValue in
                    if newValue != nil, !dataModel.showFileExporter {
                        showShareSheet = true
                    }
                }
                .onChange(of: showShareSheet) { newValue in
                    if !newValue {
                        let url = dataModel.logFileURL
                        Task { await dataModel.cleanupLogFile(url) }
                        dataModel.logFileURL = nil
                    }
                }
            }
        }
    }

    private struct HakoLogTextDocument: FileDocument {
        static var readableContentTypes: [UTType] {
            [.plainText]
        }

        private let url: URL

        init(url: URL) {
            self.url = url
        }

        init(configuration: ReadConfiguration) throws {
            guard let data = configuration.file.regularFileContents else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try data.write(to: tempURL)
            url = tempURL
        }

        func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
            try FileWrapper(url: url)
        }
    }


        #if canImport(UIKit)
        private struct HakoShareViewController: UIViewControllerRepresentable {
            let activityItems: [Any]

            func makeUIViewController(context _: Context) -> UIActivityViewController {
                UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
            }

            func updateUIViewController(_: UIActivityViewController, context _: Context) {}
        }
        #elseif canImport(AppKit)
        /// The macOS arm of the original's share presentation
        /// (`up-hako@c1935cf .../Log/LogView.swift:626-652`), renamed into the Hako namespace.
        ///
        /// The migration kept the iOS declaration and dropped this one, together with the reference's
        /// guard, so macOS had neither a valid reference nor anything to present.
        private struct HakoShareView: NSViewRepresentable {
            let items: [Any]
            @Binding var alert: AlertState?

            func makeNSView(context _: Context) -> NSView {
                NSView()
            }

            func updateNSView(_ nsView: NSView, context: Context) {
                // updateNSView re-runs whenever the observed data model publishes;
                // the picker must only be presented once per sheet appearance.
                guard !context.coordinator.didShowPicker else { return }
                context.coordinator.didShowPicker = true
                let picker = NSSharingServicePicker(items: items)
                DispatchQueue.main.async {
                    picker.show(relativeTo: .zero, of: nsView, preferredEdge: .minY)
                }
            }

            func makeCoordinator() -> Coordinator {
                Coordinator()
            }

            final class Coordinator {
                var didShowPicker = false
            }
        }
        #endif
