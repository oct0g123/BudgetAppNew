//
//  InsightsView.swift
//  Ledger
//
//  Dashboards & reporting, built on Swift Charts. A first cut: savings-rate
//  trajectory, spend-by-category over time, and budget-vs-actual for the
//  current month.
//

import SwiftUI
import SwiftData
import Charts

struct InsightsView: View {
    @AppStorage("viewedMonthKey") private var viewedKey: String = MonthKey.current
    @Query(sort: \MonthRecord.key) private var months: [MonthRecord]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Drives the one-shot "bars fill up" entrance: charts render at zero
    /// until the tab first appears, then animate to their real values.
    @State private var chartsAppeared = false

    /// The one curve every entrance element rides, so the charts and the
    /// budget bars start and land together.
    private static let entrance = Animation.easeOut(duration: 0.8)

    /// Most recent 12 months that have any income or spend (one canonical
    /// record per key — a merge-pending duplicate must not skew the charts).
    private var recentMonths: [MonthRecord] {
        LedgerService.canonicalMonths(months)
            .filter { $0.income > 0 || $0.totalSpent > 0 }
            .suffix(12)
            .map { $0 }
    }

    private var currentMonth: MonthRecord? {
        LedgerService.canonical(months, key: viewedKey) ?? LedgerService.canonicalMonths(months).last
    }

