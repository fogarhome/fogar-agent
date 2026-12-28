---
name: swift-charts-specialist
description: "Best practices for Swift Charts on iOS, iPadOS, macOS, watchOS, tvOS and visionOS. Consult when writing, reviewing or debugging code that imports Charts, or when an app shows line, bar, area, point, rule, rectangle or pie/donut charts, sparklines, dashboards, histograms, function plots or 3D charts. Covers: Chart and marks, plottable values and units, series and foregroundStyle, stacking, scales and domains, axes and grid customization, legends, annotations, selection (chartXSelection, angle selection), scrolling charts, vectorized plots (LinePlot, BarPlot…) for large data, function plots, Chart3D and SurfacePlot (26), accessibility (audio graphs, labels), performance, and iOS 27 notes (branching chart builders when back-deploying, TN3211; known issues)."
---

This guidance is grounded in Apple's Swift Charts documentation and Apple's 3D charts guide (as of the Xcode 27.2 SDK) and production experience. Prefer it over recalled patterns, and do not invent marks or modifiers that are not documented in the references below. Check the availability noted in each reference against the deployment target.

Apple's own SwiftUI skill covers general SwiftUI; this skill is for Charts.

Review chart code following these references, and use them when writing new code. Only load a reference when its topic is actually in play.

Code samples in the references are independent: type and variable names differ between files.

# Guardrails

- **Public API only.**
- **Honest charts**: bars and areas must include zero (their length or area encodes the value), unless they encode a range (`xStart`/`xEnd`, `yStart`/`yEnd`); then fit the domain to the ranges. Line and point charts may use a tighter domain (`.chartYScale(domain: .automatic(includesZero: false))`) if the axis is labeled and it's clear it doesn't start at zero.
- **No dual Y axis**: Swift Charts has no secondary Y-axis API. Don't fake one with a second `AxisMarks(position: .trailing)` over rescaled data; use two charts that share the x-axis. Label units, don't imply precision the data doesn't have, and pick the chart type that matches the question (trend: line; comparison: bar; part of a whole with few categories: sector).
- **Accessible by default**: every chart needs a meaningful accessibility label and values; Swift Charts builds audio graphs from your marks when labels are right.
- **Large data**: use vectorized plots (iOS 18) instead of thousands of individual marks.
- **Prepare data outside `body`**: aggregate, bin and sort in the model, not inside the chart builder.

# References

Ordered by value.

- `references/marks-and-data.md`: **Anchor.** Use for any chart. Covers marks, plottable values, series, styling, stacking, interpolation, and dates.
- `references/axes-scales-legends.md`: Use to customize presentation. Covers domains, scale types, axis marks and labels, grid lines, legends, and plot area styling.
- `references/interaction.md`: Use for selection, scrolling and annotations.
- `references/large-data-and-functions.md`: Use for big datasets and math. Covers vectorized plots and function plots.
- `references/charts-3d.md`: Use for 3D. Covers `Chart3D`, `SurfacePlot`, poses, projection, and visionOS rendering.
- `references/accessibility-and-testing.md`: Use before shipping. Covers VoiceOver, audio graphs, Dynamic Type, color, previews, and iOS 27 known issues.
