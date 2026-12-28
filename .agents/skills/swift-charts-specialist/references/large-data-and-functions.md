# Large data and function plots

**SDK Version:** Vectorized plots (`LinePlot`, `AreaPlot`, `BarPlot`, `PointPlot`, `RectanglePlot`, `RulePlot`, `SectorPlot`) and function plots: iOS 18, Mac Catalyst 18, macOS 15, watchOS 11, tvOS 18, visionOS 2.

## Vectorized plots

One plot draws a whole collection, with modifiers that take key paths instead of per-mark values:

```swift
Chart {
    PointPlot(samples, x: .value("Time", \.date), y: .value("Heart rate", \.bpm))
        .foregroundStyle(by: .value("Activity", \.activity))
        .symbolSize(20)
}
```

- Use them for hundreds to tens of thousands of points: they're much faster than a `ForEach` of marks.
- Plot-level modifiers apply to every element; per-element styling uses key-path variants. Add modifiers with key paths before modifiers with simple values.
- Still downsample huge series (min/max per pixel bucket) before plotting.

## Function plots

```swift
Chart {
    LinePlot(x: "x", y: "y", domain: -2 * Double.pi ... 2 * Double.pi) { x in sin(x) }
    AreaPlot(x: "x", yStart: "lower", yEnd: "upper", domain: 0...6) { x in (x - 1, x + 1) }
}
.chartXScale(domain: -2 * Double.pi ... 2 * Double.pi)
.chartYScale(domain: -1.5...7)
```

- Without `domain:`, the function is sampled across the chart's scale domain, so set `.chartXScale(domain:)` explicitly; with `domain:`, keep it inside the scale domain. Parametric plots require `domain:` for t.
- Set both x and y domains for function plots: the range isn't known from data.
- **Function closures are `@Sendable`**: copy view state into a local `let` first (`let a = amplitude; LinePlot(x: "x", y: "y") { x in a * sin(x) }`). Don't capture `self` or non-`Sendable` models.
- Return `.nan` for undefined values to break the line.
- For parametric curves, use `LinePlot(x:y:t:domain:function:)` with a closure returning `(x, y)`.
