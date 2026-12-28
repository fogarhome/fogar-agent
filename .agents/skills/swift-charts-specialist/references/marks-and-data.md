# Marks and data

**SDK Version:** Charts, `BarMark`, `LineMark`, `AreaMark`, `PointMark`, `RuleMark`, `RectangleMark`: iOS 16, macOS 13, watchOS 9, tvOS 16, visionOS 1. `SectorMark`: iOS 17, macOS 14, tvOS 17, watchOS 10, visionOS 1.

```swift
import Charts
import SwiftUI

struct DailySteps: Identifiable {
    let date: Date
    let steps: Int
    var id: Date { date }
}

struct StepsChart: View {
    let days: [DailySteps]

    var body: some View {
        Chart(days) { day in
            BarMark(
                x: .value("Day", day.date, unit: .day),
                y: .value("Steps", day.steps)
            )
            .foregroundStyle(.tint)
        }
        .chartYAxisLabel("Steps")
    }
}
```

## Data

- `.value(_:_:)` labels are used for accessibility and legends: write real, localized names.
- **Dates**: pass a `unit:` (`.day`, `.month`, `.hour`) so bars span the period and axes label correctly; build dates with `Calendar`.
- Data must be `Identifiable` or pass `id:`; IDs must be stable. With a flat `Chart(data)` holding several series, IDs must be unique across all rows (a deterministic composite key such as `"\(series)-\(date.timeIntervalSince1970)"`, or a stored `let id = UUID()` on a model value that isn't recreated on every `body` evaluation; never a computed `var id: UUID { UUID() }`): colliding IDs can draw one line or none; developers report this with the 27 SDK (FB25050954). With nested `ForEach` (`Chart { ForEach(series) { s in ForEach(s.points) { … } } }`, preferred for several series), uniqueness within each series is enough.
- Plottable: integer and floating-point types, `Date`, `String`. Not `Decimal`: convert to `Double` for plotting. Make categorical enums `enum Status: String, Plottable`.

## Series and styling

- Several series: `.foregroundStyle(by: .value("Series", item.category))` (generates a legend and colors), and `series:` on `LineMark` for separate lines.
- Fixed colors per category: `.chartForegroundStyleScale(["Walk": .green, "Run": .orange])`.
- Line shape: `.interpolationMethod(.catmullRom)` only when smoothing doesn't misrepresent the data; `.monotone` avoids overshoot.
- Symbols on points: `.symbol(by:)` or `.symbol(.circle)`.
- Stacking: bars and areas stack by default with `foregroundStyle(by:)`; use `stacking: .normalized` for percentages, `.unstacked` to overlay, or `position(by:)` for grouped bars.
- Reference lines: `RuleMark(y: .value("Goal", 10_000))` with `.annotation`.

## Pie and donut (iOS 17)

```swift
Chart(categories) { item in
    SectorMark(angle: .value("Share", item.value),
               innerRadius: .ratio(0.6), angularInset: 1)
        .foregroundStyle(by: .value("Category", item.name))
}
```

Keep sectors few (5–7); group the rest as "Other". Sector values must be non-negative and add up to a meaningful whole. No exploded or 3D pies.

## Rules

- Mixing mark types in one `Chart` is fine (bars with a rule, line with points).
- Conditionals inside the chart builder (`if`/`else`): see `accessibility-and-testing.md` for the iOS 27 back-deployment note.
