import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

@main
struct ArkLineApp: App {
    @StateObject private var appState = AppState()
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPrivacyOverlay = false
    @State private var privacyOverlayTask: Task<Void, Never>?

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .preferredColorScheme(appState.colorScheme)
                .overlay {
                    if showPrivacyOverlay {
                        PrivacyOverlayView()
                            .transition(.opacity)
                    }
                }
                .onAppear {
                    setupAppearance()
                    setupNotifications()
                    migrateNotificationKeys()
                    CrashReportingService.shared.register()
                    RevenueCatService.shared.configure()
                    DictionaryStore.shared.loadIfNeeded()
                    Task {
                        await BroadcastNotificationService.shared.syncDeviceTokenIfNeeded()
                        await AnalyticsService.shared.trackAppOpen()
                        // If we already have a signed-in user from session restore,
                        // link them to RevenueCat so the appUserID matches our
                        // Supabase user_id for webhook attribution.
                        if appState.isAuthenticated, let userId = appState.currentUser?.id {
                            await RevenueCatService.shared.logIn(userId: userId)
                        }
                        // Warm the authoritative subscription gate on launch.
                        await appState.refreshSubscriptionStatus()
                        // Restore cloud-synced dashboard layout + settings on launch.
                        await appState.restorePreferencesFromCloud()
                    }
                    // Cold-start deep link: if the app was LAUNCHED by a notification
                    // tap, replay it once the UI's subscribers have mounted so it
                    // routes exactly like a warm tap. Previously only 'swing_signal'
                    // had a cold-start path; every other type silently did nothing.
                    Task {
                        try? await Task.sleep(for: .milliseconds(800))
                        replayLaunchNotificationTap()
                    }
                }
                .onOpenURL { url in
                    Task {
                        await handleDeepLink(url)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("BriefingNotificationTapped"))) { _ in
                    appState.selectedTab = .home
                    appState.shouldRefreshBriefing = true
                    appState.shouldExpandBriefing = true
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("QPSChangeNotificationTapped"))) { notification in
                    appState.selectedTab = .home
                    // Carry the specific coin so Home can open its signal detail;
                    // fall back to "scroll" (generic scroll to the signals widget).
                    let asset = notification.userInfo?["id"] as? String
                    appState.pendingQPSAsset = (asset?.isEmpty == false) ? asset : "scroll"
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("DCANotificationTapped"))) { notification in
                    appState.selectedTab = .profile
                    // "open" triggers Profile to push the DCA list; the specific
                    // reminder id (if any) is picked up by the list to open it.
                    let reminderId = notification.userInfo?["id"] as? String
                    if let rid = reminderId, !rid.isEmpty, rid != "open" {
                        appState.pendingDCAReminderOpenId = rid
                    }
                    appState.pendingDCAReminderId = "open"
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ModelPortfolioNotificationTapped"))) { notification in
                    appState.selectedTab = .portfolio
                    appState.pendingModelPortfolioStrategy = notification.userInfo?["id"] as? String
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SentimentRegimeNotificationTapped"))) { _ in
                    appState.selectedTab = .market
                    appState.pendingSentimentRegime = true
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MarketDeckNotificationTapped"))) { notification in
                    appState.selectedTab = .home
                    appState.pendingMarketDeckId = notification.userInfo?["id"] as? String ?? "latest"
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("FeatureRequestNotificationTapped"))) { _ in
                    appState.selectedTab = .profile
                    appState.pendingOpenFeatureBacklog = true
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("RotationSignalNotificationTapped"))) { _ in
                    appState.selectedTab = .home
                    appState.pendingShowRotation = true
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                // Only obscure when the app is actually backgrounded (app switcher /
                // home screen). Show instantly so the overlay is up before iOS takes
                // the app-switcher snapshot. Transient .inactive states — notification
                // banners, Control Center, Notification Center — are intentionally
                // ignored so the overlay no longer flashes during normal use.
                privacyOverlayTask?.cancel()
                privacyOverlayTask = nil
                showPrivacyOverlay = true
                Task { await AnalyticsService.shared.flush() }
                // Push any dashboard/settings changes to the cloud as we leave.
                Task { await appState.uploadPreferences(force: false) }
                // Refresh the daily digest content with the latest briefing + unread count.
                Task { await DailyDigestScheduler.rearm(unreadInsights: appState.insightsUnreadCount) }
            } else if newPhase == .active {
                // Returning to the foreground — hide the overlay.
                privacyOverlayTask?.cancel()
                privacyOverlayTask = nil
                withAnimation(.easeOut(duration: 0.2)) {
                    showPrivacyOverlay = false
                }
                appState.refreshUserProfileCancellable()
                Task { await IncrementalPriceStore.shared.resetCooldowns() }
                BroadcastNotificationService.shared.clearBadge()
                // Pick up layout/settings changes made on another device.
                Task { await appState.restorePreferencesFromCloud() }
                // Keep the daily digest content current on return to foreground.
                Task { await DailyDigestScheduler.rearm(unreadInsights: appState.insightsUnreadCount) }
            }
            // .inactive: intentionally no-op — see the .background comment above.
        }
    }

    /// Replays a notification tap that LAUNCHED the app (cold start) through the
    /// same NotificationCenter event a warm tap uses, so every notification type
    /// deep-links consistently. Runs after a short delay so ContentView's
    /// `.onReceive` subscribers are mounted. Ignores a stale pending result.
    /// Types whose tap handler lives at the app root (ContentView `.onReceive`),
    /// so a mounted subscriber always exists — safe to deliver via a posted event.
    /// swing_signal / broadcast are handled by view-local subscribers, so their
    /// cold-start path stays with `pendingNotificationResult` (consumed by those
    /// views) — the replay leaves them alone to avoid a regress. rotation_signal
    /// is root-handled (Home opens the rotation detail), so it is replayed here.
    private static let rootHandledNotificationTypes: Set<String> = [
        "briefing", "daily_digest", "qps_change", "dca_reminder",
        "model_portfolio", "sentiment_regime", "market_deck",
        "feature_request", "rotation_signal"
    ]

    @MainActor
    private func replayLaunchNotificationTap() {
        let service = BroadcastNotificationService.shared
        guard let pending = service.pendingNotificationResult,
              let capturedAt = service.pendingNotificationTime,
              Date().timeIntervalSince(capturedAt) < 20 else {
            // Nothing pending, or stale (an old warm tap) — clear so it can't misfire.
            service.pendingNotificationResult = nil
            service.pendingNotificationTime = nil
            return
        }

        // Only replay root-handled types. Leave view-local ones (swing_signal,
        // broadcast) for their own consumers to pick up.
        guard Self.rootHandledNotificationTypes.contains(pending.type) else { return }

        service.pendingNotificationResult = nil
        service.pendingNotificationTime = nil
        NotificationCenter.default.post(
            name: BroadcastNotificationService.tapNotificationName(for: pending.type),
            object: nil,
            userInfo: ["type": pending.type, "id": pending.id]
        )
    }

    /// One-time migration: copy the old DCA reminder key to the new service key.
    private func migrateNotificationKeys() {
        let defaults = Foundation.UserDefaults.standard
        let migrationKey = "arkline_notification_keys_migrated_v1"
        guard !defaults.bool(forKey: migrationKey) else { return }

        // The only old key that was functional was "notifyDCAReminders"
        if let oldValue = defaults.object(forKey: "notifyDCAReminders") as? Bool {
            defaults.set(oldValue, forKey: Constants.UserDefaults.notifyDCAReminders)
        }

        defaults.set(true, forKey: migrationKey)
    }

    private func setupNotifications() {
        // Register notification categories
        BroadcastNotificationService.shared.registerNotificationCategories()

        // Set notification delegate
        UNUserNotificationCenter.current().delegate = appDelegate

        // Request notification permission and register for remote notifications
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
            if let error = error {
                logError("Notification permission error: \(error)", category: .data)
            }
            if granted {
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
                // Arm the digest now that we have permission (first-launch path).
                Task { await DailyDigestScheduler.rearm(unreadInsights: appState.insightsUnreadCount) }
            }
        }

        // Cancel any legacy local briefing notifications —
        // server-side push handles this now
        BriefingNotificationScheduler.cancelAll()

        // Arm the once-daily local digest with the latest cached content.
        Task { await DailyDigestScheduler.rearm(unreadInsights: appState.insightsUnreadCount) }
    }

    private func handleDeepLink(_ url: URL) async {
        guard url.scheme == "arkline" else { return }

        if url.host == "invite" {
            // Handle invite deep link: arkline://invite?code=ARK-XXXXXX
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
                  code.range(of: #"^ARK-[A-Z0-9]{6}$"#, options: .regularExpression) != nil else { return }

            await MainActor.run {
                NotificationCenter.default.post(
                    name: .inviteCodeDeepLink,
                    object: nil,
                    userInfo: ["code": code]
                )
            }
        } else if url.host == "briefing" {
            await MainActor.run { appState.selectedTab = .home }
        } else if url.host == "broadcast" {
            // Handle broadcast deep link: arkline://broadcast?id=UUID
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let id = components.queryItems?.first(where: { $0.name == "id" })?.value,
               UUID(uuidString: id) != nil {
                await MainActor.run {
                    appState.selectedTab = .insights
                    appState.pendingBroadcastId = id
                }
            }
        } else if url.host == "auth" || url.path.contains("callback") {
            // Handle Supabase auth callback
            do {
                let session = try await SupabaseManager.shared.client.auth.session(from: url)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: Notification.Name("DeepLinkAuthSuccess"),
                        object: nil,
                        userInfo: ["session": session]
                    )
                }
            } catch {
                logError("Error handling auth callback: \(error)", category: .network)
            }
        }
    }

    private func setupAppearance() {
        #if canImport(UIKit)
        // Configure UIKit appearance for components that need it
        // Use label color which adapts to light/dark mode automatically
        UINavigationBar.appearance().largeTitleTextAttributes = [
            .foregroundColor: UIColor.label
        ]
        UINavigationBar.appearance().titleTextAttributes = [
            .foregroundColor: UIColor.label
        ]
        UITableView.appearance().backgroundColor = .clear
        UITableViewCell.appearance().backgroundColor = .clear
        UIRefreshControl.appearance().tintColor = UIColor(AppColors.accent)
        #endif
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let inviteCodeDeepLink = Notification.Name("InviteCodeDeepLink")
}

