import AppKit
import Combine
import CoreText
import Foundation
import Libbox
import Library
import Perception
import NetworkExtension

@MainActor
public class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var menuIcon: NSImage?
    private var isIconOnlyMode = true
    private let environments: ExtensionEnvironments
    private var commandClient: Library.CommandClient?
    private var speedObservation: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    /// The newest menu-bar selection attempt allowed to report an error or refresh the menu.
    private var selectionGeneration: UInt64 = 0
    /// Latest menu refresh only. A slower earlier read may never append or clear the menu.
    private var profileMenuGeneration: UInt64 = 0
    private var speedMode: MenuBarExtraSpeedMode = .enabled
    private var statusItemTitle: String?
    private var statusItemIsHighlighted = false
    private var statusItemIsConnected = false
    private var statusItemTextModeSize: NSSize?

    private enum StatusItemLayout {
        static let horizontalPadding: CGFloat = 8
        static let verticalPadding: CGFloat = 2
        static let spacing: CGFloat = 6
        static let lineHeight: CGFloat = 9
        static let fontSize: CGFloat = 8.75
        static let textWidth: CGFloat = 42
        static let unifiedLineHeight: CGFloat = 11
        static let unifiedFontSize: CGFloat = 10.5
    }

    private var menu: NSMenu?
    private var headerItem: NSMenuItem?
    private var headerView: StatusBarHeaderView?
    private var urlTestAllItem: NSMenuItem?
    private var urlTestAllView: StatusBarURLTestView?
    private var urlTestGroupViews: [String: StatusBarURLTestView] = [:]
    private var groupMenuItems: [String: NSMenuItem] = [:]
    private var groupOutboundItems: [String: [String: NSMenuItem]] = [:]
    private var groupOrder: [String] = []
    private var outboundOrderByGroup: [String: [String]] = [:]
    private var groupsItem: NSMenuItem?
    private var profilesItem: NSMenuItem?
    private var currentGroups: [Library.OutboundGroup] = []
    private var isURLTestingAll = false
    private var urlTestingGroups = Set<String>()

    public init(environments: ExtensionEnvironments) {
        self.environments = environments
        super.init()
        observeProfile()
    }

    public func updateVisibility(_ show: Bool) {
        if show {
            createStatusItem()
        } else {
            destroyStatusItem()
        }
    }

    public func updateSpeedMode(_ mode: Int) {
        speedMode = MenuBarExtraSpeedMode(rawValue: mode) ?? .enabled
        updateCommandClient()
    }

    private func createStatusItem() {
        guard statusItem == nil else { return }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        let button = statusItem!.button!
        button.title = ""
        button.imagePosition = .imageOnly
        if let image = NSImage(named: "MenuIcon") {
            image.isTemplate = true
            menuIcon = image
        }
        statusItemIsConnected = environments.extensionProfile?.status.isConnectedStrict == true
        button.image = renderStatusItemIconOnlyImage(highlighted: statusItemIsHighlighted)
        statusItem!.length = statusItemIconOnlyImageSize().width
        isIconOnlyMode = true

        menu = NSMenu()
        menu!.delegate = self
        statusItem!.menu = menu

        buildMenu()
        updateCommandClient()
    }

    private func destroyStatusItem() {
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        menu = nil
        headerView = nil
        urlTestAllView = nil
        urlTestAllItem = nil
        urlTestGroupViews.removeAll()
        groupMenuItems.removeAll()
        groupOutboundItems.removeAll()
        groupOrder.removeAll()
        outboundOrderByGroup.removeAll()
        currentGroups = []
        isURLTestingAll = false
        urlTestingGroups.removeAll()
        statusItemTitle = nil
        statusItemIsHighlighted = false
        statusItemTextModeSize = nil
        commandClient?.disconnect()
        commandClient = nil
        speedObservation?.cancel()
        speedObservation = nil
    }

    private func buildMenu() {
        guard let menu else { return }
        menu.removeAllItems()

        headerView = StatusBarHeaderView(environments: environments)
        headerItem = NSMenuItem()
        headerItem!.view = headerView
        menu.addItem(headerItem!)

        groupsItem = NSMenuItem(title: NSLocalizedString("Group", comment: ""), action: nil, keyEquivalent: "")
        groupsItem!.submenu = NSMenu()
        groupsItem!.isHidden = true
        menu.addItem(groupsItem!)

        profilesItem = NSMenuItem(title: NSLocalizedString("Profile", comment: ""), action: nil, keyEquivalent: "")
        profilesItem!.submenu = NSMenu()
        menu.addItem(profilesItem!)

        menu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: NSLocalizedString("Open", comment: ""), action: #selector(openApp), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: NSLocalizedString("Quit", comment: ""), action: #selector(quitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        Task {
            await loadProfiles()
        }
    }

    private func observeProfile() {
        Task { [weak self, environments] in
            for await _ in Perceptions({ environments.extensionProfile?.status }) {
                guard let self else { return }
                let profile = environments.extensionProfile
                self.headerView?.updateProfile(profile)
                self.headerView?.profileStatusDidChange()
                self.updateStatusItemConnected()
                self.updateCommandClient()
                self.updateGroupsVisibility()
            }
        }

        environments.profileUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task {
                    await self?.loadProfiles()
                }
            }
            .store(in: &cancellables)

        environments.selectedProfileUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task {
                    await self?.loadProfiles()
                }
            }
            .store(in: &cancellables)

        Task { [weak self, commandClient = environments.commandClient] in
            for await groups in Perceptions({ commandClient.groups }) {
                guard let self else { return }
                self.updateGroupsMenu(groups)
            }
        }
    }

    private func updateStatusItemConnected() {
        let connected = environments.extensionProfile?.status.isConnectedStrict == true
        guard statusItemIsConnected != connected else { return }
        statusItemIsConnected = connected
        redrawStatusItem()
    }

    private func updateGroupsVisibility() {
        let isConnected = environments.extensionProfile?.status.isConnected == true
        groupsItem?.isHidden = !isConnected
        if isConnected {
            environments.commandClient.connect()
        }
        updateURLTestAvailability()
    }

    private func loadProfiles() async {
        profileMenuGeneration &+= 1
        let generation = profileMenuGeneration
        guard let submenu = profilesItem?.submenu else { return }

        let profileList: [Library.ProfilePreview]
        do {
            profileList = try await ProfileManager.list().map { Library.ProfilePreview($0) }
        } catch {
            return
        }

        guard generation == profileMenuGeneration, profilesItem?.submenu === submenu else {
            return
        }
        var selectedProfileID = await SharedPreferences.selectedProfileID.get()
        guard generation == profileMenuGeneration, profilesItem?.submenu === submenu else {
            return
        }

        var replacementItems: [NSMenuItem] = []
        if profileList.isEmpty {
            let emptyItem = NSMenuItem(title: NSLocalizedString("Empty profiles", comment: ""), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            replacementItems = [emptyItem]
        } else {
            if !profileList.contains(where: { $0.id == selectedProfileID }) {
                selectedProfileID = profileList[0].id
                await SharedPreferences.selectedProfileID.set(selectedProfileID)
                guard generation == profileMenuGeneration, profilesItem?.submenu === submenu else {
                    return
                }
            }
            for profile in profileList {
                let item = NSMenuItem(title: profile.name, action: #selector(selectProfile(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = profile.id
                item.state = profile.id == selectedProfileID ? .on : .off
                replacementItems.append(item)
            }
        }

        // Publish once, only after every read and fallback write has finished, and only if no
        // newer refresh was started meanwhile. There is no longer an upfront clear to append onto.
        guard generation == profileMenuGeneration, profilesItem?.submenu === submenu else {
            return
        }
        submenu.removeAllItems()
        for item in replacementItems {
            submenu.addItem(item)
        }
    }

    private func updateGroupsMenu(_ groups: [Library.OutboundGroup]?) {
        currentGroups = groups ?? []
        guard let submenu = groupsItem?.submenu else { return }

        let groups = currentGroups

        let selectableGroups = groups.filter(\.selectable)
        if selectableGroups.isEmpty {
            groupsItem?.isHidden = true
            updateURLTestAvailability()
            return
        }

        groupsItem?.isHidden = environments.extensionProfile?.status.isConnected != true

        let newGroupOrder = selectableGroups.map(\.tag)
        var newOutboundOrderByGroup: [String: [String]] = [:]
        for group in selectableGroups {
            newOutboundOrderByGroup[group.tag] = group.items.map(\.tag)
        }

        let structureSame = newGroupOrder == groupOrder
            && newOutboundOrderByGroup == outboundOrderByGroup
            && urlTestAllView != nil
            && !groupMenuItems.isEmpty

        if structureSame {
            if !updateGroupMenuItems(selectableGroups) {
                rebuildGroupsMenu(selectableGroups, submenu: submenu)
                groupOrder = newGroupOrder
                outboundOrderByGroup = newOutboundOrderByGroup
            }
        } else {
            rebuildGroupsMenu(selectableGroups, submenu: submenu)
            groupOrder = newGroupOrder
            outboundOrderByGroup = newOutboundOrderByGroup
        }

        updateURLTestAvailability()
    }

    private func rebuildGroupsMenu(_ selectableGroups: [Library.OutboundGroup], submenu: NSMenu) {
        submenu.removeAllItems()
        urlTestGroupViews.removeAll()
        groupMenuItems.removeAll()
        groupOutboundItems.removeAll()

        let urlTestAllView = StatusBarURLTestView(title: NSLocalizedString("URLTest", comment: "")) { [weak self] in
            self?.performURLTestForAllGroups()
        }
        let urlTestAllItem = NSMenuItem()
        urlTestAllItem.view = urlTestAllView
        self.urlTestAllView = urlTestAllView
        self.urlTestAllItem = urlTestAllItem
        submenu.addItem(urlTestAllItem)

        let closeAllItem = NSMenuItem(
            title: NSLocalizedString("Close All Connections", comment: ""),
            action: #selector(closeAllConnections),
            keyEquivalent: ""
        )
        closeAllItem.target = self
        submenu.addItem(closeAllItem)

        submenu.addItem(NSMenuItem.separator())

        let font = NSFont.menuFont(ofSize: 0)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]

        for group in selectableGroups {
            let groupItem = NSMenuItem(title: group.tag, action: nil, keyEquivalent: "")
            let groupSubmenu = NSMenu()

            let groupURLTestView = StatusBarURLTestView(title: NSLocalizedString("URLTest", comment: "")) { [weak self] in
                self?.performURLTestForGroup(group.tag)
            }
            let groupURLTestItem = NSMenuItem()
            groupURLTestItem.view = groupURLTestView
            groupSubmenu.addItem(groupURLTestItem)
            groupSubmenu.addItem(NSMenuItem.separator())
            urlTestGroupViews[group.tag] = groupURLTestView

            var outboundItemsByTag: [String: NSMenuItem] = [:]
            var outboundData: [(Library.OutboundGroupItem, NSMenuItem)] = []
            var maxTagWidth: CGFloat = 0
            var maxResultWidth: CGFloat = 0

            for outbound in group.items {
                let outboundItem = NSMenuItem(
                    title: outbound.tag,
                    action: #selector(selectOutbound(_:)),
                    keyEquivalent: ""
                )
                outboundItem.target = self
                outboundItem.representedObject = ["groupTag": group.tag, "outboundTag": outbound.tag]
                outboundItem.state = group.selected == outbound.tag ? .on : .off
                outboundItemsByTag[outbound.tag] = outboundItem

                let tagWidth = (outbound.tag as NSString).size(withAttributes: attrs).width
                maxTagWidth = max(maxTagWidth, tagWidth)

                if let resultText = outbound.urlTestResult.localizedResultText {
                    let resultWidth = (resultText as NSString).size(withAttributes: attrs).width
                    maxResultWidth = max(maxResultWidth, resultWidth)
                }

                outboundData.append((outbound, outboundItem))
            }

            let tabLocation = maxTagWidth + 20 + maxResultWidth
            let tabStop = NSTextTab(textAlignment: .right, location: tabLocation)
            let style = NSMutableParagraphStyle()
            style.tabStops = [tabStop]

            for (outbound, outboundItem) in outboundData {
                let result = outbound.urlTestResult
                let resultText = result.localizedResultText ?? ""
                let fullText = "\(outbound.tag)\t\(resultText)"
                let attrString = NSMutableAttributedString(
                    string: fullText,
                    attributes: [.font: font, .paragraphStyle: style]
                )
                if !resultText.isEmpty {
                    let color = NSColor.urlTestTone(result.tone)
                    let resultStart = (fullText as NSString).length - (resultText as NSString).length
                    attrString.addAttribute(
                        .foregroundColor,
                        value: color,
                        range: NSRange(location: resultStart, length: (resultText as NSString).length)
                    )
                }
                outboundItem.attributedTitle = attrString
                groupSubmenu.addItem(outboundItem)
            }

            groupItem.submenu = groupSubmenu
            submenu.addItem(groupItem)
            groupMenuItems[group.tag] = groupItem
            groupOutboundItems[group.tag] = outboundItemsByTag
        }
    }

    private func updateGroupMenuItems(_ selectableGroups: [Library.OutboundGroup]) -> Bool {
        let font = NSFont.menuFont(ofSize: 0)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]

        for group in selectableGroups {
            guard let outboundItemsByTag = groupOutboundItems[group.tag] else { return false }

            var outboundData: [(Library.OutboundGroupItem, NSMenuItem)] = []
            var maxTagWidth: CGFloat = 0
            var maxResultWidth: CGFloat = 0

            for outbound in group.items {
                guard let outboundItem = outboundItemsByTag[outbound.tag] else { return false }
                outboundItem.state = group.selected == outbound.tag ? .on : .off

                let tagWidth = (outbound.tag as NSString).size(withAttributes: attrs).width
                maxTagWidth = max(maxTagWidth, tagWidth)

                if let resultText = outbound.urlTestResult.localizedResultText {
                    let resultWidth = (resultText as NSString).size(withAttributes: attrs).width
                    maxResultWidth = max(maxResultWidth, resultWidth)
                }

                outboundData.append((outbound, outboundItem))
            }

            let tabLocation = maxTagWidth + 20 + maxResultWidth
            let tabStop = NSTextTab(textAlignment: .right, location: tabLocation)
            let style = NSMutableParagraphStyle()
            style.tabStops = [tabStop]

            for (outbound, outboundItem) in outboundData {
                let result = outbound.urlTestResult
                let resultText = result.localizedResultText ?? ""
                let fullText = "\(outbound.tag)\t\(resultText)"
                let attrString = NSMutableAttributedString(
                    string: fullText,
                    attributes: [.font: font, .paragraphStyle: style]
                )
                if !resultText.isEmpty {
                    let color = NSColor.urlTestTone(result.tone)
                    let resultStart = (fullText as NSString).length - (resultText as NSString).length
                    attrString.addAttribute(
                        .foregroundColor,
                        value: color,
                        range: NSRange(location: resultStart, length: (resultText as NSString).length)
                    )
                }
                outboundItem.attributedTitle = attrString
            }
        }

        return true
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let profileID = sender.representedObject as? Int64 else { return }
        Task {
            await applyProfileSelection(profileID)
        }
    }

    /// Switches the selected configuration from the menu bar, converging on one state when the
    /// apply is refused.
    ///
    /// # Why this no longer leaves the menu pointing at a configuration that is not running
    ///
    /// The order is not negotiable and it is the same order the dashboard uses: the selection is
    /// persisted *before* the reload, because `ExtensionProfile.reloadService()` reads the selected
    /// profile out of the preferences, so persisting it afterwards would apply the configuration the
    /// reader just left.
    ///
    /// What was negotiable - and wrong - is what happened when the apply failed. This path reported
    /// the error and re-read the menu, which drew the checkmark from the value it had already saved:
    /// the menu named B, the tunnel kept running A, and nothing put them back together. The
    /// dashboard had already learned to restore the previous selection under an ownership guard, so
    /// the same product produced two different outcomes for one failure. It now calls the same
    /// environment-owned selection operation the dashboard calls, so both entries share its
    /// ownership and rollback ordering.
    private func applyProfileSelection(_ profileID: Int64) async {
        selectionGeneration &+= 1
        let generation = selectionGeneration
        // Capture before awaiting ownership. The shared operation persists, reloads and rolls
        // back atomically with respect to every selection started by either UI.
        let profile = environments.extensionProfile
        let result = await environments.selectProfile(profileID, profile: profile)
        guard generation == selectionGeneration, result.isLatest else { return }
        if let error = result.error {
            showAlert(error: error)
        }
        await loadProfiles()
    }

    @objc private func selectOutbound(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let groupTag = info["groupTag"],
              let outboundTag = info["outboundTag"]
        else { return }

        Task {
            do {
                // The menu bar has no pending list, but the selection still carries an identity:
                // the daemon echoes the request and names the member the group holds. A daemon that
                // predates the identity fields answers supported=false, which is a capability
                // answer - the selection was performed, and the next groups refresh is the truth.
                let requestID = UInt64(Date().timeIntervalSince1970 * 1000)
                let report = try newStandaloneCommandClient()!.selectOutboundWithRequest(
                    groupTag,
                    outboundTag,
                    Int64(requestID),
                    0
                )
                if let readBack = SelectionReadBack.decode(report) {
                    if readBack.unconfirmed {
                        NSLog("select outbound: the daemon cannot confirm request %llu", requestID)
                    } else if readBack.stale {
                        NSLog("select outbound: request %llu was applied against a group state this menu had not seen", requestID)
                    }
                }
            } catch {
                showAlert(error: error)
            }
        }
    }

    @objc private func closeAllConnections() {
        do {
            try newStandaloneCommandClient()!.closeConnections()
        } catch {
            showAlert(error: error)
        }
    }

    @objc private func openApp() {
        NSApp.setActivationPolicy(.regular)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            window.makeKeyAndOrderFront(nil)
        }
        if let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            dockApp.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func updateCommandClient() {
        guard statusItem != nil else { return }
        let shouldConnect = speedMode != .disabled && environments.extensionProfile?.status.isConnectedStrict == true
        if shouldConnect {
            if commandClient == nil {
                let commandClient = Library.CommandClient(.status, localOnly: true)
                self.commandClient = commandClient
                speedObservation = Task { [weak self] in
                    for await status in Perceptions({ commandClient.status }) {
                        guard let self else { return }
                        self.updateSpeedDisplay(status: status)
                    }
                }
            }
            commandClient!.connect()
        } else {
            commandClient?.disconnect()
            updateSpeedDisplay(status: nil)
        }
    }

    private func updateSpeedDisplay(status: StatusMessage?) {
        guard let statusItem, let button = statusItem.button else { return }
        let title: String
        if speedMode == .disabled || status == nil || !status!.trafficAvailable {
            title = ""
        } else if speedMode == .enabled {
            title = "\(formatBytes(status!.uplink))/s\n\(formatBytes(status!.downlink))/s"
        } else {
            title = "\(formatBytes(status!.uplink + status!.downlink))/s"
        }

        let shouldUseIconOnly = title.isEmpty
        if shouldUseIconOnly != isIconOnlyMode {
            isIconOnlyMode = shouldUseIconOnly
            if shouldUseIconOnly {
                statusItemTitle = nil
                statusItemTextModeSize = nil
                button.image = renderStatusItemIconOnlyImage(highlighted: statusItemIsHighlighted)
                statusItem.length = statusItemIconOnlyImageSize().width
            } else {
                statusItemTitle = title
                let image = renderStatusItemImage(
                    title: title,
                    highlighted: statusItemIsHighlighted,
                    unified: speedMode == .unified
                )
                button.image = image
                if let image {
                    statusItemTextModeSize = image.size
                    statusItem.length = max(image.size.width, NSStatusBar.system.thickness)
                }
            }
        } else if !shouldUseIconOnly, title != statusItemTitle {
            statusItemTitle = title
            button.image = renderStatusItemImage(
                title: title,
                highlighted: statusItemIsHighlighted,
                unified: speedMode == .unified
            )
        }
    }

    private func setStatusItemHighlighted(_ highlighted: Bool) {
        guard statusItemIsHighlighted != highlighted else { return }
        statusItemIsHighlighted = highlighted
        redrawStatusItem()
    }

    private func redrawStatusItem() {
        guard let button = statusItem?.button else { return }
        if isIconOnlyMode {
            button.image = renderStatusItemIconOnlyImage(highlighted: statusItemIsHighlighted)
            return
        }
        guard let title = statusItemTitle else { return }
        button.image = renderStatusItemImage(
            title: title,
            highlighted: statusItemIsHighlighted,
            unified: speedMode == .unified
        )
    }

    private func renderStatusItemIconOnlyImage(highlighted: Bool) -> NSImage? {
        guard let icon = menuIcon else { return nil }
        let size = statusItemIconOnlyImageSize()
        let iconSize = statusItemIconSize(forHeight: size.height)
        guard iconSize.width > 0, iconSize.height > 0 else { return nil }
        let iconColor = highlighted ? NSColor.unemphasizedSelectedTextColor : NSColor.labelColor
        let connected = statusItemIsConnected

        let image = NSImage(size: size, flipped: false) { _ in
            let iconRect = NSRect(
                x: (size.width - iconSize.width) / 2,
                y: (size.height - iconSize.height) / 2,
                width: iconSize.width,
                height: iconSize.height
            )
            drawStatusItemIcon(icon, in: iconRect, color: iconColor, connected: connected)
            return true
        }
        image.isTemplate = false
        return image
    }

    private func renderStatusItemImage(title: String, highlighted: Bool, unified: Bool) -> NSImage? {
        let size = statusItemTextModeSize ?? statusItemImageSize()
        let textColor = highlighted ? NSColor.unemphasizedSelectedTextColor : NSColor.labelColor
        let iconColor = textColor
        let icon = menuIcon
        let connected = statusItemIsConnected
        let iconSize = statusItemIconSize(forHeight: size.height)
        let lineHeight = unified ? StatusItemLayout.unifiedLineHeight : StatusItemLayout.lineHeight
        let fontSize = unified ? StatusItemLayout.unifiedFontSize : StatusItemLayout.fontSize
        let textX = StatusItemLayout.horizontalPadding + iconSize.width + (iconSize.width > 0 ? StatusItemLayout.spacing : 0)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.maximumLineHeight = lineHeight
        paragraphStyle.minimumLineHeight = lineHeight
        paragraphStyle.alignment = .right
        paragraphStyle.lineBreakMode = .byClipping

        let attributes: [NSAttributedString.Key: Any] = [
            .paragraphStyle: paragraphStyle,
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: textColor,
        ]
        let attributedTitle = NSAttributedString(string: title, attributes: attributes)
        let textRect: NSRect
        if unified {
            textRect = NSRect(x: textX, y: 0, width: StatusItemLayout.textWidth, height: size.height)
        } else {
            let textBounds = attributedTitle.boundingRect(
                with: NSSize(width: StatusItemLayout.textWidth, height: size.height),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let textHeight = min(ceil(textBounds.height), size.height)
            let textY = (size.height - textHeight) / 2
            textRect = NSRect(x: textX, y: textY, width: StatusItemLayout.textWidth, height: textHeight)
        }

        let image = NSImage(size: size, flipped: false) { _ in
            if let icon, iconSize.width > 0 {
                let iconY = (size.height - iconSize.height) / 2
                let iconRect = NSRect(
                    x: StatusItemLayout.horizontalPadding,
                    y: iconY,
                    width: iconSize.width,
                    height: iconSize.height
                )
                drawStatusItemIcon(icon, in: iconRect, color: iconColor, connected: connected)
            }

            if unified, let context = NSGraphicsContext.current?.cgContext {
                let line = CTLineCreateWithAttributedString(attributedTitle)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                let textHeight = ascent + descent
                let baselineY = (size.height - textHeight) / 2 + descent
                context.saveGState()
                context.textPosition = CGPoint(x: textRect.minX, y: baselineY)
                CTLineDraw(line, context)
                context.restoreGState()
            } else {
                attributedTitle.draw(
                    with: textRect,
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    context: nil
                )
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private func statusItemImageSize() -> NSSize {
        let height = NSStatusBar.system.thickness
        let iconSize = statusItemIconSize(forHeight: height)
        let spacing = iconSize.width > 0 ? StatusItemLayout.spacing : 0
        let width = StatusItemLayout.horizontalPadding * 2 + iconSize.width + spacing + StatusItemLayout.textWidth
        let size = NSSize(width: ceil(width), height: ceil(height))
        statusItemTextModeSize = size
        return size
    }

    private func statusItemIconOnlyImageSize() -> NSSize {
        let height = NSStatusBar.system.thickness
        let iconSize = statusItemIconSize(forHeight: height)
        let width = max(ceil(iconSize.width), NSStatusBar.system.thickness)
        return NSSize(width: width, height: ceil(height))
    }

    private func statusItemIconSize(forHeight height: CGFloat) -> NSSize {
        guard let menuIcon else { return .zero }
        let maxIconHeight = height - StatusItemLayout.verticalPadding * 2
        guard maxIconHeight > 0 else { return .zero }
        let scale = min(1, maxIconHeight / menuIcon.size.height)
        return NSSize(width: menuIcon.size.width * scale, height: menuIcon.size.height * scale)
    }

    private func showAlert(error: Error) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Error", comment: "")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Ok", comment: ""))
        alert.runModal()
    }

    private func updateURLTestAvailability() {
        let isConnected = environments.extensionProfile?.status.isConnected == true
        let hasGroups = currentGroups.contains(where: \.selectable)
        let isAnyGroupTesting = !urlTestingGroups.isEmpty
        let allEnabled = isConnected && hasGroups && !isURLTestingAll && !isAnyGroupTesting
        urlTestAllView?.setLoading(isURLTestingAll)
        urlTestAllView?.setEnabled(allEnabled)
        urlTestAllItem?.isHidden = !isConnected || !hasGroups

        for (tag, view) in urlTestGroupViews {
            let isGroupTesting = urlTestingGroups.contains(tag)
            view.setLoading(isGroupTesting)
            view.setEnabled(isConnected && !isURLTestingAll && !isGroupTesting)
        }
    }

    private func performURLTestForAllGroups() {
        let groups = currentGroups.filter(\.selectable)
        guard !groups.isEmpty, environments.extensionProfile?.status.isConnected == true, !isURLTestingAll else { return }
        setURLTestAllRunning(true)

        Task {
            do {
                let client = newStandaloneCommandClient()!
                for group in groups {
                    try client.urlTest(group.tag)
                }
            } catch {
                await showAlert(error: error)
            }
            await MainActor.run {
                self.setURLTestAllRunning(false)
            }
        }
    }

    private func performURLTestForGroup(_ tag: String) {
        guard environments.extensionProfile?.status.isConnected == true, !isURLTestingAll, !urlTestingGroups.contains(tag) else { return }
        setURLTestGroupRunning(tag, true)

        Task {
            do {
                let client = newStandaloneCommandClient()!
                try client.urlTest(tag)
            } catch {
                await showAlert(error: error)
            }
            await MainActor.run {
                self.setURLTestGroupRunning(tag, false)
            }
        }
    }

    private func setURLTestAllRunning(_ running: Bool) {
        isURLTestingAll = running
        updateURLTestAvailability()
    }

    private func setURLTestGroupRunning(_ tag: String, _ running: Bool) {
        if running {
            urlTestingGroups.insert(tag)
        } else {
            urlTestingGroups.remove(tag)
        }
        updateURLTestAvailability()
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_: NSMenu) {
        headerView?.refresh()
        setStatusItemHighlighted(true)
        Task {
            await loadProfiles()
        }
    }

    public func menuDidClose(_: NSMenu) {
        setStatusItemHighlighted(false)
    }
}

