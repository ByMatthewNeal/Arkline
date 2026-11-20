import SwiftUI

// MARK: - Color ramp (two-tone: blue below price, warm above)
private let heatBG = (14.0, 14.0, 18.0)
private let heatBelow: [(Double, Double, Double)] = [heatBG, (22, 34, 78), (51, 105, 255), (127, 176, 255)]
private let heatAbove: [(Double, Double, Double)] = [heatBG, (90, 30, 42), (224, 83, 58), (255, 200, 97)]

private func lerp(_ a: Double, _ b: Double, _ f: Double) -> Double { a + (b - a) * f }
private func rampColor(_ stops: [(Double, Double, Double)], _ t: Double) -> Color {
    let x = max(0, min(1, t)) * Double(stops.count - 1)
    let i = min(stops.count - 2, Int(x))
    let f = x - Double(i)
    let r = lerp(stops[i].0, stops[i + 1].0, f)
    let g = lerp(stops[i].1, stops[i + 1].1, f)
    let b = lerp(stops[i].2, stops[i + 1].2, f)
    return Color(red: r / 255, green: g / 255, blue: b / 255)
}

private func fmtK(_ v: Double) -> String {
    v >= 1000 ? String(format: "$%.1fk", v / 1000) : String(format: "$%.0f", v)
}

