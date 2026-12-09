import SwiftUI

// MARK: - US Market Holidays

enum USMarketHolidayStatus {
    case none        // normal trading day
    case fullClose   // market closed all day
    case earlyClose  // 1:00 PM ET early close
}

/// NYSE/Nasdaq holiday calendar, computed per-year (no hardcoded dates to go
/// stale). Full closures + the early-close days (day after Thanksgiving,
/// Christmas Eve, July 3 when they're weekdays).
enum USMarketHolidays {
    static func status(for date: Date, calendar: Calendar) -> USMarketHolidayStatus {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = comps.year, let m = comps.month, let d = comps.day else { return .none }
        let today = (m, d)
        if fullCloseDays(year: y, calendar: calendar).contains(where: { $0 == today }) {
            return .fullClose
        }
        if earlyCloseDays(year: y, calendar: calendar).contains(where: { $0 == today }) {
            return .earlyClose
        }
        return .none
    }

    private static func fullCloseDays(year: Int, calendar: Calendar) -> [(Int, Int)] {
        var days: [(Int, Int)] = []
        // Fixed-date holidays, shifted to the observed weekday
        days.append(observed(month: 1, day: 1, year: year, calendar: calendar))    // New Year's Day
        days.append(observed(month: 6, day: 19, year: year, calendar: calendar))   // Juneteenth
        days.append(observed(month: 7, day: 4, year: year, calendar: calendar))    // Independence Day
        days.append(observed(month: 12, day: 25, year: year, calendar: calendar))  // Christmas Day
        // Floating holidays
        if let d = nthWeekday(3, weekday: 2, month: 1, year: year, calendar: calendar) { days.append((1, d)) }   // MLK — 3rd Mon Jan
        if let d = nthWeekday(3, weekday: 2, month: 2, year: year, calendar: calendar) { days.append((2, d)) }   // Presidents — 3rd Mon Feb
        if let d = lastWeekday(weekday: 2, month: 5, year: year, calendar: calendar) { days.append((5, d)) }     // Memorial — last Mon May
        if let d = nthWeekday(1, weekday: 2, month: 9, year: year, calendar: calendar) { days.append((9, d)) }   // Labor — 1st Mon Sep
        if let d = nthWeekday(4, weekday: 5, month: 11, year: year, calendar: calendar) { days.append((11, d)) } // Thanksgiving — 4th Thu Nov
        if let gf = goodFriday(year: year) { days.append(gf) }                                                   // Good Friday
        return days
    }

    private static func earlyCloseDays(year: Int, calendar: Calendar) -> [(Int, Int)] {
        var days: [(Int, Int)] = []
        // Day after Thanksgiving (Black Friday)
        if let thu = nthWeekday(4, weekday: 5, month: 11, year: year, calendar: calendar) {
            days.append((11, thu + 1))
        }
        // Christmas Eve — early close when Dec 24 is a weekday
        if let wd = weekday(month: 12, day: 24, year: year, calendar: calendar), wd != 1, wd != 7 {
            days.append((12, 24))
        }
        // July 3 — early close when it's a weekday
        if let wd = weekday(month: 7, day: 3, year: year, calendar: calendar), wd != 1, wd != 7 {
            days.append((7, 3))
        }
        return days
    }

    // MARK: - Date helpers

    /// nth occurrence (1-based) of `weekday` (1=Sun…7=Sat) in a month → day of month.
    private static func nthWeekday(_ n: Int, weekday: Int, month: Int, year: Int, calendar: Calendar) -> Int? {
        var dc = DateComponents(); dc.year = year; dc.month = month; dc.day = 1
        guard let first = calendar.date(from: dc) else { return nil }
        let firstWeekday = calendar.component(.weekday, from: first)
        var day = 1 + ((weekday - firstWeekday + 7) % 7)
        day += (n - 1) * 7
        return day
    }