    var body: some View {
        // Evaluated once per render — recentMonths scans every month's
        // transactions, so repeated property access here was O(months × txns)
        // several times over per body pass.
        let recent = recentMonths
        NavigationStack {
            ZStack {
                #if !os(visionOS)
                DS.background.ignoresSafeArea()   // glass shows through on visionOS
                #endif
                if recent.isEmpty {
                    ContentUnavailableView("No insights yet",
                                           systemImage: "chart.bar.xaxis",
                                           description: Text("Add income and transactions to see charts."))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Spacing.xl) {
                            if let month = currentMonth {
                                MonthSummaryInsightCard(month: month,
                                                        previousMonth: previousMonth(before: month))
                            }
                            if hasHistory(recent) {
                                savingsRateChart(recent)
                                categorySpendChart(recent)
                            } else {
                                trendsPlaceholder
                            }
                            if let month = currentMonth {
                                budgetVsActualChart(month)
                            }
                        }
                        .padding(Spacing.xl)
                        .readableContentWidth()
                    }
                    // Started here rather than on the NavigationStack: if the
                    // store hadn't loaded when the tab first appeared, the
                    // entrance fired over the empty state and the charts later
                    // popped in un-animated. And the short wait lets the charts
                    // lay out at zero first — flipping the flag in the same
                    // update that inserts them leaves no starting frame, so
                    // the bars could jump straight to their final height.
                    .task {
                        guard !chartsAppeared else { return }
                        if reduceMotion {
                            chartsAppeared = true      // no animation, straight to final values
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(50))
                        withAnimation(Self.entrance) { chartsAppeared = true }
                    }
                }
            }
            .navigationTitle("Insights")
            #if !os(macOS)
            .toolbarTitleDisplayMode(.large)
            #endif
        }
        .tint(DS.gold)
    }

    /// The trend charts compare months, so in a user's first month they are a
    /// single empty bar. Show them once a past month has real spending in it.
    private func hasHistory(_ recent: [MonthRecord]) -> Bool {
        recent.contains { $0.key < MonthKey.current && $0.totalSpent > 0 }
    }

    private var trendsPlaceholder: some View {
        Card {
            VStack(alignment: .leading, spacing: Spacing.md) {
                SectionLabel("Trends")
                Text("Your savings rate and spending trends appear once you have a month behind you. Check back in \(MonthKey.monthName(MonthKey.offset(MonthKey.current, by: 1))).")
                    .font(.subheadline)
                    .foregroundStyle(DS.textMuted)
            }
        }
    }

    private func previousMonth(before month: MonthRecord) -> MonthRecord? {
        months.filter { $0.key < month.key }.max { $0.key < $1.key }
    }

    // MARK: Savings rate over time

    private func avgSavingsRate(_ recent: [MonthRecord]) -> Double {
        guard !recent.isEmpty else { return 0 }
        return recent.reduce(0) { $0 + $1.savingsRate } / Double(recent.count)
    }

    private func savingsRateChart(_ recent: [MonthRecord]) -> some View {
        let avg = avgSavingsRate(recent)
        let peak = recent.map(\.savingsRate).max() ?? 0
        return Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionLabel("Savings Rate")
                Chart {
                    ForEach(recent) { month in
                        BarMark(
                            x: .value("Month", MonthKey.shortMonthName(month.key)),
                            y: .value("Rate", chartsAppeared ? month.savingsRate : 0)
                        )
                        .foregroundStyle(DS.savings)
                        .cornerRadius(4)
                    }
                    if recent.count > 1 {
                        RuleMark(y: .value("Average", avg))
                            .foregroundStyle(DS.gold.opacity(0.7))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .annotation(position: .top, alignment: .trailing) {
                                Text("avg " + Money.percent(avg))
                                    .font(Typography.mono(.caption2))
                                    .foregroundStyle(DS.gold)
                            }
                    }
                }
                .chartXAxis { monoAxisLabels() }
                .chartYScale(domain: 0...Self.axisTop(peak))
                .chartYAxis {
                    AxisMarks { _ in
                        AxisGridLine().foregroundStyle(DS.hairline)
                        AxisValueLabel(format: FloatingPointFormatStyle<Double>.Percent())
                            .font(Typography.mono(.caption2))
                            .foregroundStyle(DS.textMuted)
                    }
                }
                .frame(height: 180)
            }
        }
    }

    /// Top of a chart's y axis, fixed from the final data. Left automatic, the
    /// axis was sized to the all-zero starting frame and re-scaled while the
    /// bars grew, so gridlines and labels slid around under them. The
    /// headroom keeps the tallest bar and the "avg" label off the top edge.
    private static func axisTop(_ peak: Double) -> Double {
        peak > 0 ? peak * 1.15 : 1
    }

    /// Shared mono styling for category-axis labels.
    private func monoAxisLabels() -> some AxisContent {
        AxisMarks { _ in
            AxisValueLabel()
                .font(Typography.mono(.caption2))
                .foregroundStyle(DS.textMuted)
        }
    }

    // MARK: Spend by category, stacked

    private func categorySpendChart(_ recent: [MonthRecord]) -> some View {
        // Bars stack, so the tallest is a month's total across all buckets.
        let peak = recent.map(\.totalSpent).max() ?? 0
        return Card {
            VStack(alignment: .leading, spacing: 14) {
                SectionLabel("Spending by Category")
                Chart {
                    ForEach(recent) { month in
                        ForEach(BudgetCategory.allCases) { category in
                            BarMark(
                                x: .value("Month", MonthKey.shortMonthName(month.key)),
                                y: .value("Spent", chartsAppeared ? month.spent(for: category) : 0)
                            )
                            .foregroundStyle(by: .value("Category", category.title))
                        }
                    }
                }
                .chartForegroundStyleScale([
                    BudgetCategory.needs.title: DS.needs,
                    BudgetCategory.savings.title: DS.savings,
                    BudgetCategory.wants.title: DS.wants
                ])
                .chartXAxis { monoAxisLabels() }
                .chartYScale(domain: 0...Self.axisTop(peak))
                .chartYAxis {
                    AxisMarks { _ in
                        AxisGridLine().foregroundStyle(DS.hairline)
                        AxisValueLabel()
                            .font(Typography.mono(.caption2))
                            .foregroundStyle(DS.textMuted)
                    }
                }
                .frame(height: 200)
                .chartLegend(position: .bottom)
            }
        }
    }

    // MARK: Budget vs actual (current month)

    private func budgetVsActualChart(_ month: MonthRecord) -> some View {
        Card {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                SectionLabel("Budget vs Actual — \(MonthKey.displayName(month.key))")
                ForEach(BudgetCategory.allCases) { category in
                    // Real figures from the first frame; only the fill grows,
                    // on the same entrance curve as the charts above.
                    BudgetProgressBar(category: category,
                                      spent: month.spent(for: category),
                                      budget: month.budget(for: category),
                                      fillProgress: chartsAppeared ? 1 : 0)
                }
            }
        }
    }
}

