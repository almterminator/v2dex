import AppKit
import Combine
import Foundation
import V2DexCore

@MainActor
final class AppStore: ObservableObject {
    @Published var connectionSource = "configs"
    @Published var foxMode = "fastest"
    @Published var foxCountry = "US"
    @Published var foxLocations: [FoxLocation] = []
    @Published var foxPinging = false
    @Published var foxPendingPingCodes: Set<String> = []
    @Published var foxLoading = false
    @Published var foxAccountReady = false
    @Published var foxAccountLine = "Sign in to Firefox"
    @Published var foxSignIn: FoxSignIn?
    @Published var foxSigningIn = false
    @Published var showingFoxSignIn = false
    private var foxConnectTask: Task<Void, Never>?
    private var foxConnected = false
    private var foxPollTask: Task<Void, Never>?
    @Published var selection: SidebarSection = .overview
    @Published var tunnel = TunnelSnapshot()
    @Published var profiles: [ProfileSummary] = DemoData.profiles
    @Published var subscriptions: [SubscriptionSummary] = []
    @Published var appRules: [AppRuleViewModel] = DemoData.appRules
    @Published var searchText = ""
    @Published var importText = ""
    @Published var showingImportPopup = false
    @Published var showingProxyPopup = false
    @Published var savedConfigsCollapsed = false
    @Published var statusLine = "Ready"
    @Published var configPreview = "{}"
    @Published var lastPingMs: Int?
    @Published private var routerPingMs: Int?
    @Published private var routerPinging = false
    var connectionPingMs: Int? { routerSocksModeEnabled ? routerPingMs : lastPingMs }
    var connectionPinging: Bool { routerSocksModeEnabled ? routerPinging : pinging }
    @Published var lastPingProfileID: String?
    @Published var pinging = false
    @Published var pingingAll = false
    @Published var pingingSubscriptionIDs: Set<String> = []
    @Published var updatingSubscriptionIDs: Set<String> = []
    @Published var collapsedSubscriptionIDs: Set<String> = []
    @Published var profilePingStates: [String: ProfilePingState] = [:]
    @Published var profileCountryCodes: [String: String] = [:]
    @Published var routerSocksModeEnabled = false
    @Published private(set) var routerSocksPort = 43_080
    @Published private(set) var routerConnection = RouterConnection.automatic
    @Published var fullSystemTunnelEnabled = false
    @Published var checkingOpenAIConnectivity = false
    @Published var openAIConnectivityLine = "OpenAI not checked"
    private var routerSocksProxyActive = false
    private var routerSocksTask: Task<Void, Never>?
    private var routerSocksTarget: RouterSocksTarget?
    private var routerPingTask: Task<Void, Never>?
    private static let routerProbeURL = "https://example.com/"

    nonisolated static let routerSocksPorts = [43_080, 10_808]
    nonisolated private static let fullTunnelHTTPPort = 2_091
    nonisolated private static let fullTunnelSocksPort = 2_092
    nonisolated private static let pingBatchSize = 3
    nonisolated private static let proxyPingTimeout: TimeInterval = 2.5
    nonisolated private static let connectedProbeURLs = [
        "https://www.youtube.com/generate_204",
        "https://www.gstatic.com/generate_204",
        "https://cp.cloudflare.com/generate_204",
        "http://cp.cloudflare.com/generate_204"
    ]
    nonisolated private static let exitLookupURLs = [
        "https://ipinfo.io/json",
        "https://ipwho.is/",
        "https://ipapi.co/json/"
    ]
    nonisolated private static let openAIProbeURLs = [
        "https://chatgpt.com/",
        "https://api.openai.com/v1/models",
        "https://auth.openai.com/"
    ]

    private struct PersistedAppState: Codable {
        var profiles: [ProfileSummary]
        var subscriptions: [SubscriptionSummary]
        var appRules: [AppRuleViewModel]
        var activeProfileId: String?
        var activeNodeId: String?
        var mode: TunnelMode?
        var collapsedSubscriptionIDs: [String]?
        var profileCountryCodes: [String: String]?
        var routerSocksModeEnabled: Bool?
        var routerSocksPort: Int?
        var routerConnection: RouterConnection?
        var fullSystemTunnelEnabled: Bool?
    }

    var activeProfile: ProfileSummary? {
        profiles.first { $0.id == tunnel.selectedProfileID } ?? profiles.first
    }

    var activeNode: ProxyNode? {
        guard let activeProfile else { return nil }
        return activeProfile.nodes.first { $0.id == tunnel.selectedNodeID } ?? activeProfile.nodes.first
    }

    var standaloneProfiles: [ProfileSummary] {
        let subscribedProfileIDs = Set(subscriptions.flatMap(\.profileIDs))
        return profiles.filter { !subscribedProfileIDs.contains($0.id) }
    }

    init() {
        loadPersistedState()
        tunnel.selectedProfileID = tunnel.selectedProfileID ?? profiles.first?.id
        tunnel.selectedNodeID = tunnel.selectedNodeID ?? profiles.first?.nodes.first?.id
        refreshConfigPreview()
        cleanupStaleProxyOnLaunch()
        foxMode = UserDefaults.standard.string(forKey: "v2dex.fox.mode") ?? "fastest"
        foxCountry = UserDefaults.standard.string(forKey: "v2dex.fox.country") ?? "US"
    }

    func toggleConnection() {
        if tunnel.connected || tunnel.connecting || routerSocksProxyActive {
            disconnect()
        } else {
            connect()
        }
    }