    /// Last occurrence of `weekday` in a month → day of month.
    private static func lastWeekday(weekday: Int, month: Int, year: Int, calendar: Calendar) -> Int? {
        var dc = DateComponents(); dc.year = year; dc.month = month; dc.day = 1
        guard let firstOfMonth = calendar.date(from: dc),
              let range = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return nil }
        let lastDay = range.count
        var dc2 = DateComponents(); dc2.year = year; dc2.month = month; dc2.day = lastDay
        guard let lastDate = calendar.date(from: dc2) else { return nil }
        let lastWd = calendar.component(.weekday, from: lastDate)
        return lastDay - ((lastWd - weekday + 7) % 7)
    }

    private static func weekday(month: Int, day: Int, year: Int, calendar: Calendar) -> Int? {
        var dc = DateComponents(); dc.year = year; dc.month = month; dc.day = day
        guard let date = calendar.date(from: dc) else { return nil }
        return calendar.component(.weekday, from: date)
    }

    /// Observed date for a fixed holiday. Sunday → observed Monday. (Saturday is
    /// intentionally not shifted: the exchange generally stays open the prior
    /// Friday, so we don't want to mark a real trading day as closed.)
    private static func observed(month: Int, day: Int, year: Int, calendar: Calendar) -> (Int, Int) {
        var dc = DateComponents(); dc.year = year; dc.month = month; dc.day = day
        guard let date = calendar.date(from: dc) else { return (month, day) }
        let wd = calendar.component(.weekday, from: date)
        if wd == 1, let next = calendar.date(byAdding: .day, value: 1, to: date) {
            let c = calendar.dateComponents([.month, .day], from: next)
            return (c.month ?? month, c.day ?? day)
        }
        return (month, day)
    }

    /// Good Friday (Easter − 2 days) as (month, day), via the Anonymous Gregorian algorithm.
    private static func goodFriday(year: Int) -> (Int, Int)? {
        let a = year % 19
        let b = year / 100
        let c = year % 100
        let d = b / 4
        let e = b % 4
        let f = (b + 8) / 25
        let g = (b - f + 1) / 3
        let h = (19 * a + b - d - g + 15) % 30
        let i = c / 4
        let k = c % 4
        let l = (32 + 2 * e + 2 * i - h - k) % 7
        let mm = (a + 11 * h + 22 * l) / 451
        let month = (h + l - 7 * mm + 114) / 31
        let day = ((h + l - 7 * mm + 114) % 31) + 1
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        var dc = DateComponents(); dc.year = year; dc.month = month; dc.day = day
        guard let easter = cal.date(from: dc),
              let gf = cal.date(byAdding: .day, value: -2, to: easter) else { return nil }
        let c2 = cal.dateComponents([.month, .day], from: gf)
        guard let gm = c2.month, let gd = c2.day else { return nil }
        return (gm, gd)
    }
}

// MARK: - US Market Session

/// Determines the current US equity market session based on Eastern Time.
///
/// Schedule (all times Eastern):
/// - **Pre-Market**: Mon–Fri 4:00 AM – 9:30 AM
/// - **Regular Session**: Mon–Fri 9:30 AM – 4:00 PM
/// - **After Hours**: Mon–Fri 4:00 PM – 8:00 PM
/// - **Overnight**: Sun 6:00 PM – Mon 4:00 AM, Mon–Thu 8:00 PM – next day 4:00 AM
/// - **Weekend**: Fri 8:00 PM – Sun 6:00 PM (futures halted)
enum USMarketSession: String {
    case preMarket = "Pre-Market"
    case regularSession = "Market Open"
    case afterHours = "After Hours"
    case overnight = "Overnight"
    case weekend = "Weekend"
    case holiday = "Market Holiday"

