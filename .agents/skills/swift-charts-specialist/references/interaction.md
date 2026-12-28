# Interaction

**SDK Version:** `chartXSelection`, `chartYSelection`, `chartAngleSelection`, `chartScrollableAxes`, `chartXVisibleDomain`, `chartScrollPosition`, `chartScrollTargetBehavior`: iOS 17, Mac Catalyst 17, macOS 14, tvOS 17, watchOS 10, visionOS 1. Annotation `overflowResolution`: iOS 17.

## Selection

```swift
struct DailySteps: Identifiable { let date: Date; let steps: Int; var id: Date { date } }

struct SelectableChart: View {
    let days: [DailySteps]
    @State private var selectedDate: Date?

    var body: some View {
        Chart(days) { day in
            LineMark(x: .value("Day", day.date, unit: .day), y: .value("Steps", day.steps))
            if let selectedDate, Calendar.current.isDate(selectedDate, inSameDayAs: day.date) {
                RuleMark(x: .value("Selected", selectedDate, unit: .day))
                    .annotation(position: .top, overflowResolution: .init(x: .fit, y: .disabled)) {
                        Text(day.steps, format: .number).font(.caption.bold())
                    }
            }
        }
        .chartXSelection(value: $selectedDate)
    }
}
```

- Selection gives the **raw value under the touch**, not a data point: find the nearest item yourself (as above, or by minimizing distance).
- `chartXSelection(range:)` for range selection; `chartAngleSelection(value:)` for sector charts.
- Before iOS 17, use `chartOverlay` with a gesture and `ChartProxy`.

## Scrolling

```swift
@State private var scrollDate: Date = Calendar.current.date(byAdding: .day, value: -7, to: .now)!   // leading edge of the visible domain; Binding<Date>, not optional

.chartScrollableAxes(.horizontal)
.chartXVisibleDomain(length: 3600 * 24 * 7)                 // one week visible (seconds for dates)
.chartScrollPosition(x: $scrollDate)
.chartScrollTargetBehavior(.valueAligned(matching: DateComponents(hour: 0), majorAlignment: .page))
```

Load data for the visible range plus a margin as the position changes; don't keep years of points in one chart.

## Annotations

- `.annotation(position:alignment:spacing:)` on marks for labels; use `overflowResolution` so they stay in the plot.
- Keep annotations short; large views in annotations slow rendering.