    func connect() {
        if connectionSource == "fox" { connectFox(); return }
        if routerSocksModeEnabled {
            connectRouterSocksProxy()
            return
        }

        guard let node = activeNode else {
            tunnel.lastError = "No config selected"
            statusLine = "No config selected"
            return
        }

        tunnel.connecting = true
        tunnel.lastError = nil
        routerSocksProxyActive = false
        statusLine = "Starting local proxy..."

        Task {
            do {
                let snapshot: TunnelStatusSnapshot
                if fullSystemTunnelEnabled {
                    let xrayConfigData = try XrayConfigBuilder.build(
                        node: node,
                        httpPort: Self.fullTunnelHTTPPort,
                        socksPort: Self.fullTunnelSocksPort
                    )
                    let tunConfigData = try SingboxConfigBuilder.buildTunToLocalSocks(
                        socksPort: Self.fullTunnelSocksPort,
                        directServer: node.server
                    )
                    snapshot = try SingboxRuntime.shared.startXrayBackedTun(
                        xrayConfigData: xrayConfigData,
                        tunConfigData: tunConfigData,
                        mode: .full,
                        localSocksPort: Self.fullTunnelSocksPort
                    )
                } else {
                    let configData = try XrayConfigBuilder.build(node: node)
                    snapshot = try SingboxRuntime.shared.startXray(
                        configData: configData,
                        mode: .full,
                        socksOnlySystemProxy: node.protocolType == "socks5"
                    )
                }

                await MainActor.run {
                    tunnel.connecting = snapshot.connecting
                    tunnel.connected = snapshot.connected
                    tunnel.lastConnectedAt = snapshot.lastConnectedAt ?? Date()
                    tunnel.lastError = nil
                    statusLine = fullSystemTunnelEnabled
                        ? "Full system tunnel connected via \(node.name). Checking exit location..."
                        : "Connected locally via \(node.name). Checking exit location..."
                }

                await refreshExitLocation(afterConnectingTo: node, proxyPort: activeLocalProxyPort)
                await runActivePing()
                await refreshOpenAIConnectivity()
            } catch {
                await MainActor.run {
                    tunnel.connecting = false
                    tunnel.connected = false
                    tunnel.lastError = error.localizedDescription
                    statusLine = "Connect failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cleanupStaleProxyOnLaunch() {
        Task {
            let snapshot = SingboxRuntime.shared.statusSnapshot()
            guard !snapshot.connected else { return }
            do {
                try SingboxRuntime.shared.stopIfNeeded()
            } catch {
                await MainActor.run {
                    tunnel.lastError = error.localizedDescription
                    statusLine = "Proxy cleanup warning: \(error.localizedDescription)"
                }
            }
        }
    }

    func disconnect() {
        if foxConnected || foxConnectTask != nil { disconnectFox(); return }
        if routerSocksTask != nil || routerSocksProxyActive {
            disconnectRouterSocksProxy()
            return
        }

        tunnel.connecting = true
        statusLine = "Disconnecting..."

        Task {
            do {
                try SingboxRuntime.shared.stopIfNeeded()
                await MainActor.run {
                    tunnel.connected = false
                    tunnel.connecting = false
                    tunnel.lastError = nil
                    tunnel.exitIP = nil
                    tunnel.countryCode = nil
                    tunnel.countryName = nil
                    routerSocksProxyActive = false
                    checkingOpenAIConnectivity = false
                    openAIConnectivityLine = "OpenAI not checked"
                    statusLine = "Disconnected. Wi-Fi proxies are off."
                }
            } catch {
                await MainActor.run {
                    tunnel.connected = false
                    tunnel.connecting = false
                    tunnel.lastError = error.localizedDescription
                    tunnel.exitIP = nil
                    tunnel.countryCode = nil
                    tunnel.countryName = nil
                    routerSocksProxyActive = false
                    checkingOpenAIConnectivity = false
                    openAIConnectivityLine = "OpenAI not checked"
                    statusLine = "Disconnected with cleanup warning: \(error.localizedDescription)"
                }
            }
        }
    }

    func setRouterSocksModeEnabled(_ enabled: Bool) {
        routerSocksModeEnabled = enabled
        if enabled {
            fullSystemTunnelEnabled = false
        }
        statusLine = enabled ? "Router SOCKS mode enabled" : "Router SOCKS mode disabled"
        persistState()
    }

    func setRouterSocksPort(_ port: Int) {
        guard Self.routerSocksPorts.contains(port), port != routerSocksPort,
              !tunnel.connecting else { return }
        routerSocksPort = port
        persistState()
        if routerSocksTask != nil {
            connectRouterSocksProxy()
        }
    }

    func setRouterConnection(_ connection: RouterConnection) {
        guard connection != routerConnection, !tunnel.connecting else { return }
        routerConnection = connection
        clearRouterPing()
        persistState()
        if routerSocksTask != nil { connectRouterSocksProxy() }
    }

    func setFullSystemTunnelEnabled(_ enabled: Bool) {
        guard !tunnel.connected, !tunnel.connecting else { return }
        fullSystemTunnelEnabled = enabled
        if enabled {
            routerSocksModeEnabled = false
        }
        statusLine = enabled
            ? "Full system tunnel enabled. Wi-Fi proxy will stay off."
            : "Full system tunnel disabled. Wi-Fi proxy mode restored."
        refreshConfigPreview()
        persistState()
    }

    private func connectRouterSocksProxy() {
        routerSocksTask?.cancel()
        clearRouterPing()
        routerSocksTarget = nil
        let port = routerSocksPort
        let connection = routerConnection
        tunnel.connecting = true
        tunnel.lastError = nil
        statusLine = "Detecting active network…"

        routerSocksTask = Task { [weak self] in
            var hasConnected = false
            let runtime = SingboxRuntime.shared
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let target = try runtime.activeRouterSocksTarget(connection: connection)
                    if target != routerSocksTarget {
                        clearRouterPing()
                        routerSocksTarget = nil
                        try runtime.disableRouterSocksProxy()
                        routerSocksProxyActive = false
                        tunnel.connected = false
                        tunnel.connecting = true
                        statusLine = "Testing SOCKS on \(target.service)…"

                        _ = try await ConnectivityTester.testHTTPViaLocalProxy(
                            url: Self.routerProbeURL, proxyHost: target.host, proxyPort: port, timeout: 5
                        )
                        try Task.checkCancellation()
                        try runtime.enableRouterSocksProxy(target: target, port: port, connection: connection)
                        routerSocksTarget = target
                        hasConnected = true
                        routerSocksProxyActive = true
                        tunnel.connected = true
                        tunnel.connecting = false
                        tunnel.lastConnectedAt = Date()
                        tunnel.lastError = nil
                        tunnel.exitIP = nil
                        tunnel.countryCode = nil
                        tunnel.countryName = nil
                        statusLine = "\(target.service) SOCKS: \(target.host):\(port)"
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    clearRouterPing()
                    routerSocksTarget = nil
                    var message = error.localizedDescription
                    do {
                        try runtime.disableRouterSocksProxy()
                        routerSocksProxyActive = false
                    } catch {
                        message += " · " + error.localizedDescription
                        routerSocksProxyActive = true
                    }
                    tunnel.connected = false
                    tunnel.connecting = hasConnected
                    tunnel.lastError = message
                    statusLine = "Router SOCKS: \(message)"
                    if !hasConnected {
                        routerSocksTask = nil
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func disconnectRouterSocksProxy() {
        routerSocksTask?.cancel()
        routerSocksTask = nil
        clearRouterPing()
        routerSocksTarget = nil
        tunnel.connected = false
        tunnel.connecting = false
        tunnel.exitIP = nil
        tunnel.countryCode = nil
        tunnel.countryName = nil
        do {
            try SingboxRuntime.shared.disableRouterSocksProxy()
            routerSocksProxyActive = false
            tunnel.lastError = nil
            statusLine = "Router SOCKS proxy is off."
        } catch {
            routerSocksProxyActive = true
            tunnel.lastError = error.localizedDescription
            statusLine = "Router SOCKS cleanup warning: \(error.localizedDescription)"
        }
    }

    func restoreRouterProxyOnExit() {
        if routerSocksTask != nil || routerSocksProxyActive {
            disconnectRouterSocksProxy()
        }
    }

    func setMode(_ mode: TunnelMode) {
        tunnel.mode = mode
        statusLine = mode == .full ? "System proxy enabled" : "App filter preview disabled on macOS without Network Extension"
        refreshConfigPreview()
        persistState()
    }

    func selectProfile(_ profile: ProfileSummary) {
        tunnel.selectedProfileID = profile.id
        tunnel.selectedNodeID = profile.nodes.first?.id
        statusLine = "Selected \(profile.title)"
        refreshConfigPreview()
        persistState()
    }

    func selectNode(_ node: ProxyNode) {
        tunnel.selectedNodeID = node.id
        statusLine = "Selected \(node.name)"
        refreshConfigPreview()
        persistState()
    }

    func toggleRule(_ rule: AppRuleViewModel) {
        guard let index = appRules.firstIndex(where: { $0.id == rule.id }) else { return }
        appRules[index].enabled.toggle()
        refreshConfigPreview()
        persistState()
    }

    func importFromClipboard() {
        let raw = NSPasteboard.general.string(forType: .string) ?? ""
        guard !raw.isEmpty else {
            statusLine = "Clipboard is empty"
            return
        }
        importSubscriptionLink(raw)
    }

    func importSubscriptionLink(_ link: String) {
        let cleaned = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            statusLine = "VLESS URI or subscription URL"
            return
        }

        let isSubscription = cleaned.lowercased().hasPrefix("http://") || cleaned.lowercased().hasPrefix("https://")
        if isSubscription {
            statusLine = "Importing subscription..."
        } else {
            statusLine = "Importing config..."
        }

        Task {
            do {
                let payload = try await SubscriptionImporter.importProfile(cleaned)
                let importedProfiles = payload.nodes.map { node in
                    ProfileSummary(
                        id: UUID().uuidString,
                        title: node.name,
                        source: isSubscription ? "Subscription" : "URI",
                        updatedAt: Date(),
                        trafficUsedGB: 0,
                        trafficTotalGB: Double(payload.usage?.totalBytes ?? 0) / 1_073_741_824,
                        nodes: [node]
                    )
                }

                await MainActor.run {
                    profiles.insert(contentsOf: importedProfiles, at: 0)
                    if isSubscription {
                        let subscription = SubscriptionSummary(
                            id: "sub-\(UUID().uuidString)",
                            title: subscriptionTitle(from: cleaned),
                            url: cleaned,
                            profileIDs: importedProfiles.map(\.id),
                            updatedAt: Date()
                        )
                        subscriptions.insert(subscription, at: 0)
                    }
                    if let first = importedProfiles.first {
                        selectProfile(first)
                    }
                    statusLine = "Imported \(importedProfiles.count) config(s)"
                    persistState()
                }
            } catch {
                await MainActor.run {
                    statusLine = isSubscription
                        ? "Subscription import failed: \(error.localizedDescription)"
                        : "Import failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func updateSubscription(_ subscription: SubscriptionSummary) {
        guard !updatingSubscriptionIDs.contains(subscription.id) else { return }
        updatingSubscriptionIDs.insert(subscription.id)
        statusLine = "Updating \(subscription.title)..."

        Task {
            do {
                let payload = try await SubscriptionImporter.importProfile(subscription.url)
                let refreshedProfiles = payload.nodes.map { node in
                    ProfileSummary(
                        id: UUID().uuidString,
                        title: node.name,
                        source: "Subscription",
                        updatedAt: Date(),
                        trafficUsedGB: 0,
                        trafficTotalGB: Double(payload.usage?.totalBytes ?? 0) / 1_073_741_824,
                        nodes: [node]
                    )
                }

                await MainActor.run {
                    let currentSubscription = subscriptions.first { $0.id == subscription.id } ?? subscription
                    let oldIDs = Set(currentSubscription.profileIDs)
                    profiles.removeAll { oldIDs.contains($0.id) }
                    profiles.insert(contentsOf: refreshedProfiles, at: 0)
                    if let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) {
                        subscriptions[index].profileIDs = refreshedProfiles.map(\.id)
                        subscriptions[index].updatedAt = Date()
                    }
                    if let first = refreshedProfiles.first {
                        selectProfile(first)
                    }
                    updatingSubscriptionIDs.remove(subscription.id)
                    statusLine = "Updated \(refreshedProfiles.count) configs from \(subscription.title)"
                    persistState()
                }
            } catch {
                await MainActor.run {
                    updatingSubscriptionIDs.remove(subscription.id)
                    statusLine = "Update failed for \(subscription.title): \(error.localizedDescription)"
                }
            }
        }
    }

    func renameProfile(_ profile: ProfileSummary) {
        promptRename(title: "Rename Config", message: "Enter a new name for this config.", placeholder: "Config name", value: profile.title) { [weak self] newTitle in
            guard let self, let index = self.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
            self.profiles[index].title = newTitle
            self.statusLine = "Renamed config to \(newTitle)"
            self.persistState()
        }
    }

    func deleteProfile(_ profile: ProfileSummary) {
        profiles.removeAll { $0.id == profile.id }
        subscriptions = subscriptions.map { subscription in
            var copy = subscription
            copy.profileIDs.removeAll { $0 == profile.id }
            return copy
        }.filter { !$0.profileIDs.isEmpty }
        if tunnel.selectedProfileID == profile.id {
            tunnel.selectedProfileID = profiles.first?.id
            tunnel.selectedNodeID = profiles.first?.nodes.first?.id
        }
        statusLine = "Deleted \(profile.title)"
        refreshConfigPreview()
        persistState()
    }

    func renameSubscription(_ subscription: SubscriptionSummary) {
        promptRename(title: "Rename Subscription", message: "Enter a new name for this subscription.", placeholder: "Subscription name", value: subscription.title) { [weak self] newTitle in
            guard let self, let index = self.subscriptions.firstIndex(where: { $0.id == subscription.id }) else { return }
            self.subscriptions[index].title = newTitle
            self.statusLine = "Renamed subscription to \(newTitle)"
            self.persistState()
        }
    }

    func deleteSubscription(_ subscription: SubscriptionSummary) {
        let profileIDs = Set(subscription.profileIDs)
        subscriptions.removeAll { $0.id == subscription.id }
        profiles.removeAll { profileIDs.contains($0.id) }
        if let active = tunnel.selectedProfileID, profileIDs.contains(active) {
            tunnel.selectedProfileID = profiles.first?.id
            tunnel.selectedNodeID = profiles.first?.nodes.first?.id
        }
        statusLine = "Deleted subscription \(subscription.title)"
        refreshConfigPreview()
        persistState()
    }

    func toggleSubscriptionCollapsed(_ subscription: SubscriptionSummary) {
        if collapsedSubscriptionIDs.contains(subscription.id) {
            collapsedSubscriptionIDs.remove(subscription.id)
        } else {
            collapsedSubscriptionIDs.insert(subscription.id)
        }
        persistState()
    }

    func pingProfile(_ profile: ProfileSummary) {
        guard let node = profile.nodes.first else { return }
        profilePingStates[profile.id] = .pinging
        statusLine = "Pinging \(profile.title)..."

        Task {
            do {
                async let measured = measuredLatency(for: node, profileID: profile.id)
                async let countryCode = Self.resolveProfileCountryCode(profile)
                let latency = try await measured
                let resolvedCountryCode = await countryCode
                await MainActor.run {
                    profilePingStates[profile.id] = latency > 850 ? .timeout : .latency(latency)
                    if let resolvedCountryCode {
                        profileCountryCodes[profile.id] = resolvedCountryCode
                    }
                    lastPingMs = latency
                    lastPingProfileID = profile.id
                    statusLine = latency > 850 ? "Ping failed for \(profile.title)" : "Pinged \(profile.title) in \(latency) ms"
                    sortProfilesByPing()
                    persistState()
                }
            } catch {
                await MainActor.run {
                    profilePingStates[profile.id] = .timeout
                    statusLine = "Ping failed for \(profile.title)"
                }
            }
        }
    }

    func pingAllProfiles() {
        guard !pingingAll else { return }
        let targets = standaloneProfiles
        guard !targets.isEmpty else {
            statusLine = "No saved standalone configs to ping."
            return
        }

        pingingAll = true
        statusLine = "Pinging saved configs..."
        targets.forEach { profilePingStates[$0.id] = .pinging }

        Task {
            await pingProfilesInBatches(targets)

            await MainActor.run {
                pingingAll = false
                statusLine = "Ping all complete."
                persistState()
            }
        }
    }

    func pingSubscription(_ subscription: SubscriptionSummary) {
        guard !pingingSubscriptionIDs.contains(subscription.id) else { return }
        pingingSubscriptionIDs.insert(subscription.id)
        statusLine = "Pinging \(subscription.title)..."

        let subscriptionProfiles = profiles.filter { subscription.profileIDs.contains($0.id) }
        subscriptionProfiles.forEach { profilePingStates[$0.id] = .pinging }

        Task {
            await pingProfilesInBatches(subscriptionProfiles)

            await MainActor.run {
                pingingSubscriptionIDs.remove(subscription.id)
                statusLine = "Ping complete for \(subscription.title)"
                persistState()
            }
        }
    }

    private func pingProfilesInBatches(_ targets: [ProfileSummary]) async {
        for startIndex in stride(from: 0, to: targets.count, by: Self.pingBatchSize) {
            let endIndex = min(startIndex + Self.pingBatchSize, targets.count)
            let batch = Array(targets[startIndex..<endIndex])

            await withTaskGroup(of: (String, Int?, String?).self) { group in
                for profile in batch {
                    group.addTask {
                        guard let node = profile.nodes.first else {
                            return (profile.id, nil, nil)
                        }
                        async let countryCode = Self.resolveProfileCountryCode(profile)
                        do {
                            let latency = try await Self.measuredProbeLatency(for: node)
                            return (profile.id, latency, await countryCode)
                        } catch {
                            return (profile.id, nil, await countryCode)
                        }
                    }
                }

                for await (profileID, latency, countryCode) in group {
                    await MainActor.run {
                        if let latency, latency <= 850 {
                            profilePingStates[profileID] = .latency(latency)
                        } else {
                            profilePingStates[profileID] = .timeout
                        }
                        if let countryCode {
                            profileCountryCodes[profileID] = countryCode
                        }
                        sortProfilesByPing()
                    }
                }
            }
        }
    }

    func runLatencyTest() {
        if routerSocksModeEnabled {
            pingRouterConnection()
            return
        }
        guard let activeProfile else {
            statusLine = "No imported config yet."
            return
        }
        pingProfile(activeProfile)
    }

    private func clearRouterPing() {
        routerPingTask?.cancel()
        routerPingTask = nil
        routerPingMs = nil
        routerPinging = false
    }

    private func pingRouterConnection() {
        guard !routerPinging, !tunnel.connecting else { return }
        guard tunnel.connected, routerSocksProxyActive, let target = routerSocksTarget else {
            statusLine = "Connect Router SOCKS first."
            return
        }
        let port = routerSocksPort
        routerPingMs = nil
        routerPinging = true
        routerPingTask = Task { [weak self] in
            let probe = try? await ConnectivityTester.testHTTPViaLocalProxy(
                url: Self.routerProbeURL, proxyHost: target.host, proxyPort: port, timeout: 8
            )
            guard let self, !Task.isCancelled else { return }
            defer {
                routerPinging = false
                routerPingTask = nil
            }
            guard tunnel.connected, routerSocksTarget == target, routerSocksPort == port,
                  (try? SingboxRuntime.shared.activeRouterSocksTarget(connection: routerConnection)) == target else { return }
            routerPingMs = probe?.latencyMs
            let result = probe.map { "\($0.latencyMs) ms" } ?? "Timeout"
            statusLine = "\(target.service) SOCKS: \(target.host):\(port) · \(result)"
        }
    }

    func checkOpenAIConnectivity() {
        guard tunnel.connected else {
            openAIConnectivityLine = "Connect first to test OpenAI"
            return
        }

        Task {
            await refreshOpenAIConnectivity()
        }
    }

    func refreshConfigPreview() {
        guard let node = activeNode else {
            configPreview = "{}"
            return
        }

        do {
            let data = fullSystemTunnelEnabled
                ? try SingboxConfigBuilder.buildTunToLocalSocks(
                    socksPort: Self.fullTunnelSocksPort,
                    directServer: node.server
                )
                : try XrayConfigBuilder.build(node: node)
            configPreview = String(decoding: data, as: UTF8.self)
        } catch {
            configPreview = "{\n  \"error\": \"\(error.localizedDescription)\"\n}"
        }
    }

    func discoverApplications() {
        statusLine = "Per-app routing requires a signed Network Extension on macOS."
    }

    var filteredRules: [AppRuleViewModel] {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return appRules }
        return appRules.filter {
            $0.name.localizedCaseInsensitiveContains(term) ||
            $0.processName.localizedCaseInsensitiveContains(term) ||
            $0.bundleId.localizedCaseInsensitiveContains(term)
        }
    }

    private func runActivePing() async {
        guard let activeProfile else { return }
        await MainActor.run {
            pinging = true
            profilePingStates[activeProfile.id] = .pinging
            statusLine = "Pinging \(activeProfile.title)..."
        }

        do {
            let latency = try await measuredLatency(for: activeProfile.nodes[0], profileID: activeProfile.id)
            await MainActor.run {
                pinging = false
                profilePingStates[activeProfile.id] = latency > 850 ? .timeout : .latency(latency)
                lastPingMs = latency
                lastPingProfileID = activeProfile.id
                statusLine = latency > 850 ? "Ping failed for \(activeProfile.title)" : "Pinged \(activeProfile.title) in \(latency) ms"
                sortProfilesByPing()
            }
        } catch {
            await MainActor.run {
                pinging = false
                profilePingStates[activeProfile.id] = .timeout
                statusLine = "Ping failed for \(activeProfile.title)"
            }
        }
    }

    private func refreshOpenAIConnectivity() async {
        await MainActor.run {
            checkingOpenAIConnectivity = true
            openAIConnectivityLine = "Checking OpenAI..."
        }

        do {
            let result = try await Self.testOpenAIReachability(proxyPort: activeLocalProxyPort)
            await MainActor.run {
                checkingOpenAIConnectivity = false
                openAIConnectivityLine = "OpenAI reachable in \(result.latencyMs) ms"
            }
        } catch {
            await MainActor.run {
                checkingOpenAIConnectivity = false
                openAIConnectivityLine = "OpenAI blocked on this config"
            }
        }
    }

    private nonisolated static func testOpenAIReachability(proxyPort: Int) async throws -> TunnelHTTPProbeResult {
        var lastError: Error?
        for url in openAIProbeURLs {
            do {
                return try await ConnectivityTester.testHTTPReachabilityViaLocalProxy(
                    url: url,
                    proxyHost: SingboxConfigBuilder.loopbackProxyHost,
                    proxyPort: proxyPort,
                    timeout: 5
                )
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.cannotConnectToHost)
    }

    private func measuredLatency(for node: ProxyNode, profileID: String?) async throws -> Int {
        if tunnel.connected,
           profileID == nil || profileID == activeProfile?.id {
            _ = try await Self.measuredConnectedProxyLatency(proxyPort: activeLocalProxyPort)
            return try await Self.measuredEndpointLatency(for: node)
        }

        return try await Self.measuredProbeLatency(for: node)
    }

    private nonisolated static func measuredConnectedProxyLatency(proxyPort: Int) async throws -> Int {
        var lastError: Error?
        for url in connectedProbeURLs {
            do {
                let result = try await ConnectivityTester.testHTTPViaLocalProxy(
                    url: url,
                    proxyHost: SingboxConfigBuilder.loopbackProxyHost,
                    proxyPort: proxyPort,
                    timeout: proxyPingTimeout
                )
                return result.latencyMs
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.timedOut)
    }

    private nonisolated static func measuredProbeLatency(for node: ProxyNode) async throws -> Int {
        try await measuredEndpointLatency(for: node)
    }

    private nonisolated static func measuredEndpointLatency(for node: ProxyNode) async throws -> Int {
        try await ConnectivityTester.testEndpointPing(to: node, timeout: proxyPingTimeout)
    }

    private nonisolated static func resolveProfileCountryCode(_ profile: ProfileSummary) async -> String? {
        if let fromText = inferCountryCode(from: "\(profile.title) \(profile.nodes.first?.name ?? "")") {
            return fromText
        }
        guard let server = profile.nodes.first?.server, !server.isEmpty else {
            return nil
        }
        return await lookupCountryCode(for: server)
    }

    private nonisolated static func lookupCountryCode(for server: String) async -> String? {
        guard let encodedServer = server.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        do {
            let response = try await ConnectivityTester.fetchTextDirect(
                url: "http://ip-api.com/json/\(encodedServer)?fields=status,countryCode,query",
                timeout: 2
            )
            guard let data = response.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "success",
                  let code = json["countryCode"] as? String,
                  code.count == 2
            else {
                return nil
            }
            return code.uppercased()
        } catch {
            return nil
        }
    }

    private nonisolated static func inferCountryCode(from text: String) -> String? {
        if let flagCode = countryCodeFromFlagEmoji(text) {
            return flagCode
        }

        let normalized = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
        let names: [(String, String)] = [
            ("united states", "US"), ("usa", "US"), ("u.s.a", "US"), ("america", "US"),
            ("canada", "CA"),
            ("germany", "DE"), ("deutschland", "DE"),
            ("france", "FR"),
            ("netherlands", "NL"), ("holland", "NL"),
            ("united kingdom", "GB"), ("uk", "GB"), ("england", "GB"),
            ("turkey", "TR"), ("turkiye", "TR"),
            ("finland", "FI"),
            ("sweden", "SE"),
            ("norway", "NO"),
            ("italy", "IT"),
            ("spain", "ES"),
            ("poland", "PL"),
            ("romania", "RO"),
            ("singapore", "SG"),
            ("japan", "JP"),
            ("korea", "KR"),
            ("india", "IN"),
            ("australia", "AU"),
            ("russia", "RU"),
            ("uae", "AE"), ("emirates", "AE"),
            ("iran", "IR")
        ]

        return names.first { normalized.contains($0.0) }?.1
    }

    private nonisolated static func countryCodeFromFlagEmoji(_ text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        for index in scalars.indices.dropLast() {
            let first = scalars[index].value
            let second = scalars[scalars.index(after: index)].value
            let regionalIndicatorBase: UInt32 = 127397
            guard (127462...127487).contains(first),
                  (127462...127487).contains(second),
                  let firstScalar = UnicodeScalar(first - regionalIndicatorBase),
                  let secondScalar = UnicodeScalar(second - regionalIndicatorBase)
            else {
                continue
            }
            return "\(String(firstScalar))\(String(secondScalar))"
        }
        return nil
    }

    private var activeLocalProxyPort: Int {
        fullSystemTunnelEnabled ? Self.fullTunnelSocksPort : SingboxConfigBuilder.localProxyPort
    }

    var connectionTitle: String {
        if connectionSource == "fox" {
            if foxMode == "fastest" { return "Fox · Fastest" }
            return "Fox · \(foxLocations.first(where: { $0.code == foxCountry })?.name ?? foxCountry)"
        }
        return activeProfile?.title ?? "No config selected"
    }

    func selectConnectionSource(_ value: String) {
        guard !tunnel.connected, !tunnel.connecting else { return }
        connectionSource = value
        lastPingMs = nil
        if value == "fox" { refreshFox() }
    }

    func setFoxSelection(mode: String, country: String? = nil) {
        guard !tunnel.connected, !tunnel.connecting else { return }
        foxMode = mode
        if let country { foxCountry = country }
        UserDefaults.standard.set(foxMode, forKey: "v2dex.fox.mode")
        UserDefaults.standard.set(foxCountry, forKey: "v2dex.fox.country")
        if mode == "location", foxAccountReady, !foxLocations.contains(where: { $0.pingMS != nil || $0.pingError != nil }) { pingFox() }
    }

    func refreshFox() {
        guard !foxLoading else { return }
        foxLoading = true
        Task {
            defer { foxLoading = false }
            do {
                foxLocations = try await FoxRuntime.shared.locations()
                let json = try await FoxRuntime.shared.request("status")
                foxAccountReady = ((json["accounts"] as? [String: Int])?["total"] ?? 0) > 0
                foxAccountLine = foxAccountReady ? FoxRuntime.accountEmail : "Sign in to Firefox"
                if let account = json["active_account"] as? [String: Any] {
                    foxAccountLine = account["email"] as? String ?? FoxRuntime.accountEmail
                }
                if !tunnel.connected, !tunnel.connecting, tunnel.lastError == nil { statusLine = "Fox ready · direct from this Mac" }
                if foxMode == "location", foxAccountReady, !foxLocations.contains(where: { $0.pingMS != nil || $0.pingError != nil }) { pingFox() }
            } catch { statusLine = error.localizedDescription }
        }
    }

    func pingFox() {
        guard !foxPinging else { return }
        foxPinging = true
        Task {
            defer { foxPinging = false; foxPendingPingCodes = [] }
            do { try await measureFoxLocations(); statusLine = "Fox delays updated" }
            catch { statusLine = error.localizedDescription }
        }
    }

    private func measureFoxLocations() async throws {
        foxPendingPingCodes = Set(foxLocations.map(\.code))
        foxLocations = try await FoxRuntime.shared.ping { [weak self] location in
            await self?.receiveFoxPing(location)
        }
    }

    private func receiveFoxPing(_ location: FoxLocation) {
        if let index = foxLocations.firstIndex(where: { $0.code == location.code }) {
            foxLocations[index] = location
        } else {
            foxLocations.append(location)
        }
        foxPendingPingCodes.remove(location.code)
    }

    func pingFoxConnection() {
        guard foxConnected, tunnel.connected else { pingFox(); return }
        guard !pinging, !tunnel.connecting else { return }
        pinging = true
        let port = activeLocalProxyPort
        Task {
            defer { pinging = false }
            do {
                // Use the existing local tunnel, without probing or changing
                // any other country, account, or selected endpoint.
                let probe = try await ConnectivityTester.testHTTPViaLocalProxy(
                    url: "https://www.gstatic.com/generate_204",
                    proxyHost: "127.0.0.1", proxyPort: port, timeout: 5)
                guard foxConnected, tunnel.connected else { return }
                lastPingMs = probe.latencyMs
                statusLine = "Fox connected tunnel · \(probe.latencyMs) ms"
            } catch {
                guard foxConnected, tunnel.connected else { return }
                lastPingMs = nil
                statusLine = "Fox connected tunnel · Timeout"
            }
        }
    }

    func signInFox(password: String) {
        guard !foxSigningIn else { return }
        foxSigningIn = true
        Task {
            do {
                foxSignIn = try await FoxRuntime.shared.signIn(email: FoxRuntime.accountEmail, password: password)
                pollFoxSignIn()
            } catch { statusLine = error.localizedDescription; foxSigningIn = false }
        }
    }
    func answerFoxSignIn(_ value: String) {
        guard let signin = foxSignIn else { return }
        Task {
            do { foxSignIn = try await FoxRuntime.shared.answer(signin.id, value: value); pollFoxSignIn() }
            catch { statusLine = error.localizedDescription }
        }
    }
    private func pollFoxSignIn() {
        foxPollTask?.cancel()
        foxPollTask = Task {
            while !Task.isCancelled, let signin = foxSignIn {
                do {
                    let state = try await FoxRuntime.shared.signInState(signin.id)
                    foxSignIn = state
                    if state.step == "done" {
                        foxSigningIn = false; showingFoxSignIn = false; foxSignIn = nil
                        refreshFox(); return
                    }
                    if ["failed", "cancelled"].contains(state.step) { foxSigningIn = false; return }
                    try await Task.sleep(for: .seconds(1))
                } catch { if !Task.isCancelled { statusLine = error.localizedDescription; foxSigningIn = false }; return }
            }
        }
    }

    private func connectFox() {
        guard !tunnel.connecting, !tunnel.connected else { return }
        tunnel.connecting = true; tunnel.lastError = nil; statusLine = "Connecting Fox..."
        let selection = foxMode == "fastest" ? "fastest" : foxCountry
        let useTun = fullSystemTunnelEnabled
        foxConnectTask = Task {
            var startedRouting = false
            do {
                try await FoxRuntime.shared.ensureStarted()
                try Task.checkCancellation()
                let accountStatus = try await FoxRuntime.shared.request("status")
                guard ((accountStatus["accounts"] as? [String: Int])?["total"] ?? 0) > 0 else {
                    showingFoxSignIn = true
                    throw FoxError.unavailable("Sign in to your Firefox account first")
                }
                if selection == "fastest" {
                    statusLine = "Finding the fastest Fox location..."
                    while foxPinging { try await Task.sleep(for: .milliseconds(200)) }
                    if !foxLocations.contains(where: { $0.pingMS != nil }) {
                        foxPinging = true
                        do { try await measureFoxLocations(); foxPinging = false; foxPendingPingCodes = [] }
                        catch { foxPinging = false; foxPendingPingCodes = []; throw error }
                    }
                    try Task.checkCancellation()
                }
                try await FoxRuntime.shared.select(selection)
                try Task.checkCancellation()
                try await FoxRuntime.shared.power(true)
                // Opening a local socket alone does not prove upstream health.
                // The engine's real HTTP test must pass before routing this Mac.
                var probe: TunnelHTTPProbeResult?
                var lastProbeError: Error = URLError(.cannotConnectToHost)
                // The engine connects lazily: a real request, rather than a
                // status poll, wakes it and performs fastest-country selection.
                for _ in 0..<3 {
                    try Task.checkCancellation()
                    do {
                        probe = try await ConnectivityTester.testHTTPViaLocalProxy(url: "https://www.gstatic.com/generate_204", proxyHost: "127.0.0.1", proxyPort: FoxRuntime.proxyPort, timeout: 30)
                        break
                    } catch {
                        lastProbeError = error
                        try await Task.sleep(for: .milliseconds(300))
                    }
                }
                guard let probe else { throw lastProbeError }
                lastPingMs = probe.latencyMs
                try Task.checkCancellation()
                let node = ProxyNode(id: "v2dex-local-fox", name: "Fox", protocolType: "socks5", server: "127.0.0.1", port: FoxRuntime.proxyPort, security: nil, transport: nil, sni: nil, path: nil)
                let xrayData = try FoxConfigBuilder.xray(
                    httpPort: useTun ? Self.fullTunnelHTTPPort : XrayConfigBuilder.localHTTPProxyPort,
                    socksPort: useTun ? Self.fullTunnelSocksPort : XrayConfigBuilder.localSocksProxyPort)
                let egress = useTun ? try await FoxRuntime.shared.egressAddresses() : []
                let tunData = try FoxConfigBuilder.tun(socksPort: Self.fullTunnelSocksPort, egressAddresses: egress)
                startedRouting = true
                let snapshot = try await Task.detached {
                    if useTun {
                        return try SingboxRuntime.shared.startXrayBackedTun(xrayConfigData: xrayData,
                            tunConfigData: tunData, mode: .full, localSocksPort: Self.fullTunnelSocksPort)
                    }
                    return try SingboxRuntime.shared.startXray(configData: xrayData, mode: .full)
                }.value
                try Task.checkCancellation()
                foxConnected = true; tunnel.connected = snapshot.connected; tunnel.connecting = false
                tunnel.lastConnectedAt = Date(); statusLine = "Fox connected · \(useTun ? "Full Tunnel" : "System proxy")"
                foxConnectTask = nil
                await refreshExitLocation(afterConnectingTo: node, proxyPort: activeLocalProxyPort)
            } catch {
                if startedRouting { try? SingboxRuntime.shared.stopIfNeeded() }
                try? await FoxRuntime.shared.power(false)
                tunnel.connected = false; tunnel.connecting = false; foxConnected = false; foxConnectTask = nil
                if !(error is CancellationError) { tunnel.lastError = error.localizedDescription; statusLine = "Fox: \(error.localizedDescription)" }
                else { statusLine = "Disconnected" }
            }
        }
    }
    private func disconnectFox() {
        if let task = foxConnectTask {
            task.cancel(); statusLine = "Disconnecting Fox..."
            Task { try? await FoxRuntime.shared.power(false) }
            return
        }
        tunnel.connecting = true
        Task {
            do {
                try SingboxRuntime.shared.stopIfNeeded()
                try await FoxRuntime.shared.power(false)
                tunnel.lastError = nil; statusLine = "Disconnected"
            } catch { tunnel.lastError = error.localizedDescription; statusLine = error.localizedDescription }
            foxConnected = false; tunnel.connected = false; tunnel.connecting = false
            tunnel.exitIP = nil; tunnel.countryCode = nil; tunnel.countryName = nil
        }
    }

    private func refreshExitLocation(afterConnectingTo node: ProxyNode, proxyPort: Int) async {
        do {
            let response = try await Self.fetchExitLocationPayload(proxyPort: proxyPort)
            let location = parseLocationPayload(response)
            await MainActor.run {
                tunnel.exitIP = location.ip
                tunnel.countryCode = location.countryCode
                tunnel.countryName = location.countryName
                if let profileID = tunnel.selectedProfileID, let countryCode = location.countryCode {
                    profileCountryCodes[profileID] = countryCode
                    persistState()
                }
                statusLine = "Connected via \(node.name)"
            }
        } catch {
            await MainActor.run {
                statusLine = "Connected via \(node.name), but exit country lookup failed."
            }
        }
    }

    private nonisolated static func fetchExitLocationPayload(proxyPort: Int) async throws -> String {
        var lastError: Error?
        for url in exitLookupURLs {
            do {
                let response = try await ConnectivityTester.fetchTextViaLocalProxy(
                    url: url,
                    proxyHost: SingboxConfigBuilder.loopbackProxyHost,
                    proxyPort: proxyPort,
                    timeout: 4
                )
                if response.contains("country") || response.contains("country_code") || response.contains("countryCode") {
                    return response
                }
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.timedOut)
    }

    private func parseLocationPayload(_ response: String) -> (ip: String?, countryCode: String?, countryName: String?) {
        guard let data = response.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (nil, nil, nil)
        }

        let ip = json["ip"] as? String ?? json["query"] as? String
        let country = json["country"] as? String
        let countryCode = json["country_code"] as? String
            ?? json["countryCode"] as? String
            ?? (country?.count == 2 ? country : nil)
        let countryName = (country?.count == 2 ? nil : country) ?? json["country_name"] as? String
        return (ip, countryCode?.uppercased(), countryName)
    }

    private func sortProfilesByPing() {
        profiles.sort { lhs, rhs in
            pingSortValue(lhs.id) < pingSortValue(rhs.id)
        }
    }

    private func pingSortValue(_ profileID: String) -> Int {
        switch profilePingStates[profileID] {
        case let .latency(ms):
            return ms
        case .timeout:
            return 10_000
        case .pinging:
            return 9_000
        case .idle, .none:
            return 8_000
        }
    }

    private func subscriptionTitle(from value: String) -> String {
        guard let url = URL(string: value), let host = url.host else {
            return "Subscription"
        }
        let lastPath = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return lastPath.isEmpty ? host : lastPath
    }

    private func persistState() {
        let state = PersistedAppState(
            profiles: profiles,
            subscriptions: subscriptions,
            appRules: appRules,
            activeProfileId: tunnel.selectedProfileID,
            activeNodeId: tunnel.selectedNodeID,
            mode: tunnel.mode,
            collapsedSubscriptionIDs: Array(collapsedSubscriptionIDs),
            profileCountryCodes: profileCountryCodes,
            routerSocksModeEnabled: routerSocksModeEnabled,
            routerSocksPort: routerSocksPort,
            routerConnection: routerConnection,
            fullSystemTunnelEnabled: fullSystemTunnelEnabled
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state),
              let raw = String(data: data, encoding: .utf8)
        else {
            return
        }
        UserDefaults.standard.set(raw, forKey: "v2dex.persisted.app.state")
    }

    private func loadPersistedState() {
        guard let raw = UserDefaults.standard.string(forKey: "v2dex.persisted.app.state"),
              let data = raw.data(using: .utf8)
        else {
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)

            let fractionalFormatter = ISO8601DateFormatter()
            fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractionalFormatter.date(from: value) {
                return date
            }

            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: value) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid date"
            )
        }

        guard let state = try? decoder.decode(PersistedAppState.self, from: data) else {
            statusLine = "Saved profile could not be loaded"
            return
        }

        if !state.profiles.isEmpty {
            profiles = state.profiles
        }
        subscriptions = state.subscriptions
        if !state.appRules.isEmpty {
            appRules = state.appRules
        }
        tunnel.selectedProfileID = state.activeProfileId
        tunnel.selectedNodeID = state.activeNodeId
        tunnel.mode = state.mode ?? .full
        collapsedSubscriptionIDs = Set(state.collapsedSubscriptionIDs ?? [])
        profileCountryCodes = state.profileCountryCodes ?? [:]
        routerSocksModeEnabled = state.routerSocksModeEnabled ?? false
        routerConnection = state.routerConnection ?? .automatic
        routerSocksPort = Self.routerSocksPorts.contains(state.routerSocksPort ?? 43_080)
            ? (state.routerSocksPort ?? 43_080) : 43_080
        fullSystemTunnelEnabled = state.fullSystemTunnelEnabled ?? false
        if routerSocksModeEnabled && fullSystemTunnelEnabled {
            routerSocksModeEnabled = false
        }
        statusLine = "Loaded saved config"
    }

    private func promptRename(
        title: String,
        message: String,
        placeholder: String,
        value: String,
        onSave: @escaping (String) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.placeholderString = placeholder
        input.stringValue = value
        alert.accessoryView = input

        if alert.runModal() == .alertFirstButtonReturn {
            let cleaned = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            onSave(cleaned)
        }
    }
}