// MARK: - App State
// MARK: - Core Asset Type
/// Represents the core cryptocurrency assets that can be displayed in the Core widget
enum CoreAsset: String, CaseIterable, Codable, Identifiable {
    case btc = "BTC"
    case eth = "ETH"
    case sol = "SOL"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .btc: return "Bitcoin"
        case .eth: return "Ethereum"
        case .sol: return "Solana"
        }
    }

    var coinGeckoId: String {
        switch self {
        case .btc: return "bitcoin"
        case .eth: return "ethereum"
        case .sol: return "solana"
        }
    }

    var icon: String {
        switch self {
        case .btc: return "bitcoinsign.circle.fill"
        case .eth: return "diamond.fill"
        case .sol: return "solana-logo" // Image asset name
        }
    }

    /// Whether the icon is an SF Symbol (true) or an image asset (false)
    var isSystemIcon: Bool {
        switch self {
        case .btc, .eth: return true
        case .sol: return false
        }
    }

    static var defaultEnabled: Set<CoreAsset> {
        [.btc, .eth, .sol]
    }
}

@MainActor
class AppState: ObservableObject {
    @Published var isAuthenticated = false
    @Published var isOnboarded = false
    @Published var currentUser: User?
    @Published var darkModePreference: Constants.DarkModePreference = .automatic
    @Published var avatarColorTheme: Constants.AvatarColorTheme = .ocean
    @Published var chartColorPalette: Constants.ChartColorPalette = .classic
    @Published var preferredCurrency: String = "USD"
    @Published var widgetConfiguration: WidgetConfiguration = WidgetConfiguration()
    @Published var marketWidgetConfiguration: MarketWidgetConfiguration = MarketWidgetConfiguration()
    @Published var enabledCoreAssets: Set<CoreAsset> = CoreAsset.defaultEnabled
    @Published var dashboardPresets: [DashboardPreset] = []
    @Published var activePresetId: UUID? = nil
    @Published var tickerPreferences: TickerPreferences = .default
    @Published var didJustSignOut = false

