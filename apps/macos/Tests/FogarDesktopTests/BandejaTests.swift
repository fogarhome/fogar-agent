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

    @Test func cadaRespuestaDiceAlgo() {
        #expect(Bandeja.texto(.done) == nil)
        for o in [WireApprovalOutcome.alreadyResolved, .gone, .forbidden, .retry, .notReady] {
            #expect(Bandeja.texto(o)?.isEmpty == false)
        }
        #expect(Bandeja.cierre(WireApprovalResolution(decision: .approved, by: "Sito")) == "Aprobado por Sito")
        #expect(Bandeja.cierre(WireApprovalResolution(decision: .expired, by: nil)) == "Caducó sin respuesta")
    }
}