// MARK: - Budget vs actual bar (matches the Budget page, thicker)

/// One category's spend against its budget as a thick progress bar: spent fills
/// the budget track, category-colored, red when over. Mirrors the Budget page's
/// BucketRow so the two screens read the same — just chunkier for the Insights
/// real estate.
struct BudgetProgressBar: View {
    let category: BudgetCategory
    let spent: Double
    let budget: Double
    /// Scales the fill alone, 0...1, for an entrance animation. The text
    /// always shows the real figures — feeding a fake zero `spent` instead
    /// flashed "$0 / $1,200 · 0% used" before the true numbers arrived.
    var fillProgress: Double = 1

    private var rawFraction: Double { budget > 0 ? spent / budget : 0 }
    private var fraction: Double { min(rawFraction, 1) }
    private var isSavings: Bool { category == .savings }
    private var spentOver: Bool { spent > budget }
    private var alarmOver: Bool { spentOver && !isSavings }

    private var statusText: String {
        if spentOver && isSavings { return Money.string(spent - budget) + " past goal" }
        if spentOver { return "Over by " + Money.string(spent - budget) }
        return Money.string(budget - spent) + " remaining"
    }
    private var statusColor: Color {
        if spentOver && isSavings { return DS.savings }
        if spentOver { return DS.over }
        return DS.textMuted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Circle().fill(DS.category(category)).frame(width: 9, height: 9)
                Text(category.title)
                    .font(Typography.serif(.headline))
                    .foregroundStyle(DS.text)
                Spacer()
                Text(Money.string(spent) + " / " + Money.string(budget))
                    .font(Typography.mono(.footnote))
                    .foregroundStyle(DS.textMuted)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.surfaceHighStyle)   // material track on visionOS
                    Capsule().fill(alarmOver ? DS.over : DS.category(category))
                        .frame(width: max(0, geo.size.width * fraction * fillProgress))
                }
            }
            .frame(height: 18)
            // Keyed to the data, so it springs on a live change but stays out
            // of the entrance: that changes only fillProgress, which then
            // follows the caller's curve instead of being overridden here.
            .animation(.spring(duration: 0.5), value: fraction)
            HStack {
                Text(statusText)
                    .font(Typography.mono(.caption))
                    .foregroundStyle(statusColor)
                Spacer()
                Text(Money.percent(rawFraction) + " used")
                    .font(Typography.mono(.caption))
                    .foregroundStyle(alarmOver ? DS.over : DS.textMuted)
            }
        }
        .padding(.vertical, Spacing.xs)
        // One VoiceOver element per category bar instead of four fragments.
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Monthly summary card

/// A concise, always-correct monthly summary. Computed entirely in Swift so the
/// figures are consistent and right every time (the on-device model was too
/// unreliable with numbers/labels to trust for this). Updates live with the data.
struct MonthSummaryInsightCard: View {
    let month: MonthRecord
    var previousMonth: MonthRecord?

    /// Not enough logged yet to say anything meaningful.
    private var hasEnoughData: Bool { month.txns.count >= 3 }

    var body: some View {
        // Built once per render — reading it via a computed property ran the
        // full aggregation separately for headline, observations & suggestion.
        let insight = LedgerService.buildInsight(for: month, previous: previousMonth)
        Card {
            VStack(alignment: .leading, spacing: Spacing.md) {
                SectionLabel("Monthly Summary")
                if hasEnoughData {
                    Text(insight.headline)
                        .font(Typography.serif(.title3))
                        .foregroundStyle(DS.text)
                    ForEach(insight.observations, id: \.self) { obs in
                        HStack(alignment: .top, spacing: Spacing.sm) {
                            Circle().fill(DS.gold).frame(width: 5, height: 5).padding(.top, 7)
                            Text(obs).foregroundStyle(DS.text)
                        }
                    }
                    if !insight.suggestion.isEmpty {
                        Text(insight.suggestion)
                            .font(.subheadline)
                            .foregroundStyle(DS.text)
                            .padding(Spacing.md)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DS.surfaceHighStyle,
                                        in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
                    }
                } else {
                    Text("Log a few transactions and your \(MonthKey.shortMonthName(month.key)) insights will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(DS.textMuted)
                }
            }
        }
    }

}