    /// Tracks in-flight refresh so rapid foreground/background cycling
    /// cancels the previous call instead of stacking concurrent fetches.
    private var refreshTask: Task<Void, Never>?

    // Navigation reset triggers - increment to pop to root
    @Published var homeNavigationReset = UUID()
    @Published var marketNavigationReset = UUID()
    @Published var portfolioNavigationReset = UUID()
    @Published var insightsNavigationReset = UUID()
    @Published var profileNavigationReset = UUID()

    // MARK: - Subscription gate
    //
    // Master switch for the paid relaunch. While false, every authenticated user
    // is treated as Pro (the current free-for-all behavior). At relaunch, once
    // gating, teasers, the paywall, and products are all in place, flip this to
    // true and `isPro` starts reflecting the real subscription.
    private let paidModeEnabled = true

    // Authoritative subscription state, backed by the Supabase `is_user_subscribed`
    // RPC, with RevenueCat's local entitlement as a fast positive signal. Kept
    // warm even while paidModeEnabled is false so the launch flip is instant.
    @Published private(set) var subscriptionActive = false

    #if DEBUG
    /// Debug-only preview switch. Flip to true in a debug build to see the free
    /// (locked) experience regardless of real subscription or paidModeEnabled, so
    /// the locked teasers can be eyeballed on the simulator. Never affects release.
    var debugForceFree = false
    #endif

    /// The app-wide access gate. Reflects the real subscription once paid mode is
    /// on; until then everyone with an account has full access.
    var isPro: Bool {
        #if DEBUG
        if debugForceFree { return false }
        #endif
        // Admins always have full access — they run the app and shouldn't have to
        // subscribe to see their own content. (debugForceFree above still wins so
        // the free experience can be previewed.)
        if currentUser?.isAdmin == true { return true }
        return paidModeEnabled ? subscriptionActive : true
    }

    /// Refresh the authoritative subscription state. Safe to call on launch,
    /// after sign-in, and on RevenueCat subscription-change events. On a transient
    /// error it keeps the prior value rather than locking the user out.
    @MainActor
    func refreshSubscriptionStatus() async {
        guard isAuthenticated, let userId = currentUser?.id else {
            subscriptionActive = false
            return
        }
        // Fast local signal first (an active Apple entitlement is definitive).
        if RevenueCatService.shared.isPro {
            subscriptionActive = true
            return
        }
        do {
            let subscribed: Bool = try await withAsyncTimeout(seconds: 10) {
                try await SupabaseManager.shared.database
                    .rpc("is_user_subscribed", params: ["check_user_id": userId.uuidString])
                    .execute()
                    .value
            }
            subscriptionActive = subscribed
        } catch {
            logError("is_user_subscribed check failed: \(error.localizedDescription)", category: .network)
            // Keep stale state on error — better than locking out a paying user
        }
    }

    // Deep link pending navigation (from notification tap or URL scheme)
    @Published var pendingBroadcastId: String?
    @Published var pendingSignalId: UUID?
    @Published var pendingQPSAsset: String?
    /// Ticker (e.g. "GOLD") whose positioning detail should open as a sheet —
    /// set by hedging-lesson deep-links so gold/silver/oil land on their own view.
    @Published var pendingMarketAssetDetail: String?
    /// Generic Home scroll target ("widget_<key>"), used by the Foundations
    /// trail deep-links to land the user on the widget a lesson references.
    @Published var pendingHomeScrollTarget: String?
    @Published var pendingDCAReminderId: String?
    /// Specific DCA reminder id to open once the DCA list is shown (set by a
    /// DCA-reminder push). Consumed and cleared by DCAListView, separately from
    /// the `pendingDCAReminderId` navigation trigger that Profile clears.
    @Published var pendingDCAReminderOpenId: String?
    /// Set by the Pilot's Checklist "notifications" step, Profile pushes the
    /// notification settings screen and clears it.
    @Published var pendingOpenNotificationSettings = false
    /// Set by the Pilot's Checklist "make the home screen yours" step, Home
    /// opens the Customize sheet (where you add assets and toggle widgets).
    @Published var pendingOpenCustomizeHome = false
    /// Set by a lesson's "see it in your app" tap. MainTabView performs the
    /// navigation once the reader cover has dismissed, so it runs from the tab
    /// container's own context instead of the (dismissing) full-screen cover.
    @Published var pendingLessonDeepLink: LessonDeepLink?
    /// Set when the admin taps a "new feature request" push, Profile navigates
    /// into the Feature Backlog and clears it.
    @Published var pendingOpenFeatureBacklog = false
    @Published var pendingModelPortfolioStrategy: String?
    @Published var pendingMarketDeckId: String?
    @Published var shouldExpandBriefing = false
    @Published var shouldRefreshBriefing = false
    @Published var pendingSentimentRegime = false
    /// Set when a rotation-signal push is tapped. Home opens the rotation detail
    /// (using the loaded rotation signal) and clears it.
    @Published var pendingShowRotation = false

    // Unread broadcast badge count for Insights tab
    @Published var insightsUnreadCount: Int = 0

    /// Set true for one run right after onboarding completes, so MainTabView can
    /// route a brand-new user straight into the Start Here trail (one time only).
    /// Transient — not persisted; existing users rely on the Home Start Here card.
    @Published var justOnboarded = false

    // Tab navigation
    @Published var selectedTab: AppTab = .home
    @Published var shouldShowPortfolioCreation = false
    /// Deep-link: when set, PortfolioView switches to this sub-tab on appear and clears it
    @Published var pendingPortfolioTab: PortfolioTab? = nil

    var colorScheme: ColorScheme? {
        switch darkModePreference {
        case .light: return .light
        case .dark: return .dark
        case .automatic: return nil
        }
    }

