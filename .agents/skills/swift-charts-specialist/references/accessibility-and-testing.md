# Accessibility, testing and iOS 27 notes

**SDK Version:** Audio graphs and chart accessibility: iOS 16. `accessibilityChartDescriptor` (custom audio graph): iOS 15.

## Accessibility

- Swift Charts creates accessibility elements per mark and an audio graph from your `.value` labels: keep labels meaningful.
- Customize per mark with `.accessibilityLabel` / `.accessibilityValue` (for example "Monday, 8,214 steps").
- Give the chart a summary: `.accessibilityLabel("Steps this week")` and a short trend description.
- Hide decorative marks (rules, backgrounds) with `.accessibilityHidden(true)`. For dense series, give a chart-level summary instead of relying on per-point elements.
- Don't encode meaning in color alone: add symbols, patterns or labels; check contrast in Dark Mode.
- Support Dynamic Type in axis labels and annotations; test the largest sizes.

## Testing

- Preview with fixed sample data covering empty, single-point, outlier and long-label cases.
- Test right-to-left layouts and different locales (date and number formats).
- Profile long charts with the SwiftUI Instrument; move aggregation out of `body`.

## iOS 27 notes

- **Branching in the chart builder (TN3211)**: with a deployment target below iOS, iPadOS, macOS or visionOS 27, Charts compiles `if`/`else`/`switch` through a back-deployment `buildEither` overload (`BuilderConditional`). A `Chart` closure with about 10 or more branches can then fail with "unable to type-check this expression in reasonable time". Move the branching into a `@ChartContentBuilder private func marks(for:) -> some ChartContent`, or turn it into data (filter the array) or modifiers. Targets of 27 or later are unaffected. Separately, 174168981 (a warning and possible runtime crash for `if`/`else` in a `Chart` closure when back-deploying) affected the Xcode 27 betas and is fixed in the release Xcode 27: if you see that warning, update to the release Xcode (27.2) and don't ship builds made with a beta. Refactoring is not a fix for it.
- Developers reported these during the 27 betas (Apple Developer Forums threads 834055, 835801, 845190, 852762, 852763): a `GeometryReader` in a `BarMark` annotation receiving zero size; range `BarMark`s missing in vertically scrolling charts and bar size changes not animating; scroll snapping (`chartScrollTargetBehavior`) issues; `multiLabelAlignment:` ignored. Their status in 27.2 isn't confirmed in the release notes.
- `AxisValueLabel(anchor:)` is ignored for the first label when used with `AxisMarks(preset: .aligned)`; DTS reproduced this on iOS 27.2.1 (FB25282372, open). Workaround: drop `preset: .aligned` and pass `anchor: value.index == 0 ? .topLeading : .topTrailing`.
- Don't size annotation content with `GeometryReader` (FB23016343: it gets about zero size in a `BarMark` overlay annotation). Draw the fill as a separate mark (`BarMark` / `RectangleMark` with the same x/y and `.foregroundStyle(.black.opacity(0.15))`), or use fixed frames. A flat multi-series `Chart(data)` with colliding IDs draws one line or none: that follows from `Chart(data)` wrapping the data in an implicit `ForEach` (FB25050954). Verify bars, annotations, scrolling and axis labels on 27 devices before shipping, and avoid relying on overlay geometry.