// MARK: - StatusBarURLTestView

@MainActor
private class StatusBarURLTestView: NSView {
    private let titleLabel: NSTextField
    private let progressIndicator: NSProgressIndicator
    private let action: () -> Void
    private var isEnabled = true
    private var isLoading = false
    private var isHighlighted = false
    private var trackingArea: NSTrackingArea?

    init(title: String, action: @escaping () -> Void) {
        self.action = action
        titleLabel = NSTextField(labelWithString: title)
        progressIndicator = NSProgressIndicator()
        super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 22))
        setupView()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupView() {
        titleLabel.font = NSFont.menuFont(ofSize: 0)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressIndicator)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: progressIndicator.leadingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            progressIndicator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            progressIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateState()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        updateState()
    }

    func setLoading(_ loading: Bool) {
        isLoading = loading
        updateState()
    }

    private func updateState() {
        let canInteract = isEnabled && !isLoading
        if !canInteract {
            isHighlighted = false
        }
        if isHighlighted, canInteract {
            titleLabel.textColor = NSColor.selectedMenuItemTextColor
        } else {
            titleLabel.textColor = canInteract ? NSColor.labelColor : NSColor.disabledControlTextColor
        }
        if isLoading {
            progressIndicator.startAnimation(nil)
        } else {
            progressIndicator.stopAnimation(nil)
        }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled, !isLoading else { return }
        isHighlighted = true
        titleLabel.textColor = NSColor.selectedMenuItemTextColor
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isEnabled, !isLoading else { return }
        isHighlighted = false
        titleLabel.textColor = NSColor.labelColor
        needsDisplay = true
    }

    override func mouseDown(with _: NSEvent) {
        guard isEnabled, !isLoading else { return }
        isHighlighted = true
        titleLabel.textColor = NSColor.selectedMenuItemTextColor
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, !isLoading else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            action()
        }
        isHighlighted = false
        titleLabel.textColor = NSColor.labelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.selectedMenuItemColor.setFill()
            dirtyRect.fill()
        } else {
            NSColor.clear.setFill()
            dirtyRect.fill()
        }
        super.draw(dirtyRect)
    }
}

