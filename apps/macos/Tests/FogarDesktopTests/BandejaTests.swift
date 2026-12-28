import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// The approvals tray's rules: what a card lets the person do, and how it reads the gateway's
/// times and answers.
@Suite struct BandejaReglas {
    static func permiso(_ kind: WireApprovalKind = .plugin, risk: WireApprovalRisk = .normal, summary: String = "x",
                        cut: Bool = false, resolved: WireApprovalResolution? = nil) -> WireApproval {
        WireApproval(id: "a", conversation: "c", kind: kind, title: "t", summary: summary, risk: risk,
                     expires_at: nil, resolved: resolved, cut: cut)
    }

    @Test func soloSeApruebaLoQueSeVeEntero() {
        #expect(Bandeja.permite(Self.permiso(), puedeAlto: nil) == .contestar)
        #expect(Bandeja.permite(Self.permiso(.exec, cut: true), puedeAlto: true) == .verEntero)
        #expect(Bandeja.permite(Self.permiso(.exec, summary: "rm -rf /tmp/a …"), puedeAlto: true) == .verEntero)
        // A plugin's summary is a description, not what runs: cut, it can still be answered.
        #expect(Bandeja.permite(Self.permiso(.plugin, cut: true), puedeAlto: true) == .contestar)
    }

    /// A command whose text reads differently from what runs (bidi override, zero-width, controls)
    /// is not approved from the app; a plugin's description with one still is.
    @Test func losCaracteresOcultosNoSeApruebanDesdeLaApp() {
        for oculto in ["\u{202E}", "\u{2066}", "\u{200B}", "\u{FEFF}", "\u{1B}", "\u{AD}"] {
            #expect(Bandeja.permite(Self.permiso(.exec, summary: "echo \(oculto)hecho"), puedeAlto: true) == .verEntero)
        }
        #expect(Bandeja.permite(Self.permiso(.exec, summary: "ls\n\tcat ñ → «x»"), puedeAlto: true) == .contestar)
        #expect(Bandeja.permite(Self.permiso(.plugin, summary: "a\u{202E}b"), puedeAlto: true) == .contestar)
    }

    @Test func seplieganLosResumenesLargos() {
        #expect(!Bandeja.plegable("du -sh ~/Library/Caches/*"))
        #expect(Bandeja.plegable(String(repeating: "x", count: 321)))
        #expect(Bandeja.plegable("1\n2\n3\n4\n5\n6\n7"))
    }

    @Test func lasCerradasVanAlFinal() {
        let hecha = WireApprovalResolution(decision: .approved, by: nil)
        func p(_ id: String, _ r: WireApprovalResolution?) -> WireApproval {
            WireApproval(id: id, conversation: "c", kind: .plugin, title: id, summary: "", risk: .normal,
                         expires_at: nil, resolved: r, cut: false)
        }
        #expect(Bandeja.ordenar([p("a", hecha), p("b", nil), p("c", hecha), p("d", nil)]).map(\.id) == ["b", "d", "a", "c"])
    }

    @Test func elRiesgoAltoEsDeAdmins() {
        #expect(Bandeja.permite(Self.permiso(risk: .high), puedeAlto: false) == .soloAdmin)
        #expect(Bandeja.permite(Self.permiso(risk: .high), puedeAlto: true) == .contestar)
        #expect(Bandeja.permite(Self.permiso(risk: .high), puedeAlto: nil) == .contestar) // the gateway decides
        let hecha = WireApprovalResolution(decision: .approved, by: "OpenClaw")
        #expect(Bandeja.permite(Self.permiso(risk: .high, resolved: hecha), puedeAlto: false) == .cerrada)
    }