    init() {
        loadPersistedState()
        // Re-check the subscription gate whenever RevenueCat reports a change
        // (purchase, restore, login, logout). A no-op on behavior while paid mode
        // is off, but it keeps subscriptionActive current for the flip.
        NotificationCenter.default.addObserver(
            forName: Constants.Notifications.subscriptionStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.refreshSubscriptionStatus() }
        }
    }

    private func loadPersistedState() {
        isOnboarded = UserDefaults.standard.bool(forKey: Constants.UserDefaults.isOnboarded)

        if let darkModeValue = UserDefaults.standard.string(forKey: Constants.UserDefaults.darkModePreference),
           let preference = Constants.DarkModePreference(rawValue: darkModeValue) {
            darkModePreference = preference
        }

        // Load avatar color theme
        if let avatarColorValue = UserDefaults.standard.string(forKey: Constants.UserDefaults.avatarColorTheme),
           let theme = Constants.AvatarColorTheme(rawValue: avatarColorValue) {
            avatarColorTheme = theme
        }

        // Load chart color palette
        if let chartPaletteValue = UserDefaults.standard.string(forKey: Constants.UserDefaults.chartColorPalette),
           let palette = Constants.ChartColorPalette(rawValue: chartPaletteValue) {
            chartColorPalette = palette
        }

        // Load preferred currency
        if let currency = UserDefaults.standard.string(forKey: Constants.UserDefaults.preferredCurrency) {
            preferredCurrency = currency
        }

        // Load enabled core assets
        if let data = UserDefaults.standard.data(forKey: "enabledCoreAssets"),
           let assets = try? JSONDecoder().decode(Set<CoreAsset>.self, from: data) {
            enabledCoreAssets = assets.isEmpty ? CoreAsset.defaultEnabled : assets
        }

        // One-time introduction of SOL as a default across BOTH the Core price
        // widget (enabledCoreAssets) and the Crypto Risk Levels widget (the
        // separate `riskCoins` pref). Existing users' saved prefs predate SOL
        // being default-on; enable it once (flag-guarded), after which their
        // Customize choices stick. Mirrors the model-portfolio widget rollout.
        let solIntroFlag = "arkline_did_introduce_sol_default_v1"
        if !UserDefaults.standard.bool(forKey: solIntroFlag) {
            // Core price widget
            enabledCoreAssets.insert(.sol)
            if let data = try? JSONEncoder().encode(enabledCoreAssets) {
                UserDefaults.standard.set(data, forKey: "enabledCoreAssets")
            }
            // Crypto Risk Levels widget (separate pref store)
            var risk = UserDefaults.standard.stringArray(forKey: Constants.UserDefaults.riskCoins) ?? ["BTC", "ETH"]
            if !risk.contains("SOL") {
                risk.append("SOL")
                UserDefaults.standard.set(risk, forKey: Constants.UserDefaults.riskCoins)
            }
            UserDefaults.standard.set(true, forKey: solIntroFlag)
        }

        // Load market ticker preferences
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaults.tickerPreferences),
           let prefs = try? JSONDecoder().decode(TickerPreferences.self, from: data) {
            tickerPreferences = prefs
        }

        // Load widget configuration
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaults.widgetConfiguration),
           var config = try? JSONDecoder().decode(WidgetConfiguration.self, from: data) {
            migrateWidgetConfiguration(&config)

            // One-time introduction of the Model Portfolio widget as a default:
            // existing users' saved configs predate it being default-on. Enable it
            // once (flag-guarded), after which their Customize choice always sticks.
            let introFlag = "arkline_did_introduce_model_portfolio_widget"
            if !UserDefaults.standard.bool(forKey: introFlag) {
                config.setWidgetEnabled(.modelPortfolioUpdate, enabled: true)
                UserDefaults.standard.set(true, forKey: introFlag)
            }

            // One-time introduction of the Signal Changes (QPS) widget as a
            // default, same flag-guarded pattern: existing users get it enabled
            // once, after which their Customize choice sticks.
            let signalsIntroFlag = "arkline_did_introduce_signal_changes_widget"
            if !UserDefaults.standard.bool(forKey: signalsIntroFlag) {
                config.setWidgetEnabled(.qpsSignals, enabled: true)
                UserDefaults.standard.set(true, forKey: signalsIntroFlag)
            }

            // One-time introduction of the Stock Risk Levels (Mag 7) widget as a
            // default, same flag-guarded pattern.
            let stockRiskIntroFlag = "arkline_did_introduce_stock_risk_widget"
            if !UserDefaults.standard.bool(forKey: stockRiskIntroFlag) {
                config.setWidgetEnabled(.stockRiskLevel, enabled: true)
                UserDefaults.standard.set(true, forKey: stockRiskIntroFlag)
            }

            // One-time introduction of the Metals Risk Levels widget (gold/silver/
            // platinum/copper), placed right after Stock Risk Levels so the three
            // risk sections sit together.
            let metalRiskIntroFlag = "arkline_did_introduce_metal_risk_widget"
            if !UserDefaults.standard.bool(forKey: metalRiskIntroFlag) {
                config.setWidgetEnabled(.metalRiskLevel, enabled: true)
                config.widgetOrder.removeAll { $0 == .metalRiskLevel }
                if let stockIdx = config.widgetOrder.firstIndex(of: .stockRiskLevel) {
                    config.widgetOrder.insert(.metalRiskLevel, at: stockIdx + 1)
                } else {
                    config.widgetOrder.append(.metalRiskLevel)
                }
                UserDefaults.standard.set(true, forKey: metalRiskIntroFlag)
            }

            // One-time introduction of the Learn card (rotating Resources article)
            // at the tail of Home, same flag-guarded pattern.
            let learnIntroFlag = "arkline_did_introduce_learn_card_widget"
            if !UserDefaults.standard.bool(forKey: learnIntroFlag) {
                config.setWidgetEnabled(.learnCard, enabled: true)
                // The generic migration inserts new widgets right after Core; the
                // Learn card is meant to sit at the very bottom, so pin it to the tail.
                config.widgetOrder.removeAll { $0 == .learnCard }
                config.widgetOrder.append(.learnCard)
                UserDefaults.standard.set(true, forKey: learnIntroFlag)
            }

            // One-time introduction of the Support & Resistance widget, placed
            // directly under the Daily Briefing rather than mid-list where the
            // generic migration drops new widgets.
            let srIntroFlag = "arkline_did_introduce_support_resistance_widget"
            if !UserDefaults.standard.bool(forKey: srIntroFlag) {
                config.setWidgetEnabled(.supportResistance, enabled: true)
                config.widgetOrder.removeAll { $0 == .supportResistance }
                if let briefingIdx = config.widgetOrder.firstIndex(of: .aiMarketSummary) {
                    config.widgetOrder.insert(.supportResistance, at: briefingIdx + 1)
                } else {
                    config.widgetOrder.append(.supportResistance)
                }
                UserDefaults.standard.set(true, forKey: srIntroFlag)
            }

            widgetConfiguration = config
            // Save migrated config
            setWidgetConfiguration(config)
        } else if UserDefaults.standard.data(forKey: Constants.UserDefaults.currentUser) != nil {
            // One-time migration: existing user with no saved Home config. Preserve the
            // pre-rebalance layout (Fear & Greed + Macro Dashboard stay visible) and add
            // the Market Ticker. The leaner `defaultEnabled` applies to fresh installs only.
            let legacyConfig = WidgetConfiguration(
                enabledWidgets: Set([.marketTicker, .upcomingEvents, .modelPortfolioUpdate, .aiMarketSummary,
                                     .marketMovers, .fearGreedIndex, .macroDashboard, .marketDeck,
                                     .assetRiskLevel, .dailyNews]),
                widgetOrder: HomeWidgetType.defaultOrder,
                widgetSizes: HomeWidgetType.defaultSizes
            )
            setWidgetConfiguration(legacyConfig)
        }

        // Load dashboard presets
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaults.dashboardPresets),
           var presets = try? JSONDecoder().decode([DashboardPreset].self, from: data) {
            // Migrate preset configs (add new widget types)
            for i in presets.indices {
                migrateWidgetConfiguration(&presets[i].configuration)
            }
            dashboardPresets = presets
            persistPresets()
        }
        if let idString = UserDefaults.standard.string(forKey: Constants.UserDefaults.activePresetId),
           let id = UUID(uuidString: idString) {
            activePresetId = id
        }

        // Load market widget configuration
        if let data = UserDefaults.standard.data(forKey: Constants.UserDefaults.marketWidgetConfiguration),
           var config = try? JSONDecoder().decode(MarketWidgetConfiguration.self, from: data) {
            // Migration: Add any new widget types that aren't in the saved order
            let savedWidgetSet = Set(config.widgetOrder)
            for widgetType in MarketWidgetType.allCases {
                if !savedWidgetSet.contains(widgetType) {
                    config.widgetOrder.append(widgetType)
                    if MarketWidgetType.defaultEnabled.contains(widgetType) {
                        config.enabledWidgets.insert(widgetType)
                    }
                }
            }

            // One-time reorder of the Macro trio so existing users get
            // Cost of Living → Cycle Scorecard → Event Reactions (the generic
            // migration above appended the new ones to the tail). Clusters the
            // three at the position of the earliest of them, leaving everything
            // else in place.
            let macroOrderFlag = "arkline_did_reorder_macro_trio_v1"
            if !UserDefaults.standard.bool(forKey: macroOrderFlag) {
                let trio: [MarketWidgetType] = [.costOfLiving, .cycleScorecard, .eventReactions]
                let anchor = trio.compactMap { config.widgetOrder.firstIndex(of: $0) }.min()
                config.widgetOrder.removeAll { trio.contains($0) }
                let insertAt = min(anchor ?? 0, config.widgetOrder.count)
                config.widgetOrder.insert(contentsOf: trio, at: insertAt)
                UserDefaults.standard.set(true, forKey: macroOrderFlag)
            }

            // One-time placement of the new Metals Risk Levels macro widget right
            // after Event Reactions (the generic migration appends it to the tail).
            let metalMacroFlag = "arkline_did_place_metal_risk_macro_v1"
            if !UserDefaults.standard.bool(forKey: metalMacroFlag) {
                config.enabledWidgets.insert(.metalRiskLevels)
                config.widgetOrder.removeAll { $0 == .metalRiskLevels }
                if let anchor = config.widgetOrder.firstIndex(of: .eventReactions) {
                    config.widgetOrder.insert(.metalRiskLevels, at: anchor + 1)
                } else {
                    config.widgetOrder.append(.metalRiskLevels)
                }
                UserDefaults.standard.set(true, forKey: metalMacroFlag)
            }

            // One-time placement of the Zweig Breadth Thrust macro widget, right
            // after Cycle Scorecard (its home in the Macro zone).
            let zweigMacroFlag = "arkline_did_place_zweig_breadth_v1"
            if !UserDefaults.standard.bool(forKey: zweigMacroFlag) {
                config.enabledWidgets.insert(.zweigBreadth)
                config.widgetOrder.removeAll { $0 == .zweigBreadth }
                if let anchor = config.widgetOrder.firstIndex(of: .cycleScorecard) {
                    config.widgetOrder.insert(.zweigBreadth, at: anchor + 1)
                } else {
                    config.widgetOrder.append(.zweigBreadth)
                }
                UserDefaults.standard.set(true, forKey: zweigMacroFlag)
            }

            // One-time placement of the Equity Breadth macro widget, right after
            // the Zweig Breadth card (its home in the Macro zone).
            let equityBreadthFlag = "arkline_did_place_equity_breadth_v1"
            if !UserDefaults.standard.bool(forKey: equityBreadthFlag) {
                config.enabledWidgets.insert(.equityBreadth)
                config.widgetOrder.removeAll { $0 == .equityBreadth }
                if let anchor = config.widgetOrder.firstIndex(of: .zweigBreadth) {
                    config.widgetOrder.insert(.equityBreadth, at: anchor + 1)
                } else {
                    config.widgetOrder.append(.equityBreadth)
                }
                UserDefaults.standard.set(true, forKey: equityBreadthFlag)
            }

            // One-time move of Crypto Breadth (formerly "Market Breadth") into the
            // Macro zone, enabled and placed right after Equity Breadth so the two
            // breadth reads sit together.
            let cryptoBreadthFlag = "arkline_did_place_crypto_breadth_v1"
            if !UserDefaults.standard.bool(forKey: cryptoBreadthFlag) {
                config.enabledWidgets.insert(.marketBreadth)
                config.widgetOrder.removeAll { $0 == .marketBreadth }
                if let anchor = config.widgetOrder.firstIndex(of: .equityBreadth) {
                    config.widgetOrder.insert(.marketBreadth, at: anchor + 1)
                } else {
                    config.widgetOrder.append(.marketBreadth)
                }
                UserDefaults.standard.set(true, forKey: cryptoBreadthFlag)
            }

            marketWidgetConfiguration = config
            setMarketWidgetConfiguration(config)
        } else if UserDefaults.standard.data(forKey: Constants.UserDefaults.currentUser) != nil {
            // One-time migration: existing user from a build before Market customization
            // shipped (no saved config yet). Preserve the all-widgets layout they're used
            // to — the lean `defaultEnabled` set applies to fresh installs only.
            let legacyConfig = MarketWidgetConfiguration(
                enabledWidgets: Set(MarketWidgetType.allCases),
                widgetOrder: MarketWidgetType.defaultOrder
            )
            setMarketWidgetConfiguration(legacyConfig)
        }

        // Load current user
        if let userData = UserDefaults.standard.data(forKey: Constants.UserDefaults.currentUser),
           let user = try? JSONDecoder().decode(User.self, from: userData) {
            currentUser = user
            // Only auto-authenticate if the user didn't explicitly sign out
            if !UserDefaults.standard.bool(forKey: Constants.UserDefaults.didSignOut) {
                isAuthenticated = true
            }
        }
    }

    func setAuthenticated(_ authenticated: Bool, user: User? = nil) {
        isAuthenticated = authenticated

        if authenticated {
            // Clear the sign-out flag so next app launch auto-authenticates
            DispatchQueue.global(qos: .utility).async {
                UserDefaults.standard.set(false, forKey: Constants.UserDefaults.didSignOut)
            }
        }

        // Update user if provided; keep existing cached user otherwise (passcode re-login)
        if let user = user {
            currentUser = user
            // Persist user to UserDefaults (strip sensitive fields)
            var sanitized = user
            sanitized.passcodeHash = nil
            let key = Constants.UserDefaults.currentUser
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(sanitized) {
                    UserDefaults.standard.set(data, forKey: key)
                }
            }
        }

        // Link the user to RevenueCat so purchases attribute correctly via the
        // RevenueCat → Supabase webhook. Only after we have a Supabase user id.
        if authenticated, let userId = (user ?? currentUser)?.id {
            Task {
                await RevenueCatService.shared.logIn(userId: userId)
                // Restore the user's cloud-synced layout + settings (e.g. after a
                // fresh install / new sign-in) so it doesn't reset to defaults.
                await restorePreferencesFromCloud()
            }
        }
    }

    func setOnboarded(_ onboarded: Bool) {
        isOnboarded = onboarded
        UserDefaults.standard.set(onboarded, forKey: Constants.UserDefaults.isOnboarded)
    }

    func setDarkModePreference(_ preference: Constants.DarkModePreference) {
        darkModePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Constants.UserDefaults.darkModePreference)
    }

    func setTickerPreferences(_ prefs: TickerPreferences) {
        tickerPreferences = prefs
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: Constants.UserDefaults.tickerPreferences)
        }
    }

    func setAvatarColorTheme(_ theme: Constants.AvatarColorTheme) {
        avatarColorTheme = theme
        UserDefaults.standard.set(theme.rawValue, forKey: Constants.UserDefaults.avatarColorTheme)
    }

    func setChartColorPalette(_ palette: Constants.ChartColorPalette) {
        chartColorPalette = palette
        UserDefaults.standard.set(palette.rawValue, forKey: Constants.UserDefaults.chartColorPalette)
    }

    func setPreferredCurrency(_ currency: String) {
        preferredCurrency = currency
        UserDefaults.standard.set(currency, forKey: Constants.UserDefaults.preferredCurrency)
    }

    func setWidgetConfiguration(_ config: WidgetConfiguration) {
        // Always run forward-compat migration so new widget types (added in an app
        // update) get slotted into the saved order. This matters most for configs
        // arriving from synced Supabase preferences, which would otherwise override
        // local defaults and permanently hide any widget type they predate.
        var config = config
        migrateWidgetConfiguration(&config)
        widgetConfiguration = config
        let key = Constants.UserDefaults.widgetConfiguration
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
        syncActivePreset()
    }

    func toggleWidget(_ widget: HomeWidgetType) {
        widgetConfiguration.toggleWidget(widget)
        setWidgetConfiguration(widgetConfiguration)
    }

    func isWidgetEnabled(_ widget: HomeWidgetType) -> Bool {
        widgetConfiguration.isEnabled(widget)
    }

    func widgetSize(_ widget: HomeWidgetType) -> WidgetSize {
        // "Expanded" was retired — it rendered identically to Standard in almost
        // every widget. Normalize any legacy saved value so widgets and the size
        // picker only ever see Compact or Standard.
        let size = widgetConfiguration.sizeFor(widget)
        return size == .expanded ? .standard : size
    }

    func setWidgetSize(_ size: WidgetSize, for widget: HomeWidgetType) {
        widgetConfiguration.setSize(size, for: widget)
        setWidgetConfiguration(widgetConfiguration)
    }

    func updateWidgetOrder(_ newOrder: [HomeWidgetType]) {
        widgetConfiguration.widgetOrder = newOrder
        setWidgetConfiguration(widgetConfiguration)
    }

    // MARK: - Market Widget Configuration

    func setMarketWidgetConfiguration(_ config: MarketWidgetConfiguration) {
        // Forward-compat migration (mirrors the home-widget path above): add any new
        // market widget types to the saved order so synced preferences can't hide them.
        var config = config
        let savedWidgetSet = Set(config.widgetOrder)
        for widgetType in MarketWidgetType.allCases {
            if !savedWidgetSet.contains(widgetType) {
                config.widgetOrder.append(widgetType)
                if MarketWidgetType.defaultEnabled.contains(widgetType) {
                    config.enabledWidgets.insert(widgetType)
                }
            }
        }

        // One-time reposition: group the derivatives widgets (liquidation heatmap,
        // spot vs derivatives, derivatives positioning) right after Market Breadth,
        // instead of tacked onto the tail where the generic migration drops newly
        // added widgets. Done here (the single choke point for every config apply,
        // including synced preferences) and flag-guarded so it runs exactly once and
        // never fights a later manual reorder.
        let derivGroupFlag = "arkline_did_group_derivatives_widgets"
        if !UserDefaults.standard.bool(forKey: derivGroupFlag) {
            let group: [MarketWidgetType] = [.liquidationHeatmap, .spotDerivativesFlows, .derivativesPositioning]
            config.widgetOrder.removeAll { group.contains($0) }
            if let breadthIdx = config.widgetOrder.firstIndex(of: .marketBreadth) {
                config.widgetOrder.insert(contentsOf: group, at: breadthIdx + 1)
            } else {
                config.widgetOrder.append(contentsOf: group)
            }
            for w in group where MarketWidgetType.defaultEnabled.contains(w) {
                config.enabledWidgets.insert(w)
            }
            UserDefaults.standard.set(true, forKey: derivGroupFlag)
        }

        marketWidgetConfiguration = config
        let key = Constants.UserDefaults.marketWidgetConfiguration
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    func toggleMarketWidget(_ widget: MarketWidgetType) {
        marketWidgetConfiguration.toggleWidget(widget)
        setMarketWidgetConfiguration(marketWidgetConfiguration)
    }

    func isMarketWidgetEnabled(_ widget: MarketWidgetType) -> Bool {
        marketWidgetConfiguration.isEnabled(widget)
    }

    func updateMarketWidgetOrder(_ newOrder: [MarketWidgetType]) {
        marketWidgetConfiguration.widgetOrder = newOrder
        setMarketWidgetConfiguration(marketWidgetConfiguration)
    }

    func moveWidget(from source: IndexSet, to destination: Int) {
        var order = widgetConfiguration.widgetOrder
        order.move(fromOffsets: source, toOffset: destination)
        widgetConfiguration.widgetOrder = order
        setWidgetConfiguration(widgetConfiguration)
    }

    // MARK: - Core Assets

    func toggleCoreAsset(_ asset: CoreAsset) {
        if enabledCoreAssets.contains(asset) {
            // Don't allow disabling the last asset
            if enabledCoreAssets.count > 1 {
                enabledCoreAssets.remove(asset)
            }
        } else {
            enabledCoreAssets.insert(asset)
        }
        saveCoreAssets()
    }

    func setCoreAssets(_ assets: Set<CoreAsset>) {
        enabledCoreAssets = assets.isEmpty ? CoreAsset.defaultEnabled : assets
        saveCoreAssets()
    }

    func isCoreAssetEnabled(_ asset: CoreAsset) -> Bool {
        enabledCoreAssets.contains(asset)
    }

    // MARK: - Widget Configuration Migration

    /// Adds any new widget types to a saved configuration (forward-compatibility).
    private func migrateWidgetConfiguration(_ config: inout WidgetConfiguration) {
        let savedWidgetSet = Set(config.widgetOrder)
        for widgetType in HomeWidgetType.allCases {
            if !savedWidgetSet.contains(widgetType) {
                if let marketMoversIndex = config.widgetOrder.firstIndex(of: .marketMovers) {
                    config.widgetOrder.insert(widgetType, at: marketMoversIndex + 1)
                } else {
                    config.widgetOrder.insert(widgetType, at: min(4, config.widgetOrder.count))
                }
                if HomeWidgetType.defaultEnabled.contains(widgetType) {
                    config.enabledWidgets.insert(widgetType)
                }
            }
        }
        // Ensure upcomingEvents exists in the order array (it's in the default set for
        // new users, but we no longer force-enable or force-reorder it — the user's
        // Customize choices must stick across launches).
        if !config.widgetOrder.contains(.upcomingEvents) {
            config.widgetOrder.insert(.upcomingEvents, at: 0)
        }
    }

    // MARK: - Dashboard Presets

    func savePreset(name: String) {
        guard dashboardPresets.count < DashboardPreset.maxPresets else { return }
        let preset = DashboardPreset(
            name: name,
            configuration: widgetConfiguration,
            coreAssets: enabledCoreAssets
        )
        dashboardPresets.append(preset)
        activePresetId = preset.id
        persistPresets()
        persistActivePresetId()
    }

    func deletePreset(id: UUID) {
        dashboardPresets.removeAll { $0.id == id }
        if activePresetId == id {
            activePresetId = nil
            // Revert to system default
            setWidgetConfiguration(WidgetConfiguration())
            setCoreAssets(CoreAsset.defaultEnabled)
        }
        persistPresets()
        persistActivePresetId()
    }

    func renamePreset(id: UUID, newName: String) {
        guard let index = dashboardPresets.firstIndex(where: { $0.id == id }) else { return }
        dashboardPresets[index].name = newName
        persistPresets()
    }

    func switchToPreset(id: UUID?) {
        activePresetId = id
        if let id, let preset = dashboardPresets.first(where: { $0.id == id }) {
            widgetConfiguration = preset.configuration
            enabledCoreAssets = preset.coreAssets.isEmpty ? CoreAsset.defaultEnabled : preset.coreAssets
            // Persist both so they load correctly on next launch
            let widgetKey = Constants.UserDefaults.widgetConfiguration
            let widgetConfig = widgetConfiguration
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(widgetConfig) {
                    UserDefaults.standard.set(data, forKey: widgetKey)
                }
            }
            saveCoreAssets()
        } else {
            // System default
            setWidgetConfiguration(WidgetConfiguration())
            setCoreAssets(CoreAsset.defaultEnabled)
        }
        persistActivePresetId()
    }

    /// Syncs current widget/core-asset state back to the active preset.
    func syncActivePreset() {
        guard let activeId = activePresetId,
              let index = dashboardPresets.firstIndex(where: { $0.id == activeId }) else { return }
        dashboardPresets[index].configuration = widgetConfiguration
        dashboardPresets[index].coreAssets = enabledCoreAssets
        persistPresets()
    }

    private func persistPresets() {
        let snapshot = dashboardPresets
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: Constants.UserDefaults.dashboardPresets)
            }
        }
    }

    private func persistActivePresetId() {
        let idString = activePresetId?.uuidString
        DispatchQueue.global(qos: .utility).async {
            UserDefaults.standard.set(idString, forKey: Constants.UserDefaults.activePresetId)
        }
    }

    private func saveCoreAssets() {
        let snapshot = enabledCoreAssets
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: "enabledCoreAssets")
            }
        }
        syncActivePreset()
    }

    func signOut() {
        isAuthenticated = false
        didJustSignOut = true
        // Mark as signed out so loadPersistedState won't auto-authenticate on next launch
        UserDefaults.standard.set(true, forKey: Constants.UserDefaults.didSignOut)
        // Keep currentUser and its UserDefaults cache — the login screen hides the UI,
        // and passcode re-login needs the cached user to restore the correct profile.
        PasscodeManager.shared.clearLockout()

        // Clear Supabase auth session
        Task {
            try? await SupabaseManager.shared.client.auth.signOut()
            // Sign out from RevenueCat so the next user on this device doesn't
            // inherit the previous user's purchase history / entitlements.
            await RevenueCatService.shared.logOut()
        }

        // Clear in-memory and on-disk caches
        APICache.shared.clearAll()
        URLCache.shared.removeAllCachedResponses()
    }

    // MARK: - Profile Refresh

    /// Cancels any in-flight refresh and starts a new one.
    /// Use this from scenePhase handlers to prevent task stacking.
    func refreshUserProfileCancellable() {
        refreshTask?.cancel()
        refreshTask = Task {
            await refreshUserProfile()
        }
    }

    func refreshUserProfile() async {
        guard SupabaseManager.shared.isConfigured else { return }

        // Determine the user ID. The live Supabase session is the source of truth:
        // RLS and every authenticated read are gated on its JWT, so the profile we
        // display must match it. Prefer the session id; fall back to the cached
        // user's id only when the session hasn't restored yet (cold-launch race).
        let sessionUserId = SupabaseAuthManager.shared.currentUserId
        let userId: UUID
        if let sessionUserId {
            userId = sessionUserId
        } else if let existingId = currentUser?.id {
            userId = existingId
        } else {
            return
        }

        // If the cached identity disagrees with the live session, the cache is stale
        // (e.g. left over from signing into another account while testing). Clear it
        // so we rebuild the profile from the account we're actually authenticated as,
        // instead of merging another user's fields — this keeps the displayed identity
        // and the data queries (which also use the live session id) in lockstep.
        let identityMismatch = sessionUserId != nil && currentUser?.id != nil && sessionUserId != currentUser?.id
        if identityMismatch {
            logWarning("Profile refresh: cached identity \(currentUser?.id.uuidString ?? "nil") != live session \(sessionUserId?.uuidString ?? "nil"); dropping stale cache", category: .auth)
            UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.currentUser)
        }

        do {
            guard let profile = try await withTimeout(seconds: 10, operation: {
                try await SupabaseDatabase.shared.getProfile(userId: userId)
            }) else { return }

            // Exit early if this refresh was superseded by a newer one
            guard !Task.isCancelled else { return }

            // Build user from the existing cached user only when it's the SAME
            // account as the live session; otherwise start fresh from the DB profile
            // so no stale fields carry over from a previously-cached account.
            let base: User? = (currentUser?.id == userId) ? currentUser : nil
            var updatedUser = base ?? User(
                id: userId,
                username: profile.username ?? "user",
                email: profile.email ?? ""
            )
            if let role = profile.role {
                updatedUser.role = UserRole(rawValue: role) ?? updatedUser.role
            }
            if let subStatus = profile.subscriptionStatus {
                updatedUser.subscriptionStatus = SubscriptionStatus(rawValue: subStatus) ?? updatedUser.subscriptionStatus
            }
            updatedUser.trialEnd = profile.trialEnd
            updatedUser.currentPeriodEnd = profile.currentPeriodEnd
            updatedUser.isFoundingMember = profile.isFoundingMember ?? false
            if let fullName = profile.fullName {
                updatedUser.fullName = fullName
            }
            if let username = profile.username {
                updatedUser.username = username
            }
            if let avatarUrl = profile.avatarUrl {
                updatedUser.avatarUrl = avatarUrl
            }

            self.currentUser = updatedUser
            var sanitized = updatedUser
            sanitized.passcodeHash = nil
            let userKey = Constants.UserDefaults.currentUser
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(sanitized) {
                    UserDefaults.standard.set(data, forKey: userKey)
                }
            }
        } catch {
            logError("Failed to refresh profile: \(error.localizedDescription)", category: .auth)
        }
    }
}