    static var current: USMarketSession {
        let eastern = TimeZone(identifier: "America/New_York") ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = eastern

        let now = Date()
        let weekday = calendar.component(.weekday, from: now) // 1=Sun, 7=Sat
        let hour = calendar.component(.hour, from: now)
        let minute = calendar.component(.minute, from: now)
        let totalMinutes = hour * 60 + minute

        // Full-closure holiday (e.g. Thanksgiving) — the cash equity market is
        // shut all day, regardless of the weekday/time-of-day window below.
        let holiday = USMarketHolidays.status(for: now, calendar: calendar)
        if holiday == .fullClose {
            return .holiday
        }
        let earlyClose = (holiday == .earlyClose)

        switch weekday {
        case 7: // Saturday — all day closed
            return .weekend

        case 1: // Sunday
            // Futures resume at 6:00 PM ET Sunday
            if totalMinutes >= 1080 { // 6:00 PM+
                return .overnight
            }
            return .weekend

        case 2: // Monday
            if totalMinutes < 240 { // Before 4:00 AM — overnight from Sunday open
                return .overnight
            }
            return weekdaySession(totalMinutes, earlyClose: earlyClose)

        case 6: // Friday
            let session = weekdaySession(totalMinutes, earlyClose: earlyClose)
            // After 8:00 PM Friday → weekend (futures halt at ~5 PM but extended runs to 8 PM)
            if totalMinutes >= 1200 {
                return .weekend
            }
            return session

        default: // Tue–Thu (weekdays 3, 4, 5)
            if totalMinutes < 240 { // Before 4:00 AM — overnight from previous evening
                return .overnight
            }
            return weekdaySession(totalMinutes, earlyClose: earlyClose)
        }
    }

    /// True when today is an early-close trading day (1:00 PM ET close), e.g. the
    /// day after Thanksgiving, Christmas Eve, or July 3.
    static var isEarlyCloseToday: Bool {
        let eastern = TimeZone(identifier: "America/New_York") ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = eastern
        return USMarketHolidays.status(for: Date(), calendar: calendar) == .earlyClose
    }

    /// Standard weekday session windows (Mon–Fri, 4 AM onward). On early-close
    /// days the regular session ends at 1:00 PM ET instead of 4:00 PM.
    private static func weekdaySession(_ totalMinutes: Int, earlyClose: Bool) -> USMarketSession {
        let close = earlyClose ? 780 : 960  // 1:00 PM vs 4:00 PM ET
        // Pre-market: 4:00 AM – 9:30 AM ET
        if totalMinutes >= 240 && totalMinutes < 570 { return .preMarket }
        // Regular session: 9:30 AM – close
        if totalMinutes >= 570 && totalMinutes < close { return .regularSession }
        // After hours: close – 8:00 PM ET
        if totalMinutes >= close && totalMinutes < 1200 { return .afterHours }
        // 8:00 PM+ → overnight (futures still trading)
        if totalMinutes >= 1200 { return .overnight }
        // Before 4:00 AM (shouldn't reach here from weekdaySession, but safety)
        return .overnight
    }

    var icon: String {
        switch self {
        case .preMarket: return "sunrise.fill"
        case .regularSession: return "chart.line.uptrend.xyaxis"
        case .afterHours: return "sunset.fill"
        case .overnight: return "moon.stars.fill"
        case .weekend: return "moon.zzz.fill"
        case .holiday: return "calendar.badge.exclamationmark"
        }
    }

    var color: Color {
        switch self {
        case .preMarket: return Color(hex: "F59E0B")   // amber
        case .regularSession: return Color(hex: "22C55E")   // green
        case .afterHours: return Color(hex: "8B5CF6")   // purple
        case .overnight: return Color(hex: "6366F1")     // indigo
        case .weekend: return Color(hex: "64748B")       // slate
        case .holiday: return Color(hex: "64748B")       // slate
        }
    }

    /// Whether futures are actively trading right now
    var futuresActive: Bool {
        switch self {
        case .preMarket, .regularSession, .afterHours, .overnight: return true
        case .weekend, .holiday: return false
        }
    }

    // MARK: - Local Time Helpers

    /// The next session transition time, converted to the user's local timezone.
    /// e.g. "Opens 6:30 AM" for a Pacific time user during pre-market.
    var localTimeSubtitle: String {
        switch self {
        case .preMarket:
            return Self.isEarlyCloseToday
                ? "Opens \(formatET(hour: 9, minute: 30)) · closes early"
                : "Opens \(formatET(hour: 9, minute: 30))"
        case .regularSession:
            return Self.isEarlyCloseToday
                ? "Early close \(formatET(hour: 13, minute: 0))"
                : "Regular close \(formatET(hour: 16, minute: 0))"
        case .afterHours:
            return "Extended until \(formatET(hour: 20, minute: 0))"
        case .overnight:
            return "Pre-market \(formatET(hour: 4, minute: 0))"
        case .weekend:
            return "Futures resume \(formatWeekendResume())"
        case .holiday:
            return "U.S. market holiday"
        }
    }

