import Charts
import StudioArt
import SwiftUI

/// A value over time, as the Overview pages draw it: one or a few series, each a smooth line over a fading area,
/// the latest values in the legend, and under the pointer a rule with each series' value at that moment.
struct TrendChart: View {
    struct Series: Identifiable {
        let name: String
        let color: Color
        let points: [Point]
        var id: String { name }
    }

    struct Point: Identifiable {
        let time: Date
        let value: Double
        var id: Date { time }
    }

    let title: LocalizedStringKey
    let series: [Series]
    let format: (Double) -> String
    var height: CGFloat = 120
    /// On its own card; off inside a form's section, which is a card already.
    var boxed = true

    @State private var hovered: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if series.count <= 2 { legend }
            }
            if series.count > 2 {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 4) { legend }
            }
            chart
                .frame(height: height)
        }
        .padding(boxed ? 12 : 0)
        .padding(.vertical, boxed ? 0 : 4)
        .background(boxed ? StudioColor.pane : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(boxed ? StudioColor.hairline : .clear))
    }

    @ViewBuilder private var legend: some View {
        ForEach(series) { series in
            HStack(spacing: 4) {
                Circle().fill(series.color).frame(width: 7, height: 7)
                if self.series.count > 1 { Text(verbatim: series.name).foregroundStyle(.secondary).lineLimit(1) }
                Text(verbatim: shownValue(series).map(format) ?? "—").monospacedDigit().lineLimit(1)
            }
            .font(.caption)
            .fixedSize()
        }
    }

    private var yTop: Double {
        // Rounded up to 1, 2 or 5 times a power of ten, so the scale holds still while the values move inside it.
        let top = (series.flatMap { $0.points.map(\.value) }.max() ?? 0) * 1.1
        guard top > 0 else { return 1 }
        let power = pow(10, floor(log10(top)))
        return [1, 2, 2.5, 5, 10].map { $0 * power }.first { $0 >= top } ?? top
    }

    /// Seconds on the axis while the chart spans a few minutes only.
    private var timeFormat: Date.FormatStyle {
        let times = series.flatMap { $0.points.map(\.time) }
        guard let first = times.min(), let last = times.max(), last.timeIntervalSince(first) < 300 else { return .dateTime.hour().minute() }
        return .dateTime.hour().minute().second()
    }

    /// Under the pointer, the value at that moment; otherwise the latest.
    private func shownValue(_ series: Series) -> Double? {
        guard let hovered else { return series.points.last?.value }
        return series.points.min { abs($0.time.timeIntervalSince(hovered)) < abs($1.time.timeIntervalSince(hovered)) }?.value
    }

    /// One reading is drawn as a level line over the minute before it, as the next ones will extend it.
    private func drawn(_ points: [Point]) -> [Point] {
        guard points.count == 1, let only = points.first else { return points }
        return [Point(time: only.time.addingTimeInterval(-60), value: only.value), only]
    }

    private var chart: some View {
        Chart {
            ForEach(series) { series in
                ForEach(drawn(series.points)) { point in
                    if self.series.count == 1 {
                        AreaMark(x: .value("Time", point.time), y: .value("Value", point.value))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(LinearGradient(colors: [series.color.opacity(0.32), series.color.opacity(0.02)],
                                                            startPoint: .top, endPoint: .bottom))
                    }
                    LineMark(x: .value("Time", point.time), y: .value("Value", point.value), series: .value("Series", series.name))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(series.color)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                if hovered == nil, let last = series.points.last {
                    PointMark(x: .value("Time", last.time), y: .value("Value", last.value))
                        .foregroundStyle(series.color)
                        .symbolSize(28)
                }
            }
            if let hovered {
                RuleMark(x: .value("Time", hovered))
                    .foregroundStyle(Color.secondary.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, alignment: .center, spacing: 2) {
                        Text(hovered.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundStyle(.secondary)
                    }
            }
        }
        .chartLegend(.hidden)
        .overlay {
            if series.allSatisfy({ $0.points.isEmpty }) {
                Text("Collecting…").font(.caption).foregroundStyle(.tertiary)
            }
        }
        // From zero to a little over the highest value, so a flat zero sits on the floor instead of mid-chart.
        .chartYScale(domain: 0...yTop)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3])).foregroundStyle(StudioColor.hairline)
                AxisValueLabel { Text(verbatim: value.as(Double.self).map(format) ?? "").font(.caption2) }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisValueLabel(format: timeFormat).font(.caption2)
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let frame = proxy.plotFrame else { return }
                            let x = location.x - geometry[frame].origin.x
                            hovered = proxy.value(atX: x, as: Date.self)
                        case .ended:
                            hovered = nil
                        }
                    }
            }
        }
    }
}

/// A value's line over the time a page has been open, small enough to sit under the number: a smooth line over a
/// fading area, its last point marked; flat on the floor until a second read gives it a shape.
struct Sparkline: View {
    let values: [Double]
    var tint: Color = StudioColor.accent

    var body: some View {
        GeometryReader { geometry in
            let points = Self.points(values, in: geometry.size)
            ZStack(alignment: .topLeading) {
                if points.count > 1 {
                    Path { path in
                        path.move(to: CGPoint(x: points[0].x, y: geometry.size.height))
                        points.forEach { path.addLine(to: $0) }
                        path.addLine(to: CGPoint(x: points[points.count - 1].x, y: geometry.size.height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [tint.opacity(0.25), tint.opacity(0)], startPoint: .top, endPoint: .bottom))
                    Path { path in
                        path.move(to: points[0])
                        points.dropFirst().forEach { path.addLine(to: $0) }
                    }
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    if let last = points.last {
                        Circle().fill(tint).frame(width: 4, height: 4).position(last)
                    }
                } else {
                    Rectangle().fill(StudioColor.track).frame(height: 1).offset(y: geometry.size.height - 1)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// The values spread over the width, the lowest on the floor only when it is zero: a steady value stays a
    /// line in the middle rather than jumping between floor and ceiling.
    private static func points(_ values: [Double], in size: CGSize) -> [CGPoint] {
        guard values.count > 1, size.width > 0 else { return [] }
        let top = values.max() ?? 0
        let bottom = min(0, values.min() ?? 0)
        let span = top - bottom
        let step = size.width / CGFloat(values.count - 1)
        return values.enumerated().map { index, value in
            let share = span > 0 ? (value - bottom) / span : 0.5
            return CGPoint(x: CGFloat(index) * step, y: size.height - 2 - CGFloat(share) * (size.height - 4))
        }
    }
}