// MARK: - Heatmap Canvas
struct LiquidationHeatmapCanvas: View {
    let data: LiquidationHeatmapData
    var showAxes: Bool = true
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { ctx, size in
            let padL: CGFloat = showAxes ? 46 : 0
            let padB: CGFloat = 0
            let plotW = size.width - padL
            let plotH = size.height - padB
            let grid = data.grid
            let B = grid.count
            let D = grid.first?.count ?? 0
            guard B > 0, D > 0, plotW > 0, plotH > 0 else { return }
            let pmin = data.priceMin, pmax = data.priceMax, cur = data.currentPrice
            guard pmax > pmin else { return }

            // contrast: gamma + clip near 96th percentile
            var vals: [Double] = []
            for row in grid { for v in row where v > 0 { vals.append(pow(Double(v) / 1000, 0.6)) } }
            vals.sort()
            let vmax = vals.isEmpty ? 1 : vals[min(vals.count - 1, Int(Double(vals.count) * 0.96))]
            let safeVmax = vmax > 0 ? vmax : 1

            // Snap every cell edge to a whole device pixel so neighbouring bands
            // don't bleed into each other through sub-pixel anti-aliasing. Cells
            // share exact integer edges, so they tile with no gaps and no overlap.
            let scale = max(1, displayScale)
            func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
            let cellWf = plotW / CGFloat(D)
            let cellHf = plotH / CGFloat(B)
            var xEdges = [CGFloat](repeating: 0, count: D + 1)
            for t in 0...D { xEdges[t] = snap(padL + CGFloat(t) * cellWf) }
            var yEdges = [CGFloat](repeating: 0, count: B + 1)
            for b in 0...B { yEdges[b] = snap(plotH - CGFloat(b) * cellHf) }

            for b in 0..<B {
                let below = data.prices[b] < cur
                let stops = below ? heatBelow : heatAbove
                let yTop = yEdges[b + 1]
                let cellH = yEdges[b] - yTop
                for t in 0..<D {
                    let v = grid[b][t]
                    if v <= 0 { continue }
                    let tt = min(1, pow(Double(v) / 1000, 0.6) / safeVmax)
                    let x0 = xEdges[t]
                    let rect = CGRect(x: x0, y: yTop, width: xEdges[t + 1] - x0, height: cellH)
                    ctx.fill(Path(rect), with: .color(rampColor(stops, tt)))
                }
            }

            let cellW = cellWf

            func yOf(_ p: Double) -> CGFloat { plotH - CGFloat((p - pmin) / (pmax - pmin)) * plotH }

            // price line
            if data.closes.count == D {
                var path = Path()
                for t in 0..<D {
                    let x = padL + (CGFloat(t) + 0.5) * cellW
                    let yy = yOf(data.closes[t])
                    if t == 0 { path.move(to: CGPoint(x: x, y: yy)) } else { path.addLine(to: CGPoint(x: x, y: yy)) }
                }
                ctx.stroke(path, with: .color(.white.opacity(0.9)), lineWidth: 1.3)
            }

            // now line
            let ny = yOf(cur)
            var nl = Path()
            nl.move(to: CGPoint(x: padL, y: ny)); nl.addLine(to: CGPoint(x: size.width, y: ny))
            ctx.stroke(nl, with: .color(Color(red: 51 / 255, green: 105 / 255, blue: 255 / 255).opacity(0.9)),
                       style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

            if showAxes {
                for i in 0...5 {
                    let p = pmin + (pmax - pmin) * Double(i) / 5
                    ctx.draw(Text(fmtK(p)).font(.system(size: 9)).foregroundColor(Color(white: 0.43)),
                             at: CGPoint(x: padL - 5, y: yOf(p)), anchor: .trailing)
                }
                ctx.draw(Text("Now \(fmtK(cur))").font(.system(size: 9)).foregroundColor(Color(red: 0.56, green: 0.69, blue: 1.0)),
                         at: CGPoint(x: padL + 4, y: ny - 8), anchor: .leading)
            }
        }
        .background(Color(red: 14 / 255, green: 14 / 255, blue: 18 / 255))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Scrubbable heatmap (drag to read a price level)
/// Wraps the heatmap canvas with a drag gesture: as the user drags a finger up
/// and down, a crosshair follows and a pill shows the price at that level plus a
/// relative "liquidation strength" bar. Strength is the modeled intensity for
/// that price band aggregated across the time window, normalized to the strongest
/// band (0–100%). It is a relative estimate, not a dollar amount.
struct ScrubbableHeatmap: View {
    let data: LiquidationHeatmapData
    var showAxes: Bool = true

    @State private var touchY: CGFloat? = nil

    // Left padding the canvas reserves for the price axis when showAxes is on.
    private let axisPad: CGFloat = 46

    /// Aggregated intensity per price bin across all days, normalized 0...1.
    private var binStrength: [Double] {
        let grid = data.grid
        let count = grid.count
        guard count > 0 else { return [] }
        var sums = [Double](repeating: 0, count: count)
        for b in 0..<count { var s = 0.0; for v in grid[b] { s += Double(v) }; sums[b] = s }
        let mx = sums.max() ?? 0
        guard mx > 0 else { return sums }
        return sums.map { $0 / mx }
    }

    var body: some View {
        let strength = binStrength
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                LiquidationHeatmapCanvas(data: data, showAxes: showAxes)
                if let ty = touchY {
                    overlay(ty: ty, size: geo.size, strength: strength)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in touchY = min(max(0, v.location.y), geo.size.height) }
                    .onEnded { _ in touchY = nil }
            )
        }
    }

    private let pillHalfWidth: CGFloat = 62

    /// Crosshair line + readout pill for the current touch position. Plain
    /// function (not a ViewBuilder) so the coordinate math is ordinary Swift.
    private func overlay(ty: CGFloat, size: CGSize, strength: [Double]) -> some View {
        let plotH = size.height
        let leftInset: CGFloat = showAxes ? axisPad : 0
        let valid = plotH > 0 && data.priceMax > data.priceMin
        let frac = valid ? 1 - Double(ty / plotH) : 0
        let price = data.priceMin + frac * (data.priceMax - data.priceMin)
        let b = binIndex(for: price, count: strength.count)
        let s = (b >= 0 && b < strength.count) ? strength[b] : 0
        let below = price < data.currentPrice
        let lineW = max(0, size.width - leftInset)
        return ZStack(alignment: .topLeading) {
            if valid {
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: lineW, height: 1)
                    .position(x: leftInset + lineW / 2, y: ty)
                readoutPill(price: price, strength: s, below: below)
                    .position(x: leftInset + 8 + pillHalfWidth, y: min(max(ty, 16), plotH - 16))
            }
        }
    }

    private func binIndex(for price: Double, count: Int) -> Int {
        guard count > 0, data.priceMax > data.priceMin else { return -1 }
        let f = (price - data.priceMin) / (data.priceMax - data.priceMin)
        return min(count - 1, max(0, Int(f * Double(count))))
    }

    private func readoutPill(price: Double, strength: Double, below: Bool) -> some View {
        let barColor = below
            ? Color(red: 0.5, green: 0.69, blue: 1.0)
            : Color(red: 1.0, green: 0.67, blue: 0.35)
        return HStack(spacing: 6) {
            Text(fmtK(price))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(width: 44, height: 5)
                Capsule().fill(barColor).frame(width: 44 * CGFloat(max(0, min(1, strength))), height: 5)
            }
            Text("\(Int((strength * 100).rounded()))%")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white.opacity(0.85))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.72)))
        .fixedSize()
    }
}