    /// Formats an Eastern Time hour:minute into the user's local timezone as "h:mm a"
    private func formatET(hour: Int, minute: Int) -> String {
        let eastern = TimeZone(identifier: "America/New_York") ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = eastern

        // Build a date for today at the given ET hour
        var components = calendar.dateComponents([.year, .month, .day], from: Date())
        components.hour = hour
        components.minute = minute
        components.second = 0

        guard let etDate = calendar.date(from: components) else { return "" }

        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        formatter.timeZone = TimeZone.current
        formatter.amSymbol = "AM"
        formatter.pmSymbol = "PM"
        return formatter.string(from: etDate)
    }

    /// For weekends, shows "Sun 3:00 PM" (or whatever 6 PM ET Sunday is locally)
    private func formatWeekendResume() -> String {
        let eastern = TimeZone(identifier: "America/New_York") ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = eastern

        // Find next Sunday
        let now = Date()
        var components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear, .weekday], from: now)
        components.weekday = 1 // Sunday
        components.hour = 18   // 6 PM ET
        components.minute = 0
        components.second = 0

        guard var sundayET = calendar.date(from: components) else { return "Sunday" }
        // If we're already past Sunday 6 PM, advance a week
        if sundayET <= now {
            sundayET = calendar.date(byAdding: .weekOfYear, value: 1, to: sundayET) ?? sundayET
        }

        let formatter = DateFormatter()
        formatter.timeZone = TimeZone.current
        formatter.amSymbol = "AM"
        formatter.pmSymbol = "PM"

        // If it's today (Sunday before 6 PM ET), just show the time
        let localCalendar = Calendar.current
        if localCalendar.isDateInToday(sundayET) {
            formatter.dateFormat = "h:mm a"
            return "at \(formatter.string(from: sundayET))"
        }

        // Otherwise show day + time
        formatter.dateFormat = "EEE h:mm a"
        return formatter.string(from: sundayET)
    }
}

// MARK: - US Futures Section

struct USFuturesSection: View {
    var refreshId: UUID = UUID()
    @Environment(\.colorScheme) var colorScheme
    @State private var futures: [USFuturesQuote] = []
    @State private var isLoading = true
    @State private var loadFailed = false
    @State private var session = USMarketSession.current
    @State private var sessionTimer: Timer?

    /// Cache last successful fetch so refreshes never show empty shimmers.
    /// `cachedAt` + TTL also skips the network entirely on quick remounts
    /// (the Market zone filter re-creates this view on every chip switch).
    private static var cachedFutures: [USFuturesQuote] = []
    private static var cachedAt: Date?
    private static let cacheTTL: TimeInterval = 60

    private var textPrimary: Color { AppColors.textPrimary(colorScheme) }
    private let yahoo = YahooFinanceService.shared

    /// Overall market bias based on majority of futures direction
    private var marketBias: (label: String, color: Color)? {
        guard !futures.isEmpty else { return nil }
        // If all futures are flat (0.00%), don't show a bias
        if futures.allSatisfy(\.isFlat) { return nil }
        let positiveCount = futures.filter(\.isPositive).count
        let negativeCount = futures.filter { !$0.isPositive && !$0.isFlat }.count
        if positiveCount == futures.count {
            return ("bullish", AppColors.success)
        } else if negativeCount == futures.count {
            return ("bearish", AppColors.error)
        }
        return ("mixed", AppColors.warning)
    }

