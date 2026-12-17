import FogarStandinKit
import FogarWire
import Foundation
import Testing

/// The stand-in's approvals answer like the core after the gateway (§20): only pending ids, high
/// risk only for an administrator, and a done answer closes the request with who answered.
@Suite struct PermisosSimuladosTests {
    @Test func contestaComoElGateway() throws {
        var p = PermisosSimulados(admin: false, ahora: Date())
        #expect(p.contestar("no-existe", aprobar: true) == .gone)
        #expect(p.contestar("sim-hecha", aprobar: false) == .gone) // already closed in OpenClaw
        #expect(p.contestar("sim-exec", aprobar: true) == .forbidden) // high risk, not an admin
        #expect(p.contestar("sim-exec", aprobar: false) == .done) // a member may still deny it
        #expect(p.contestar("sim-plugin", aprobar: true) == .done)
        let hecha = try #require(p.items.first { $0.id == "sim-plugin" })
        #expect(hecha.resolved == WireApprovalResolution(decision: .approved, by: "Sito"))
        #expect(p.contestar("sim-plugin", aprobar: true) == .gone)
        #expect(p.vista.can_approve_high == false)
    }

    @Test func muchosLlenaElTopeDelNucleo() {
        let p = PermisosSimulados(admin: true, ahora: Date(), muchos: true)
        #expect(p.items.count == 64)
        #expect(Set(p.items.map(\.id)).count == 64)
        #expect(p.items.allSatisfy { $0.summary.count <= 2000 && $0.title.count <= 480 })
    }
}