// MARK: - StatusBarHeaderView

@MainActor
private class StatusBarHeaderView: NSView {
    private let environments: ExtensionEnvironments
    private let titleLabel: NSTextField
    private let statusSwitch: NSSwitch
    /// The exit a transition that stopped moving needs, drawn in place of the switch.
    private let stopButton: NSButton
    private let loadingIndicator: NSProgressIndicator

    /// The profile this control is drawing, and the only one its requests may address.
    ///
    /// Kept instead of re-reading `environments.extensionProfile` at each use. Re-reading the
    /// optional inside the request is what turned a missing profile into a successful no-op - the
    /// switch stayed where the reader had put it and no request was ever made - and what let a reply
    /// land on a profile it was never sent to.
    private var observedProfile: ExtensionProfile?
    /// Which flip of the switch (or emergency stop) currently owns this control's state.
    ///
    /// Bumped by every request and by every change of the profile identity. An answer - success or
    /// failure - may only move the switch while it still names the newest attempt *and* the profile
    /// that attempt was issued for. A late failure from an earlier flip therefore cannot move a
    /// switch a newer flip owns, and cannot raise its own error over the state the reader has since
    /// chosen.
    private var switchRequestGeneration: UInt64 = 0
    /// Whether a start/stop this control submitted has not been answered yet.
    private var isRequestPending = false
    /// A stop request this control has already submitted and not yet seen answered, so the emergency
    /// control cannot be pressed twice while the first request is still with the system.
    private var isStopping = false
    /// When the current transition began, or nil when the tunnel is not moving.
    private var busySince: Date?
    /// The one-shot redraw that turns "working" into "stalled".
    private var stallTimer: Timer?

