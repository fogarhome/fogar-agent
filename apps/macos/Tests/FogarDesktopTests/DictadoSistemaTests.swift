import AppKit
import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// What the shortcuts' actions do with a take and its text (the keys are `GestoDictadoTests`').
@Suite(.serialized) struct DictadoSistemaTests {
    private final class Entregas {
        var hechas: [(texto: String, app: pid_t?)] = []
        var pegar: [Bool] = []
        let agent: FakeAgent // Gone, it stops listening.
        init(_ agent: FakeAgent) { self.agent = agent }
    }

    private func modelo(_ agent: FakeAgent, da: Pegado.Resultado = .pegado) -> (DictadoSistema, Entregas) {
        let e = Entregas(agent)
        let d = UserDefaults(suiteName: "fogar-t-\(UUID().uuidString)")!
        return (DictadoSistema(defaults: d, enPantalla: false, reserva: ReservaToma(socketPath: agent.path, verificacion: .rutaYUsuario),
        entregar: { texto, app, _, pegar in e.hechas.append((texto, app)); e.pegar.append(pegar); return da }), e)
    }

    /// Each take gives the next text.
    private func agente(_ textos: [String]) async throws -> FakeAgent {
        let registro = Registro()
        let base = agenteConversacion(Registro())
        let a = try FakeAgent { req in
            guard case .captureEnd = req else { return base(req) }
            registro.anotar(req)
            return [.captureEnded, .dictated(WireDictated(text: textos[registro.pedidos.count - 1], partial: false, incomplete: nil))]
        }
        try await Task.sleep(for: .milliseconds(200))
        return a
    }

    private func agente(_ texto: String, parcial: Bool = false, incompleto: WireIncompleteReason? = nil, _ registro: Registro = Registro()) async throws -> FakeAgent {
        let base = agenteConversacion(Registro())
        let a = try FakeAgent { req in
            registro.anotar(req)
            guard case .captureEnd = req else { return base(req) }
            return [.captureEnded, .dictated(WireDictated(text: texto, partial: parcial, incomplete: incompleto))]
        }
        try await Task.sleep(for: .milliseconds(200))
        return a
    }