// MARK: - Market Section (compact card)
struct LiquidationHeatmapSection: View {
    var refreshId: UUID = UUID()
    var embedded: Bool = false
    @Environment(\.colorScheme) var colorScheme
    @State private var data: LiquidationHeatmapData?
    @State private var isLoading = true

    private var textPrimary: Color { AppColors.textPrimary(colorScheme) }
    private var cardBackground: Color { colorScheme == .dark ? Color(hex: "1F1F1F") : Color.white }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Liquidation Heatmap")
                    .font(.headline)
                    .foregroundColor(textPrimary)
                Spacer()
                if let d = data {
                    Text("BTC \(fmtK(d.currentPrice))")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundColor(AppColors.textSecondary)
                }
            }

            if isLoading {
                RoundedRectangle(cornerRadius: 10).fill(cardBackground.opacity(0.4))
                    .frame(height: 150).redacted(reason: .placeholder).shimmer(isLoading: true)
            } else if let d = data {
                NavigationLink {
                    LiquidationHeatmapDetailView()
                } label: {
                    VStack(spacing: 10) {
                        LiquidationHeatmapCanvas(data: d, showAxes: false)
                            .frame(height: 150)

                        if let top = d.clusters.first {
                            HStack(spacing: 4) {
                                Text("Largest cluster \(top.isBelow ? "below" : "above") at")
                                    .font(.system(size: 11))
                                    .foregroundColor(AppColors.textSecondary)
                                Text(fmtK(top.price))
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .foregroundColor(textPrimary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(AppColors.textSecondary.opacity(0.6))
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 12).fill(cardBackground))
                }
                .buttonStyle(PlainButtonStyle())
            } else {
                Text("Heatmap unavailable right now.")
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                    .background(RoundedRectangle(cornerRadius: 12).fill(cardBackground))
            }
        }
        .padding(.horizontal, embedded ? 0 : 16)
        .task(id: refreshId) { await load() }
    }

    private func load() async {
        let d = try? await ServiceContainer.shared.liquidationHeatmapService.fetch()
        data = d
        isLoading = false
    }
}

// MARK: - Detail View
struct LiquidationHeatmapDetailView: View {
    @Environment(\.colorScheme) var colorScheme
    @State private var data: LiquidationHeatmapData?
    @State private var isLoading = true
    @State private var showExpanded = false

