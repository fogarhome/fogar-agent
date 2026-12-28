# Axes, scales and legends

**SDK Version:** iOS 16, macOS 13 unless noted.

## Scales

- Fix a domain when automatic scaling misleads or jumps: `.chartYScale(domain: 0...100)`. Bar charts should include zero. Make sure the domain covers the data, or clip with `.chartPlotStyle { $0.clipped() }`: marks outside it draw past the plot area.
- Scale types: `.chartYScale(domain:type: .log)`, `.squareRoot`, `.symmetricLog`. Use log or square root only for points and lines over positive data spanning orders of magnitude, never for bars or areas, and label the axis as logarithmic.
- Padding around data: `.chartXScale(range: .plotDimension(padding: 8))`.

## Axes

```swift
.chartXAxis {
    AxisMarks(values: .stride(by: .month)) { value in
        AxisGridLine()
        AxisTick()
        AxisValueLabel(format: .dateTime.month(.abbreviated), centered: true)
    }
}
.chartYAxis {
    AxisMarks(position: .leading, values: .automatic(desiredCount: 4))
}
```

- Format labels with `FormatStyle` (`.dateTime`, `.number.notation(.compactName)`, `.percent`), never string concatenation.
- Hide an axis with `.chartXAxis(.hidden)` for sparklines; keep at least one labeled axis otherwise.
- Axis titles: `.chartXAxisLabel` / `.chartYAxisLabel` with units.

## Legends

- `foregroundStyle(by:)` generates a legend; position it with `.chartLegend(position: .bottom, alignment: .leading)` or hide it with `.chartLegend(.hidden)` when the labels are on the marks.
- Custom legends: `.chartLegend { … }` with your own view.

## Plot area

- `.chartPlotStyle { plot in plot.background { Rectangle().fill(.quaternary.opacity(0.3)) } }` to style the plot area (the closure form avoids an Xcode 27 `opacity` ambiguity, TN3211).
- `.chartBackground` / `.chartOverlay { proxy in … }` with `ChartProxy` to convert between data values and positions (`proxy.value(atX:as:)`, `proxy.position(forX:)`). These are relative to the plot area: wrap in `GeometryReader { geo in … }` and subtract `geo[proxy.plotFrame!].origin` (iOS 17; `plotAreaFrame` on iOS 16) from gesture locations first.
- Give charts a fixed or minimum height; a chart in a `ScrollView` without a frame collapses.
