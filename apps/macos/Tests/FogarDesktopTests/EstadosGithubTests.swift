@testable import FogarDesktop
import FogarWire
import Testing

/// v17: only pull requests are asked, once each, one at a time; a refresh asks again only the
/// open and draft ones; a late answer for the account before is dropped.
@MainActor
struct EstadosGithubTests {
    final class Agente {
        var pedidas: [Int] = []
        var respuesta: [Int: WireGithubState] = [:]
    }

    func esperar(_ cond: () -> Bool) async {
        for _ in 0..<200 where !cond() { await Task.yield() }
    }

    @Test func pidePrsUnaVezYRefrescaLasVivas() async throws {
        let a = Agente()
        a.respuesta = [1: .open, 2: .merged, 3: .draft]
        let e = EstadosGithub { g in a.pedidas.append(g.numero ?? 0); return a.respuesta[g.numero ?? 0] }
        let pr = { (n: Int) in try #require(RefGithub("https://github.com/fogarhome/fogar-agent/pull/\(n)")) }
        let issue = try #require(RefGithub("https://github.com/fogarhome/fogar-agent/issues/7"))
        e.pedir([try pr(1), try pr(2), try pr(3), try pr(4), issue, try pr(1)])
        await esperar { e.estados.count == 3 && a.pedidas.count == 4 }
        #expect(a.pedidas == [1, 2, 3, 4])
        let (p1, p2, p4) = (try pr(1), try pr(2), try pr(4))
        #expect(e.estados[p2] == .merged && e.estados[p4] == nil)
        a.respuesta[1] = .merged
        e.refrescar()
        await esperar { a.pedidas.count == 6 }
        #expect(Set(a.pedidas.suffix(2)) == [1, 3])
        await esperar { e.estados[p1] == .merged }
        #expect(e.estados[p1] == .merged)
        e.olvidar()
        #expect(e.estados.isEmpty)
    }
}