    /// Context-aware bias text that changes with the session
    private var biasText: String? {
        guard let bias = marketBias else { return nil }
        switch session {
        case .preMarket:
            return "Futures indicate a \(bias.label) open"
        case .regularSession:
            return "Markets trading \(bias.label) today"
        case .afterHours:
            return "After-hours trading is \(bias.label)"
        case .overnight:
            return "Overnight futures are \(bias.label)"
        case .weekend:
            return "Futures closed \(bias.label) on Friday"
        case .holiday:
            return "Cash market closed — futures trading \(bias.label)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Section Header
            HStack {
                Text("US Futures")
                    .font(.headline)
                    .foregroundColor(textPrimary)

                Spacer()

                // Session status — a quiet dot + label, no filled pill.
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(session.color)
                            .frame(width: 6, height: 6)
                        Text(session.rawValue.uppercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundColor(textPrimary)
                    }
                    Text(session.localTimeSubtitle)
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textSecondary)
                }
            }

            if isLoading && futures.isEmpty {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 12)
                        .fill(colorScheme == .dark ? Color(hex: "1F1F1F") : Color(hex: "E8E8ED"))
                        .frame(height: 64)
                        .shimmer(isLoading: true)
                }
            } else if futures.isEmpty {
                Text("Unable to load futures data")
                    .font(.caption)
                    .foregroundColor(AppColors.textSecondary)
            } else {
                // Bias summary line — muted, understated
                if let text = biasText, let bias = marketBias {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(bias.color)
                            .frame(width: 6, height: 6)
                        Text(text)
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.textSecondary)
                        Spacer()
                    }
                }

                // One clean card, rows separated by hairlines
                VStack(spacing: 0) {
                    ForEach(Array(futures.enumerated()), id: \.element.id) { index, quote in
                        FuturesQuoteRow(quote: quote)
                        if index < futures.count - 1 {
                            Rectangle()
                                .fill(textPrimary.opacity(0.06))
                                .frame(height: 0.5)
                                .padding(.leading, 16)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(colorScheme == .dark ? Color(hex: "1F1F1F") : Color.white)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(textPrimary.opacity(0.06), lineWidth: 1)
                )
            }
        }
        .task(id: refreshId) {
            await loadFutures()
        }
        .onAppear {
            startSessionTimer()
        }
        .onDisappear {
            sessionTimer?.invalidate()
            sessionTimer = nil
        }
    }

    /// Updates the session badge every 30 seconds so transitions are reflected live
    private func startSessionTimer() {
        session = USMarketSession.current
        sessionTimer?.invalidate()
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            let newSession = USMarketSession.current
            if newSession != session {
                withAnimation(.easeInOut(duration: 0.3)) {
                    session = newSession
                }
            }
        }
    }

    private func loadFutures() async {
        session = USMarketSession.current

        // Show cached data immediately while refreshing
        if futures.isEmpty && !Self.cachedFutures.isEmpty {
            futures = Self.cachedFutures
            isLoading = false
        }

        // Fresh-enough cache: skip the network entirely (zone-switch remounts)
        if let cachedAt = Self.cachedAt,
           !Self.cachedFutures.isEmpty,
           Date().timeIntervalSince(cachedAt) < Self.cacheTTL {
            return
        }

        // Try Yahoo and FMP concurrently
        async let yahooTask: [USFuturesQuote] = {
            do {
                return try await withTimeout(seconds: 5) { [yahoo] in
                    try await yahoo.fetchFutures()
                }
            } catch {
                logWarning("USFuturesSection Yahoo failed: \(error.localizedDescription)", category: .network)
                return []
            }
        }()

        async let fmpTask: [USFuturesQuote] = {
            do {
                return try await fetchFuturesFromFMP()
            } catch {
                logWarning("USFuturesSection FMP failed: \(error.localizedDescription)", category: .network)
                return []
            }
        }()

        let (yahooResult, fmpResult) = await (yahooTask, fmpTask)

        // Prefer Yahoo (actual futures), fall back to FMP (indices), then the
        // server cache (reliable, edge-written), then whatever was cached.
        if !yahooResult.isEmpty {
            futures = yahooResult
            Self.cachedFutures = yahooResult
            Self.cachedAt = Date()
        } else if !fmpResult.isEmpty {
            futures = fmpResult
            Self.cachedFutures = fmpResult
            Self.cachedAt = Date()
        } else if let serverResult = await fetchFuturesFromServerCache(), !serverResult.isEmpty {
            futures = serverResult
            Self.cachedFutures = serverResult
            Self.cachedAt = Date()
        }
        // If everything failed and no cache, futures stays empty → shows error message
        loadFailed = futures.isEmpty
        isLoading = false
    }

    private func fetchFuturesFromFMP() async throws -> [USFuturesQuote] {
        let symbols = ["^GSPC", "^DJI", "^IXIC"] // S&P 500, Dow, Nasdaq indices
        let names = ["S&P 500", "Dow", "NASDAQ"]
        let fmp = FMPService.shared

        var results: [USFuturesQuote] = []
        for (i, symbol) in symbols.enumerated() {
            do {
                let quote = try await fmp.fetchStockQuote(symbol: symbol)
                results.append(USFuturesQuote(
                    symbol: symbol,
                    name: names[i],
                    shortName: names[i],
                    price: quote.price,
                    previousClose: quote.price - quote.change,
                    change: quote.change,
                    changePercent: quote.changePercentage
                ))
            } catch {
                // Skip failed individual quotes
            }
        }
        return results
    }

    /// Last-resort source: the `us_futures` blob the `refresh-market-extras`
    /// edge cron writes to `market_data_cache` every 2 minutes (FMP-sourced,
    /// server-side, reliable). The live Yahoo/FMP calls above are flaky on
    /// device, Yahoo rate-limits and FMP index quotes can 403, which left the
    /// widget blank even though the server had fresh data the whole time.
    /// The `data` column is jsonb, so we decode the array directly (not as a
    /// stringified blob like the app-written cache keys).
    private func fetchFuturesFromServerCache() async -> [USFuturesQuote]? {
        guard SupabaseManager.shared.isConfigured else { return nil }
        do {
            let rows: [USFuturesCacheRow] = try await SupabaseManager.shared.database
                .from(SupabaseTable.marketDataCache.rawValue)
                .select("data")
                .eq("key", value: "us_futures")
                .limit(1)
                .execute()
                .value
            guard let items = rows.first?.data, !items.isEmpty else { return nil }
            return items.map { item in
                USFuturesQuote(
                    symbol: item.symbol,
                    name: item.name,
                    shortName: item.name,
                    price: item.price,
                    previousClose: item.price - item.change,
                    change: item.change,
                    changePercent: item.changePercent
                )
            }
        } catch {
            logWarning("USFuturesSection server-cache fallback failed: \(error.localizedDescription)", category: .network)
            return nil
        }
    }
}

