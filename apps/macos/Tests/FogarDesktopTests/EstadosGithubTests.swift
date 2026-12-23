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
        var hora = ContinuousClock.now
        /// The look later, held until `despertar`.
        var dormidas: [CheckedContinuation<Void, Never>] = []
        var esperando: [CheckedContinuation<WireGithubState?, Never>] = []

        func preguntar(_ g: RefGithub) async -> WireGithubState? {
            pedidas.append(g.numero ?? 0)
            enVuelo += 1
            maxEnVuelo = max(maxEnVuelo, enVuelo)
            defer { enVuelo -= 1 }
            return await withCheckedContinuation { esperando.append($0) }
        }

        func dormir(_: Duration) async throws {
            await withCheckedContinuation { dormidas.append($0) }
            try Task.checkCancellation()
        }

        func despertar() async throws {
            try await EstadosGithubTests.esperar { !dormidas.isEmpty }
            dormidas.removeLast().resume()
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
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        let issue = try #require(RefGithub("https://github.com/fogarhome/fogar-agent/issues/7"))
        e.pedir([try pr(1), try pr(2), issue, try pr(1)], en: "a")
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
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir([try pr(1), try pr(2), try pr(3)], en: "a")
        try await a.soltar(.open)
        try await a.soltar(.merged)
        try await a.soltar(nil) // no answer this time
        try await Self.esperar { a.esperando.isEmpty && e.estados.count == 2 }
        a.hora += EstadosGithub.vigencia
        e.refrescar("a")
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
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir([try pr(1)], en: "a")
        try await Self.esperar { !a.esperando.isEmpty }
        e.olvidar()
        try await a.soltar(.open)
        e.pedir([try pr(2)], en: "a")
        try await a.soltar(.draft)
        try await Self.esperar { !e.estados.isEmpty }
        let p2 = try pr(2)
        #expect(e.estados == [p2: .draft])
    }

    @Test func soloSeRefrescaLaConversacionAbierta() async throws {
        let a = Agente()
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir(try (1...3).map(pr), en: "a")
        e.pedir([try pr(100)], en: "b")
        for _ in 0..<4 { try await a.soltar(.open) }
        try await Self.esperar { e.estados.count == 4 }
        a.hora += EstadosGithub.vigencia
        e.refrescar("b")
        try await a.soltar(.merged)
        let p = try pr(100)
        try await Self.esperar { e.estados[p] == .merged }
        #expect(a.pedidas == [1, 2, 3, 100, 100])
    }

    /// Seen a moment ago in another conversation: not asked again yet, but looked at later.
    @Test func laMismaPrEnOtraConversacionTambienSeMiraLuego() async throws {
        let a = Agente()
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir([try pr(1)], en: "a")
        try await a.soltar(.open)
        let p = try pr(1)
        try await Self.esperar { e.estados[p] == .open && a.dormidas.count == 1 }
        e.refrescar("b") // the conversation changes before its rows ask
        e.pedir([p], en: "b")
        #expect(a.pedidas == [1])
        try await Self.esperar { a.dormidas.count == 2 }
        a.hora += EstadosGithub.espera
        try await a.despertar()
        try await a.soltar(.merged)
        try await Self.esperar { e.estados[p] == .merged }
        a.dormidas.forEach { $0.resume() }
    }

    /// Asked before the gateway's cache can change, the answer would be the old one: it waits.
    @Test func fusionadaEnSeguidaSeVeSinVolverAEntrar() async throws {
        let a = Agente()
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir([try pr(1)], en: "a")
        try await a.soltar(.open)
        let p = try pr(1)
        try await Self.esperar { e.estados[p] == .open }
        a.hora += .seconds(60)
        e.refrescar("a")
        #expect(a.pedidas == [1])
        try await Self.esperar { a.dormidas.count == 2 } // the first one, cancelled, and its relay
        a.hora += EstadosGithub.espera
        try await a.despertar()
        try await a.soltar(.merged)
        try await Self.esperar { e.estados[p] == .merged }
        #expect(a.pedidas == [1, 1])
        a.dormidas.forEach { $0.resume() }
    }

    /// First asks and repeats share the hour; those with no room wait and go first.
    @Test func hayUnMaximoPorHoraYLasQueNoCabenVanPrimero() async throws {
        let a = Agente()
        let e = EstadosGithub(ahora: { a.hora }, dormir: a.dormir) { await a.preguntar($0) }
        e.pedir(try (1...70).map(pr), en: "a")
        for _ in 0..<EstadosGithub.porHora { try await a.soltar(.open) }
        try await Self.esperar { e.estados.count == EstadosGithub.porHora }
        #expect(a.pedidas == Array(1...45))
        a.hora += EstadosGithub.vigencia
        e.refrescar("a")
        try await Task.sleep(for: .milliseconds(50))
        #expect(a.pedidas.count == 45 && a.esperando.isEmpty)
        a.hora += .seconds(3600)
        e.refrescar("a")
        for _ in 0..<EstadosGithub.porHora { try await a.soltar(.open) }
        // 64 kept per conversation: 65 to 70 are never asked.
        #expect(a.pedidas.count == 90 && a.pedidas[45..<64].sorted() == Array(46...64))
    }
}
