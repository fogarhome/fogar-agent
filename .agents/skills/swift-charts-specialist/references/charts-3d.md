# 3D charts

**SDK Version:** `Chart3D`, `Chart3DContent`, `SurfacePlot`, `Chart3DPose`, 3D support for `PointMark`, `RuleMark`, `RectangleMark`, `chartZScale` / `chartZAxis` / `chartZAxisLabel`: iOS, Mac Catalyst, macOS, visionOS 26. `chart3DCameraProjection(_:)` (`Chart3DCameraProjection`): iOS, Mac Catalyst, macOS 26 (not visionOS). `chart3DRenderingStyle(_:)` (`Chart3DRenderingStyle`: `.automatic`, `.flat`, `.volumetric`): visionOS 26 only.

```swift
struct MeasurementsChart: View {
    let samples: [Sample]                          // Identifiable; x, y, z: Double; category: String
    @State private var pose: Chart3DPose = .default

    var body: some View {
        Chart3D(samples) { sample in
            PointMark(x: .value("Length", sample.x),
                      y: .value("Weight", sample.y),
                      z: .value("Depth", sample.z))
                .foregroundStyle(by: .value("Category", sample.category))
        }
        .chart3DPose($pose)                       // binding: people can rotate it
        .chart3DCameraProjection(.perspective)    // iOS/macOS: .automatic, .orthographic, .perspective
    }
}
```

## Surfaces

```swift
Chart3D {
    SurfacePlot(x: "X", y: "Y", z: "Z") { x, z in sin(x) * cos(z) }   // returns y (height) for each (x, z)
        .foregroundStyle(.heightBased)            // or .normalBased, or .heightBased(Gradient(colors: […]), yRange: …)
        .roughness(0.3)
}
.chartXScale(domain: -2...2)
.chartYScale(domain: -1...1)
.chartZScale(domain: -2...2)
```

## Rules

- **Use 3D only when the third dimension matters** and people can rotate the chart; a static 3D chart is harder to read than two 2D charts.
- Pick a starting pose that shows the structure (`.default`, `.front`, `.top`, or `Chart3DPose(azimuth:inclination:)`).
- Orthographic projection makes sizes comparable; perspective gives depth cues.
- On visionOS, apply `.chart3DRenderingStyle(.volumetric)` to render for binocular vision, or `.flat` to draw onto a plane.
- The `SurfacePlot` closure is `@Sendable` like other function plots: capture local `let` copies, not view state.
- Provide a 2D alternative or a data table for accessibility.
