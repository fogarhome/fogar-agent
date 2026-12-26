import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// Batch B of the H5 UI work (`informes/agent/zonas/H5-refuta.md`, §4): the step rows of a
// streamed turn. Counted without UI; every count is printed as `REPINTADO …` so the CI log can be
// grepped next to RepintadoTests'.

/// `Pasos.duracion` as it was before the format style became static: a `Locale` and a format
/// style built on every call. The oracle for the static one.
private func duracionAntes(_ ms: UInt32) -> String {
    switch ms {
    case ..<1000: "\(ms) ms"
    case ..<60_000: (Double(ms) / 1000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))) + " s"
    default: "\(ms / 60_000) min \(ms % 60_000 / 1000) s"
    }
}

@Suite struct RepintadoPasos {
    /// Edges of every branch and of the one-decimal rounding, then a sweep over the first 70 s
    /// (the formatted range is 1-60 s), then values far past it.
    static let milisegundos: [UInt32] = {
        let bordes: [UInt32] = [
            0, 1, 9, 10, 99, 120, 999, 1000, 1001, 1049, 1050, 1051, 1099, 1100, 1400, 1449, 1450, 1451,
            1500, 1949, 1950, 1951, 1999, 2000, 9949, 9950, 9999, 10_000, 10_049, 10_050, 12_345,
            59_899, 59_900, 59_949, 59_950, 59_951, 59_999, 60_000, 60_001, 61_000, 125_000,
            3_599_999, 3_600_000, 86_400_000, UInt32.max,
        ]
        return bordes + Array(stride(from: UInt32(0), to: 70_000, by: 7))
    }()

    @Test func laDuracionSaleIgualQueAntes() {
        var distintas: [UInt32] = []
        for ms in Self.milisegundos where Pasos.duracion(ms) != duracionAntes(ms) { distintas.append(ms) }
        #expect(distintas.isEmpty, "differs from the old formatting at \(distintas.prefix(10))")
        // The strings the step rows show, in Spanish whatever the Mac's language (the locale is
        // pinned to es_ES, the only one the app formats durations in).
        #expect(Pasos.duracion(120) == "120 ms")
        #expect(Pasos.duracion(1000) == "1 s")
        #expect(Pasos.duracion(1400) == "1,4 s")
        #expect(Pasos.duracion(12_300) == "12,3 s")
        #expect(Pasos.duracion(125_000) == "2 min 5 s")
        // Before, each call in 1-60 s built a `Locale` and a format style; now none does (one
        // static style, built once).
        let formateadas = Self.milisegundos.filter { (1000..<60_000).contains($0) }.count
        print("REPINTADO work=duration-locales before=\(formateadas) after=0 calls=\(Self.milisegundos.count)")
    }
}