// MARK: - US Futures Server Cache DTOs

/// Shape of the `us_futures` array stored in `market_data_cache.data` (jsonb)
/// by the refresh-market-extras edge function.
private struct USFuturesCacheItem: Decodable {
    let symbol: String
    let name: String
    let price: Double
    let change: Double
    let changePercent: Double
    enum CodingKeys: String, CodingKey {
        case symbol, name, price, change
        case changePercent = "change_percent"
    }
}

private struct USFuturesCacheRow: Decodable {
    let data: [USFuturesCacheItem]
}

// MARK: - Futures Quote Row

private struct FuturesQuoteRow: View {
    let quote: USFuturesQuote
    @Environment(\.colorScheme) var colorScheme

    private var changeColor: Color {
        quote.isFlat ? AppColors.textSecondary : (quote.isPositive ? AppColors.success : AppColors.error)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Name + price (no ticker badge)
            VStack(alignment: .leading, spacing: 2) {
                Text(quote.shortName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary(colorScheme))
                Text(formatPrice(quote.price))
                    .font(.system(size: 12, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(AppColors.textSecondary)
            }

            Spacer()

            // Change — the only live color on the row
            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%+.2f%%", quote.changePercent))
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(changeColor)
                Text(formatChange(quote.change))
                    .font(.system(size: 11, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(changeColor.opacity(0.8))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func formatPrice(_ price: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: price)) ?? String(format: "%.2f", price)
    }

    private func formatChange(_ change: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.positivePrefix = "+"
        return formatter.string(from: NSNumber(value: change)) ?? String(format: "%+.2f", change)
    }
}