    private var textPrimary: Color { AppColors.textPrimary(colorScheme) }
    private var cardBackground: Color { colorScheme == .dark ? Color(hex: "1F1F1F") : Color.white }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if isLoading && data == nil {
                    HStack { Spacer(); ProgressView().padding(.vertical, 60); Spacer() }
                } else if let d = data {
                    ZStack(alignment: .topTrailing) {
                        ScrubbableHeatmap(data: d, showAxes: true)
                            .frame(height: 300)
                        Button {
                            showExpanded = true
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .padding(8)
                                .background(Circle().fill(Color.black.opacity(0.45)))
                        }
                        .padding(10)
                        .accessibilityLabel("Expand heatmap")
                    }
                    .padding(.horizontal)

                    Text("Drag across the heatmap to read the price and liquidation strength at any level.")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                        .padding(.horizontal)

                    legend

                    HStack(alignment: .top, spacing: 12) {
                        clusterColumn("Magnets below", d.clustersBelow, d.currentPrice, Color(red: 0.5, green: 0.69, blue: 1.0))
                        clusterColumn("Magnets above", d.clustersAbove, d.currentPrice, Color(red: 1.0, green: 0.67, blue: 0.35))
                    }
                    .padding(.horizontal)
                } else {
                    Text("Heatmap unavailable right now.")
                        .font(.subheadline).foregroundColor(AppColors.textSecondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 40)
                }

                howItWorks
            }
            .padding(.top)
            .padding(.bottom, 100)
        }
        .navigationTitle("Liquidation Heatmap")
        .navigationBarTitleDisplayMode(.inline)
        .background(AppColors.background(colorScheme))
        .task { await load() }
        .fullScreenCover(isPresented: $showExpanded) {
            if let d = data {
                LiquidationHeatmapFullscreen(data: d)
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            legendItem(Color(red: 51 / 255, green: 105 / 255, blue: 255 / 255), "Below price")
            legendItem(Color(red: 224 / 255, green: 83 / 255, blue: 58 / 255), "Above price")
            legendItem(.white, "Price")
            Spacer()
        }
        .font(.system(size: 10))
        .padding(.horizontal)
    }

    private func legendItem(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 12, height: 3)
            Text(label).foregroundColor(AppColors.textSecondary)
        }
    }

    private func clusterColumn(_ title: String, _ clusters: [LiquidationCluster], _ cur: Double, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold)).tracking(0.5)
                .foregroundColor(color)
            if clusters.isEmpty {
                Text("None standing.").font(.system(size: 12)).foregroundColor(AppColors.textTertiary)
            } else {
                ForEach(clusters.prefix(4), id: \.price) { c in
                    HStack {
                        Text(fmtK(c.price))
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundColor(textPrimary)
                        Spacer()
                        Text(String(format: "%@%.1f%%", c.price >= cur ? "+" : "", (c.price - cur) / cur * 100))
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(cardBackground))
    }

    private var howItWorks: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How the Liquidation Heatmap Works")
                .font(.headline).foregroundColor(textPrimary)
            bullet("Bright bands mark price levels where leveraged positions would likely be liquidated. Blue sits below the current price, warm sits above.")
            bullet("A band persists until price trades through it, so a cluster still glowing has not been hit yet and can act as a magnet.")
            bullet("This is an estimate modeled from open positions and typical leverage, not exchange liquidation data. Guides, not guarantees. Source: Coinalyze.")
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(cardBackground))
        .padding(.horizontal)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("•").foregroundColor(AppColors.accent)
            Text(text).font(.subheadline).foregroundColor(AppColors.textSecondary)
        }
    }

    private func load() async {
        let d = try? await ServiceContainer.shared.liquidationHeatmapService.fetch()
        data = d
        isLoading = false
    }
}

// MARK: - Fullscreen (landscape) View
/// Presents the heatmap rotated 90° so the user can turn the phone sideways and
/// read it as a wide landscape chart, without the app needing landscape support.
struct LiquidationHeatmapFullscreen: View {
    let data: LiquidationHeatmapData
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // Rotate a landscape-shaped canvas (swap width/height) 90° and
                // center it so it fills the portrait screen sideways.
                ScrubbableHeatmap(data: data, showAxes: true)
                    .frame(width: geo.size.height, height: geo.size.width)
                    .rotationEffect(.degrees(90))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)

                // Close button + hint.
                VStack {
                    HStack {
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                                .padding(10)
                                .background(Circle().fill(Color.white.opacity(0.18)))
                        }
                    }
                    Spacer()
                    Text("Turn your phone sideways")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.5))
                }
                .padding(16)
            }
        }
        .statusBarHidden(true)
    }
}