    @Test func leeLaCaducidadDelGateway() throws {
        let a = try #require(Bandeja.caduca("2026-12-17T10:00:00+00:00"))
        let b = try #require(Bandeja.caduca("2026-12-17T10:00:00.250Z"))
        #expect(abs(b.timeIntervalSince(a) - 0.25) < 0.001)
        #expect(Bandeja.caduca("mañana") == nil)
        #expect(Bandeja.caduca(nil) == nil)
        #expect(Bandeja.cuentaAtras(a, ahora: a.addingTimeInterval(-65)) == "Caduca en 1:05")
        #expect(Bandeja.cuentaAtras(a, ahora: a.addingTimeInterval(-1500)) == "Caduca en 25 min")
        #expect(Bandeja.cuentaAtras(a, ahora: a.addingTimeInterval(3)) == "Caducando…")
    }

    static func cerrado(_ id: String, en c: String = "c1") -> WireApproval {
        WireApproval(id: id, conversation: c, kind: .exec, title: "Ejecutar un comando", summary: "rm secreto", risk: .normal,
                     expires_at: nil, resolved: WireApprovalResolution(decision: .approved, by: "Ana"), cut: false)
    }

    @Test func losRecibosGuardanLoCerradoSinElComando() throws {
        let r = Recibo.sumar([Self.permiso(), Self.cerrado("a")], a: [])
        #expect(r.map(\.permiso.id) == ["a"]) // a pending one is not kept
        #expect(r[0].permiso.summary.isEmpty && r[0].permiso.resolved?.by == "Ana")
        #expect(Recibo.sumar([Self.cerrado("a")], a: r) == r)
        let muchos = Recibo.sumar((1...25).map { Self.cerrado("n\($0)") }, a: Recibo.sumar([Self.cerrado("otro", en: "c2")], a: r))
        #expect(muchos.count == Recibo.tope + 1 && muchos.first?.permiso.id == "otro" && muchos.last?.permiso.id == "n25")
    }

    @Test func cadaReciboQuedaEnSuTurno() {
        func deHistoria(_ id: String, vivo: String = "") -> WireTurn {
            WireTurn(turn_id: vivo, source: .mine, by_name: nil, by_self: true, reply: "", progress: nil, tool: nil,
                     outcome: .done, error_code: nil, history_id: id, steps: [])
        }
        func sitio(_ r: Recibo, _ t: [WireTurn]) -> Int? { Recibo.repartir([r], en: t.map { .turn($0) }).keys.first }
        // Closed with its chat not on screen: opened later, or pushed again, it takes no turn.
        for v in [nil, vista([turno("x")], id: "c2"), vista([turno("x")], carga: .loading)] {
            var r = Recibo.sumar([Self.cerrado("a")], a: [], vista: v)
            r[0].situar(en: vista([turno("t1")]))
            r = Recibo.sumar([Self.cerrado("a")], a: r, vista: vista([turno("t1")]))
            #expect(sitio(r[0], [turno("t1"), turno("t2")]) == 2)
        }
        var r = Recibo.sumar([Self.cerrado("a")], a: [], vista: vista([turno("t1")]))[0]
        r.situar(en: vista([turno("t1"), turno("t2")]))
        #expect(sitio(r, [turno("t1"), turno("t2")]) == 0)
        // Read again: only the history's id is left.
        r.situar(en: vista([deHistoria("h1", vivo: "t1"), turno("t2")]))
        #expect(sitio(r, [deHistoria("h0"), deHistoria("h1"), deHistoria("h2")]) == 1)
        #expect(sitio(r, [deHistoria("h2")]) == nil) // further up, not loaded
    }

    @Test func cadaRespuestaDiceAlgo() {
        #expect(Bandeja.texto(.done) == nil)
        for o in [WireApprovalOutcome.alreadyResolved, .gone, .forbidden, .retry, .notReady] {
            #expect(Bandeja.texto(o)?.isEmpty == false)
        }
        #expect(Bandeja.cierre(WireApprovalResolution(decision: .approved, by: "Sito")) == "Aprobado por Sito")
        #expect(Bandeja.cierre(WireApprovalResolution(decision: .expired, by: nil)) == "Caducó sin respuesta")
    }
}
