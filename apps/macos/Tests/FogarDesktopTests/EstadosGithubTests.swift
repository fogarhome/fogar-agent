@testable import FogarDesktop
import FogarWire
import Testing

/// v17: only pull requests are asked, once each and one at a time; a refresh asks again all but
/// the merged ones and keeps what is shown when there is no answer; a late answer for the account
/// before is dropped.
@MainActor
struct EstadosGithubTests {
    /// The agent, held by the test: each ask waits until `soltar`.
    final class Agente {
        var pedidas: [Int] = []
        var enVuelo = 0
        var maxEnVuelo = 0
        var esperando: [CheckedContinuation<WireGithubState?, Never>] = []

        func preguntar(_ g: RefGithub) async -> WireGithubState? {
            pedidas.append(g.numero ?? 0)
            enVuelo += 1
            maxEnVuelo = max(maxEnVuelo, enVuelo)
            defer { enVuelo -= 1 }
            return await withCheckedContinuation { esperando.append($0) }
        }

        func soltar(_ e: WireGithubState?) async throws {
            try await esperar { !esperando.isEmpty }
            esperando.removeFirst().resume(returning: e)
        }
    }

    static func esperar(_ cond: () -> Bool) async throws {
        // Real time: on a busy machine 500 yields ran out before the answer came back.
        for _ in 0..<500 where !cond() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(cond(), "timed out")
    }

    func pr(_ n: Int) throws -> RefGithub {
        try #require(RefGithub("https://github.com/fogarhome/fogar-agent/pull/\(n)"))
    }

    @Test func pidePrsDeUnaEnUnaYUnaVez() async throws {
        let a = Agente()
        let e = EstadosGithub { await a.preguntar($0) }
        let issue = try #require(RefGithub("https://github.com/fogarhome/fogar-agent/issues/7"))
        e.pedir([try pr(1), try pr(2), issue, try pr(1)])
        try await a.soltar(.open)
        try await a.soltar(.merged)
        try await Self.esperar { e.estados.count == 2 }
        #expect(a.pedidas == [1, 2])
        #expect(a.maxEnVuelo == 1)
        let (p1, p2) = (try pr(1), try pr(2))
        #expect(e.estados[p1] == .open && e.estados[p2] == .merged)
    }

    @Test func refrescarGuardaLoVistoYNoPideLasFusionadas() async throws {
        let a = Agente()
        let e = EstadosGithub { await a.preguntar($0) }
        e.pedir([try pr(1), try pr(2), try pr(3)])
        try await a.soltar(.open)
        try await a.soltar(.merged)
        try await a.soltar(nil) // no answer this time
        try await Self.esperar { a.esperando.isEmpty && e.estados.count == 2 }
        e.refrescar()
        for n in 4...5 {
            try await Self.esperar { a.pedidas.count == n && !a.esperando.isEmpty }
            // In any order (a set's). 1: no answer, «abierta» stays; 3: now known.
            try await a.soltar(a.pedidas.last == 1 ? nil : .closed)
        }
        let (p1, p3) = (try pr(1), try pr(3))
        try await Self.esperar { e.estados[p3] == .closed }
        #expect(a.pedidas.prefix(3) == [1, 2, 3] && a.pedidas.dropFirst(3).sorted() == [1, 3])
        #expect(e.estados[p1] == .open)
    }

    @Test func laRespuestaTardiaDeOtraCuentaSeTira() async throws {
        let a = Agente()
        let e = EstadosGithub { await a.preguntar($0) }
        e.pedir([try pr(1)])
        try await Self.esperar { !a.esperando.isEmpty }
        e.olvidar()
        try await a.soltar(.open)
        e.pedir([try pr(2)])
        try await a.soltar(.draft)
        try await Self.esperar { !e.estados.isEmpty }
        let p2 = try pr(2)
        #expect(e.estados == [p2: .draft])
    }
}