    /// How long a transition may look like progress before the exit is offered.
    ///
    /// Above every normal transition and below the point where a reader concludes the app has hung.
    /// It is not a timeout: nothing is failed, cancelled or retried here - only the control that can
    /// end the transition is drawn.
    private static let emergencyGracePeriod: TimeInterval = 6

    init(environments: ExtensionEnvironments) {
        self.environments = environments

        titleLabel = NSTextField(labelWithString: "sing-box")
        statusSwitch = NSSwitch()
        stopButton = NSButton(title: NSLocalizedString("Disconnect", comment: ""), target: nil, action: nil)
        loadingIndicator = NSProgressIndicator()

        super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 36))
        setupView()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupView() {
        titleLabel.font = .boldSystemFont(ofSize: 13)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        statusSwitch.target = self
        statusSwitch.action = #selector(statusSwitchChanged)
        statusSwitch.translatesAutoresizingMaskIntoConstraints = false
        addSubview(statusSwitch)

        stopButton.target = self
        stopButton.action = #selector(stopTunnelClicked)
        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        stopButton.isHidden = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stopButton)

        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.startAnimation(nil)
        addSubview(loadingIndicator)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            statusSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            statusSwitch.centerYAnchor.constraint(equalTo: centerYAnchor),

            stopButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stopButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            loadingIndicator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            loadingIndicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func refresh() {
        Task {
            if environments.extensionProfile == nil {
                await environments.reload()
            }
            updateProfile(environments.extensionProfile)
        }
    }

    /// Points the header at the tunnel profile the environment now holds.
    ///
    /// A different object - or none - owns these controls from here on. Anything still in flight was
    /// issued for the previous one, so its generation is retired: a late answer cannot move this
    /// switch or raise its error. This header keeps no status subscription of its own: the
    /// controller's outer Perceptions loop is the one observer that supplies status updates.
    func updateProfile(_ profile: ExtensionProfile?) {
        if profile !== observedProfile {
            switchRequestGeneration &+= 1
            isRequestPending = false
            isStopping = false
            busySince = nil
            stallTimer?.invalidate()
            stallTimer = nil
            observedProfile = profile
        }
        syncConnectionControls()
    }

    /// A real status observation arrived from the controller's outer Perceptions loop.
    /// Ordinary menu refreshes call `updateProfile` only, so they cannot erase an in-flight request.
    func profileStatusDidChange() {
        // The system answering a stop is one of the ways this control's own stop request ends;
        // clearing the flag here keeps a request that outlived its usefulness from leaving the
        // emergency control disabled.
        isStopping = false
        syncConnectionControls()
    }

    /// Whether the tunnel, or a request this control submitted, is in a transition.
    private var isBusy: Bool {
        isRequestPending
            || observedProfile?.status == .connecting
            || observedProfile?.status == .disconnecting
    }

    /// Whether the transition has stopped looking like progress.
    private var isTransitionStalled: Bool {
        guard isBusy, let busySince else {
            return false
        }
        return Date().timeIntervalSince(busySince) >= Self.emergencyGracePeriod - 0.05
    }

    /// Re-derives the busy window and redraws the three controls from it.
    private func syncConnectionControls() {
        if isBusy {
            if busySince == nil {
                busySince = Date()
                scheduleStallNotice()
            }
        } else {
            busySince = nil
            stallTimer?.invalidate()
            stallTimer = nil
            isStopping = false
            isRequestPending = false
        }
        renderConnectionControls()
    }

    /// Schedules the single redraw that turns "working" into "stalled".
    ///
    /// One shot rather than a tick: the only thing this control needs a clock for is the moment the
    /// grace period runs out. The timer is registered in the common run-loop modes because the menu
    /// is tracking the mouse for the whole time this matters, and a default-mode timer would not
    /// fire while it is.
    private func scheduleStallNotice() {
        stallTimer?.invalidate()
        let timer = Timer(timeInterval: Self.emergencyGracePeriod, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.renderConnectionControls()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stallTimer = timer
    }

    /// Draws the one state the switch, the spinner and the exit are in.
    ///
    /// There is exactly one writer for all three. They used to be written from three places - the
    /// profile update, the status subscription and the toggle handler - which is how a hidden switch
    /// kept a value nobody had confirmed.
    private func renderConnectionControls() {
        let isStalled = isTransitionStalled
        let showsSpinner = observedProfile == nil || (isBusy && !isStalled)

        loadingIndicator.isHidden = !showsSpinner
        statusSwitch.isHidden = observedProfile == nil || isBusy
        stopButton.isHidden = !isStalled
        stopButton.isEnabled = !isStopping

        if let profile = observedProfile {
            statusSwitch.isEnabled = profile.status.isEnabled && !isBusy
            statusSwitch.state = profile.status.isConnected ? .on : .off
        } else {
            statusSwitch.isEnabled = false
            statusSwitch.state = .off
        }
    }

    @objc private func statusSwitchChanged() {
        submit(isEnabled: statusSwitch.state == .on)
    }

    /// The emergency exit: always an explicit stop, never the toggle.
    ///
    /// In `.disconnecting` the toggle reads "not connected" and would *start* the tunnel the reader
    /// is trying to leave - which is the mistake the phone's control was repaired for.
    @objc private func stopTunnelClicked() {
        submit(isEnabled: false)
    }

    /// Issues one start or stop for the profile this control is drawing.
    private func submit(isEnabled: Bool) {
        // Captured before the task and used by it, never re-read from the environment inside it.
        let profile = observedProfile
        switchRequestGeneration &+= 1
        let generation = switchRequestGeneration
        isRequestPending = true
        if !isEnabled {
            isStopping = true
        }
        syncConnectionControls()
        Task {
            // This task may have waited behind another main-actor task before running. Re-check
            // both ownership of the attempt and that the observed object is still this profile
            // before sending anything. A stale queued start/stop must never reach an old object.
            guard generation == switchRequestGeneration, self.observedProfile === profile else {
                return
            }
            do {
                guard let profile else {
                    // A nil profile is not "nothing to do": it means this control has no tunnel to
                    // start, so the flip cannot be honoured. Saying so is the whole point - the
                    // optional chain that used to be here reported success and left the switch at
                    // the position the reader had moved it to.
                    throw NSError(domain: "StatusBarController", code: 0, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "No tunnel profile is available."),
                    ])
                }
                if isEnabled {
                    try await profile.start()
                } else {
                    try await profile.stop()
                }
                // Nothing to write on success: the switch follows the outer Perceptions loop's
                // status observation. The pending flag is cleared here rather than only there so a
                // request the status never notices cannot leave the control working forever.
                guard generation == switchRequestGeneration else {
                    return
                }
                isRequestPending = false
                isStopping = false
                syncConnectionControls()
            } catch {
                handleRequestFailure(error, generation: generation)
            }
        }
    }

    private func handleRequestFailure(_ error: Error, generation: UInt64) {
        // The answer belongs to the attempt - and, because the identity change bumps the same
        // counter, to the profile - that asked for it. A late failure from an earlier flip must not
        // move a switch a newer flip owns, and must not raise its own error over it.
        guard generation == switchRequestGeneration else {
            NSLog("status bar: discarding a start/stop reply from an earlier attempt: \(error.localizedDescription)")
            return
        }
        isRequestPending = false
        isStopping = false
        // The switch shows the tunnel's own state, not the inverse of the optimistic flip: the
        // tunnel is the record, and it may have moved since the reader flipped the control.
        syncConnectionControls()
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Error", comment: "")
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Ok", comment: ""))
        alert.runModal()
    }
}