    @Test func theTextGoesToTheAppItStartedIn() async throws {
        let (m, e) = modelo(try await agente("compra leche\n"))
        // The menu bar's row follows it.
        let chat = Conversacion(link: ConversationLink())
        #expect(FilaDictado(m, chat) == .apagado)
        m.aplicar(.empieza(.manosLibres))
        #expect(m.fase == .grabando(.manosLibres) && FilaDictado(m, chat) == .dictando)
        m.aplicar(.termina)
        #expect(m.fase == .transcribiendo && FilaDictado(m, chat) == .transcribiendo(delSistema: true))
        #expect(await esperar { m.fase == .reposo })
        #expect(FilaDictado(m, chat) == .apagado)
        #expect(e.hechas.map(\.texto) == ["compra leche"])
        if let delante = NSWorkspace.shared.frontmostApplication { #expect(e.hechas.first?.app == delante.processIdentifier) }
    }

    /// Locked, asleep or another user: what was said is not pasted in whatever is in front later.
    @Test func aCutTakeIsNeverPasted() async throws {
        let (m, e) = modelo(try await agente("algo privado"), da: .oculto)
        m.aplicar(.empieza(.manosLibres))
        m.cortar()
        #expect(await esperar { m.fase == .aviso(Textos.dictadoCopiado) })
        #expect(e.hechas.count == 1 && e.hechas.first?.app == nil)
    }

    /// Nobody knows if they were written: the words are shown.
    @Test func unwrittenWordsAreShown() async throws {
        for (r, aviso) in [(Pegado.Resultado.copiado, Textos.dictadoCopiado), (.quiza, Textos.dictadoQuiza)] {
            let (m, _) = modelo(try await agente("compra leche"), da: r)
            m.aplicar(.empieza(.manosLibres))
            m.aplicar(.termina)
            #expect(await esperar { m.fase == .aviso(aviso, dicho: "compra leche") })
            m.cortar() // Locked: not on the screen any more.
            #expect(m.fase == .reposo && !m.visible)
            m.aplicar(.empieza(.manosLibres))
            m.cerrarAviso() // Only a notice is closed, never a take.
            #expect(m.fase == .grabando(.manosLibres))
            m.aplicar(.termina)
            #expect(await esperar { m.fase == .aviso(aviso, dicho: "compra leche") })
            m.cerrarAviso()
            #expect(m.fase == .reposo && !m.visible)
        }
    }

    /// The menu bar's list: the latest five, and never what went to a password field.
    @Test func theLatestDictationsAreKeptButNotTheHiddenOnes() async throws {
        for (r, quedan) in [(Pegado.Resultado.pegado, 5), (.copiado, 5), (.oculto, 0), (.nada, 0)] {
            let (m, e) = modelo(try await agente((1...6).map { "dicho \($0)" }), da: r)
            for n in 1...6 {
                m.dictarManosLibres()
                #expect(m.fase == .grabando(.manosLibres))
                m.dictarManosLibres() // Like its shortcut: the second one ends it.
                #expect(await esperar { e.hechas.count == n })
            }
            #expect(m.recientes.map(\.texto) == (1...6).reversed().map { "dicho \($0)" }.prefix(quedan) + [])
            m.olvidarRecientes()
            #expect(m.recientes.isEmpty && !m.hayAviso)
        }
        // The account changes while the words are on their way.
        let (m, e) = modelo(try await agente("compra leche"))
        m.dictarManosLibres()
        m.dictarManosLibres()
        m.olvidarRecientes()
        #expect(await esperar { e.hechas.count == 1 && m.fase == .reposo })
        #expect(m.recientes.isEmpty)
    }

    /// 🌐 Fn twice: the first tap, still waiting to be a held one, gives way to hands free.
    @Test func theFirstOfTwoTapsGivesWay() async throws {
        let (m, e) = modelo(try await agente("dos toques"))
        m.aplicar(.empieza(.mantener))
        m.aplicar(.termina)
        m.aplicar(.empieza(.manosLibres))
        #expect(m.fase == .grabando(.manosLibres))
        #expect(await esperar { m.abierta })
        m.aplicar(.termina)
        #expect(await esperar { m.fase == .reposo })
        #expect(e.hechas.map(\.texto) == ["dos toques"])
    }

    @Test func cancelledWordsGoNowhere() async throws {
        let (m, e) = modelo(try await agente("no lo digas"))
        m.aplicar(.empieza(.manosLibres))
        #expect(await esperar { m.abierta })
        m.aplicar(.termina)
        m.aplicar(.cancela)
        #expect(m.fase == .reposo)
        try await Task.sleep(for: .milliseconds(500))
        #expect(e.hechas.isEmpty && m.fase == .reposo)
    }

    @Test func lostWordsAreNotSaidToBeCopied() async throws {
        let (m, _) = modelo(try await agente("hola"), da: .nada)
        m.aplicar(.empieza(.manosLibres))
        m.aplicar(.termina)
        #expect(await esperar { m.fase == .aviso(Textos.dictadoSinCopiar, fallo: true) })
    }

    /// Fn on its way to something else shows nothing.
    @Test func aTapShowsNothing() async throws {
        let agent = try await agente("x")
        let (m, e) = modelo(agent)
        m.aplicar(.empieza(.mantener)) // Fn by default
        m.aplicar(.termina)
        #expect(!m.visible)
        #expect(await esperar { m.fase == .reposo })
        #expect(!m.visible && e.hechas.isEmpty && agent.accepted == 0)
    }

    /// #127: words missing are never pasted: copied, and shown with what happened.
    @Test(arguments: [WireIncompleteReason.phraseLost, .phraseTruncated, .noFinal, .speechOff, .replaced, .sttFailed, .other])
    func incompleteWordsAreNotPasted(motivo: WireIncompleteReason) async throws {
        let (m, e) = modelo(try await agente("compra leche", parcial: true, incompleto: motivo), da: .copiado)
        m.aplicar(.empieza(.manosLibres))
        m.aplicar(.termina)
        let porque = Textos.incompleto(motivo, hayTexto: true)
        #expect(await esperar { m.fase == .aviso("\(porque) \(Textos.dictadoCopiado)", fallo: true, dicho: "compra leche") })
        #expect(e.pegar == [false])
        // Nothing left: only why, and the clipboard stays as it was.
        let (n, f) = modelo(try await agente("", parcial: true, incompleto: motivo))
        n.aplicar(.empieza(.manosLibres))
        n.aplicar(.termina)
        #expect(await esperar { n.fase == .aviso(Textos.incompleto(motivo, hayTexto: false), fallo: true) })
        #expect(f.hechas.isEmpty)
        // A whole one is pasted, as always.
        let (o, g) = modelo(try await agente("compra leche"))
        o.aplicar(.empieza(.manosLibres))
        o.aplicar(.termina)
        #expect(await esperar { o.fase == .reposo })
        #expect(g.pegar == [true])
    }

    @Test func nothingHeardTouchesNothing() async throws {
        let (m, e) = modelo(try await agente(" \n"))
        m.aplicar(.empieza(.manosLibres))
        m.aplicar(.termina)
        #expect(await esperar { m.fase == .reposo })
        #expect(e.hechas.isEmpty)
        let (n, f) = modelo(try await agente("", parcial: true))
        n.aplicar(.empieza(.manosLibres))
        n.aplicar(.termina)
        #expect(await esperar { n.fase == .aviso(Textos.dictadoFallido) })
        #expect(f.hechas.isEmpty)
    }

    /// The first time the system asks, through the whole model, and only once at a time.
    @Test func theMicrophoneIsAskedForOnce() async throws {
        let registro = Registro()
        let base = agenteConversacion(Registro())
        let a = try FakeAgent { req in
            registro.anotar(req)
            return switch req {
            case .captureStart: [.captureRefused(WireCaptureRefused(reason: .permissionNotDetermined))]
            case .requestMicPermission: [] // the person has not answered yet
            default: base(req)
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        let (m, _) = modelo(a)
        m.aplicar(.empieza(.manosLibres))
        #expect(await esperar { registro.pedidos.last == .requestMicPermission })
        #expect(m.fase == .aviso(Textos.dictadoPideMicro))
        m.aplicar(.empieza(.manosLibres))
        #expect(m.fase == .aviso(Textos.dictadoPideMicro))
        try await Task.sleep(for: .milliseconds(200))
        #expect(a.accepted == 1)
    }

    /// While the words are on their way another press neither starts a second take nor breaks the first.
    @Test func oneTakeAtATime() async throws {
        let registro = Registro()
        let (m, e) = modelo(try await agente("una", registro))
        m.aplicar(.empieza(.manosLibres))
        m.aplicar(.termina)
        m.aplicar(.empieza(.hastaCallar))
        #expect(await esperar { m.fase == .reposo })
        #expect(e.hechas.map(\.texto) == ["una"])
        #expect(registro.pedidos.filter { if case .captureStart = $0 { true } else { false } }.count == 1)
    }

    @Test func theSilenceIsRememberedAndBounded() {
        let d = UserDefaults(suiteName: "fogar-t-\(UUID().uuidString)")!
        let m = DictadoSistema(defaults: d)
        #expect(!m.encendido && m.silencio == 1500)
        m.esperarSilencio(9)
        #expect(m.silencio == 1500)
        m.esperarSilencio(3000)
        #expect(DictadoSistema(defaults: d).silencio == 3000)
    }
}