// MARK: - App Delegate

#if canImport(UIKit)
class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    /// Controls which orientations are currently allowed. Default is portrait only.
    /// Set to `.allButUpsideDown` temporarily when a fullscreen chart is shown.
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        return AppDelegate.orientationLock
    }

    // MARK: - Push Notification Registration

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        BroadcastNotificationService.shared.handleDeviceToken(deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        BroadcastNotificationService.shared.handleDeviceTokenError(error)
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Handle notification when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show notification even when app is in foreground
        completionHandler([.banner, .badge, .sound])

        // Tell the Insights feed to refresh if a broadcast arrived while viewing the app
        let userInfo = notification.request.content.userInfo
        if let type = userInfo["type"] as? String, type == "broadcast" {
            NotificationCenter.default.post(name: Notification.Name("BroadcastReceived"), object: nil)
        }
    }

    /// Handle notification tap
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Is the app already running in the foreground? If so, the tap is handled
        // live by the ContentView subscribers below and the cold-start fallback
        // isn't needed — clearing it prevents a stale replay on a later launch.
        let appIsActive = UIApplication.shared.applicationState == .active

        // handleNotificationResponse also stores the result as the cold-start
        // fallback (pendingNotificationResult), consumed by the launch replay.
        if let result = BroadcastNotificationService.shared.handleNotificationResponse(response) {
            NotificationCenter.default.post(
                name: BroadcastNotificationService.tapNotificationName(for: result.type),
                object: nil,
                userInfo: ["type": result.type, "id": result.id]
            )
            if appIsActive {
                BroadcastNotificationService.shared.pendingNotificationResult = nil
                BroadcastNotificationService.shared.pendingNotificationTime = nil
            }
        }

        // Clear badge
        BroadcastNotificationService.shared.clearBadge()

        completionHandler()
    }
}
#else
class AppDelegate: NSObject {
    // macOS stub
}
#endif