// MARK: - NSColor Extension

extension NSColor {
    static func urlTestTone(_ tone: URLTestResult.Tone) -> NSColor {
        switch tone {
        case .untested:
            return .systemGray
        case .timeout, .bad:
            return dynamic(
                light: NSColor(red: 0.761, green: 0.369, blue: 0.196, alpha: 1),
                dark: NSColor(red: 0.859, green: 0.541, blue: 0.384, alpha: 1)
            )
        case .good:
            return dynamic(
                light: NSColor(red: 0.239, green: 0.506, blue: 0.408, alpha: 1),
                dark: NSColor(red: 0.486, green: 0.722, blue: 0.620, alpha: 1)
            )
        case .medium:
            return dynamic(
                light: NSColor(red: 0.659, green: 0.455, blue: 0.184, alpha: 1),
                dark: NSColor(red: 0.827, green: 0.643, blue: 0.369, alpha: 1)
            )
        }
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                dark
            } else {
                light
            }
        }
    }
}

private func drawStatusItemIcon(_ icon: NSImage, in iconRect: NSRect, color: NSColor, connected: Bool) {
    NSGraphicsContext.saveGraphicsState()
    color.setFill()
    iconRect.fill()
    icon.draw(
        in: iconRect,
        from: .zero,
        operation: .destinationIn,
        fraction: 1,
        respectFlipped: true,
        hints: nil
    )
    if !connected, let context = NSGraphicsContext.current?.cgContext {
        let lineWidth = max(1.5, iconRect.height * 0.09)
        let slash = NSBezierPath()
        slash.lineCapStyle = .round
        slash.lineWidth = lineWidth
        slash.move(to: NSPoint(x: iconRect.minX, y: iconRect.maxY))
        slash.line(to: NSPoint(x: iconRect.maxX, y: iconRect.minY))
        let knockoutOffset = lineWidth / (2 * sqrt(2))
        let knockout = NSBezierPath()
        knockout.lineCapStyle = .round
        knockout.lineWidth = lineWidth * 2
        knockout.move(to: NSPoint(x: iconRect.minX + knockoutOffset, y: iconRect.maxY + knockoutOffset))
        knockout.line(to: NSPoint(x: iconRect.maxX + knockoutOffset, y: iconRect.minY + knockoutOffset))
        context.setBlendMode(.destinationOut)
        knockout.stroke()
        context.setBlendMode(.normal)
        color.setStroke()
        slash.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
}
