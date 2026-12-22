import AppKit
import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A dictation from any app over a real socket, against a scripted agent.
@Suite struct TomaSistemaTests {
    private func toma(_ agent: FakeAgent, _ modo: ModoDictado = .manosLibres,
                      _ f: @escaping (TomaSistema.Suceso) -> Void) -> TomaSistema {
        TomaSistema(modo, silencio: 2000, socketPath: agent.path, verificacion: .rutaYUsuario, alPasar: f)
    }

    private func agente(_ registro: Registro, _ responde: @escaping @Sendable (WireRequest) -> [WireResponse]?) throws -> FakeAgent {
        let base = agenteConversacion(Registro())
        return try FakeAgent { req in
            registro.anotar(req)
            return responde(req) ?? base(req)
        }
    }

    @Test func theTextComesBackOnceAndOnlyToTheTake() async throws {
        let registro = Registro()
        let agent = try agente(registro) { req in
            switch req {
            case .captureStart: [.conversation(vista(activity: .recording)), .captureStarted, .captureLevel(WireCaptureLevel(level: 90))]
            case .captureEnd: [.captureEnded, .conversation(vista(activity: .transcribing)), .dictated(WireDictated(text: "pon la serie", partial: false))]
            default: nil
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos == [.abriendo, .abierta, .nivel(90)] })
        t.terminar()
        #expect(await esperar { sucesos.count == 4 })
        #expect(sucesos == [.abriendo, .abierta, .nivel(90), .texto("pon la serie", parcial: false)])
        #expect(registro.pedidos.contains(.captureStart(WireCaptureStart(gesture: .toggle, mode: .handsFree, then: .deliver))))
        #expect(registro.pedidos.last == .captureEnd(WireCaptureEnd(then: .deliver)))
    }

    /// A key released while the microphone opens still ends the take.
    @Test func anEndWhileOpeningIsNotLost() async throws {
        let agent = try FakeAgent(pausa: { if case .captureStart = $0 { .milliseconds(400) } else { nil } }) { [base = agenteConversacion(Registro())] req in
            guard case .captureEnd = req else { return base(req) }
            return [.captureEnded, .dictated(WireDictated(text: "ya", partial: false))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .mantener) { sucesos.append($0) }
        t.empezar()
        try await Task.sleep(for: .milliseconds(200))
        #expect(sucesos == [.abriendo])
        t.terminar()
        #expect(await esperar { sucesos == [.abriendo, .abierta, .texto("ya", parcial: false)] })
    }

    /// Fn on its own way to something else.
    @Test func aTapIsNotADictation() async throws {
        let agent = try agente(Registro()) { req in
            guard case .captureEnd = req else { return nil }
            return [.captureEnded, .dictated(WireDictated(text: "", partial: false))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .mantener) { sucesos.append($0) }
        t.empezar(espera: .milliseconds(150))
        t.terminar()
        #expect(await esperar { sucesos == [.texto("", parcial: false)] })
        #expect(agent.accepted == 0, "a tap opens nothing")
    }

    @Test func theAgentEndsItOnSilence() async throws {
        let registro = Registro()
        let agent = try agente(registro) { req in
            guard case .captureStart = req else { return nil }
            return [.captureStarted, .conversation(vista(activity: .transcribing)), .dictated(WireDictated(text: "hola", partial: true))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .hastaCallar) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos == [.abriendo, .abierta, .transcribiendo, .texto("hola", parcial: true)] })
        #expect(registro.pedidos.contains(
            .captureStart(WireCaptureStart(gesture: .toggle, mode: .auto(WireAutoMode(silence_ms: 2000)), then: .deliver))))
    }

    @Test func refusalsAndLossesAreSaidOnce() async throws {
        let ocupado = try agente(Registro()) { req in
            guard case .captureStart = req else { return nil }
            return [.captureRefused(WireCaptureRefused(reason: .busy))]
        }
        let base = agenteConversacion(Registro())
        let caido = try FakeAgent(cerrarTras: { if case .captureStart = $0 { true } else { false } }, base)
        try await Task.sleep(for: .milliseconds(200))
        for (agent, texto) in [(ocupado, Textos.rechazoToma(.busy)), (caido, Textos.dictadoPerdido)] {
            var sucesos: [TomaSistema.Suceso] = []
            let t = toma(agent) { sucesos.append($0) }
            t.empezar()
            #expect(await esperar { sucesos.last == .fallo(texto) })
            #expect(sucesos.filter { if case .fallo = $0 { true } else { false } }.count == 1)
        }
    }

    /// Never asked: the system's question goes on the take's own connection.
    @Test func theFirstTimeTheMicrophoneIsAskedFor() async throws {
        let registro = Registro()
        let agent = try agente(registro) { req in
            guard case .captureStart = req else { return nil }
            return [.captureRefused(WireCaptureRefused(reason: .permissionNotDetermined))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { registro.pedidos.last == .requestMicPermission })
        #expect(sucesos == [.abriendo, .fallo(Textos.dictadoPideMicro)])
    }

    @Test func aCancelledTakeSaysNothingMore() async throws {
        let registro = Registro()
        let agent = try agente(registro) { req in
            switch req {
            case .captureEnd(let e): e.then == .discard ? [.captureEnded, .dictated(WireDictated(text: "tarde", partial: false))] : [.captureEnded]
            default: nil
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos.contains(.abierta) })
        t.terminar()
        #expect(await esperar { registro.pedidos.last == .captureEnd(WireCaptureEnd(then: .deliver)) })
        t.cancelar()
        // Told to the agent, which would stay busy with it otherwise.
        #expect(await esperar { registro.pedidos.last == .captureEnd(WireCaptureEnd(then: .discard)) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(sucesos == [.abriendo, .abierta])
    }
}

@Suite struct PegadoTests {
    @Test func whatIsPastedNeverRunsACommand() {
        #expect(Pegado.limpio("  rm -rf\n\u{1B}[2J hola\r\n") == "rm -rf [2J hola")
        #expect(Pegado.limpio("¿qué tal, señor?") == "¿qué tal, señor?")
        #expect(Pegado.limpio("\n\t ").isEmpty)
    }

    /// Without an app to paste in it stays on the clipboard, marked for the clipboard managers.
    @Test func withoutItsAppItIsOnlyCopied() {
        let p = NSPasteboard(name: NSPasteboard.Name("fogar-t-\(UUID().uuidString)"))
        defer { p.releaseGlobally() }
        #expect(Pegado.entregar("hola", en: nil, portapapeles: p) == .oculto)
        #expect(p.string(forType: .string) == "hola")
        #expect(p.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
    }

    @Test func twoDictationsInARowAreNotGlued() {
        #expect(Pegado.pideEspacio(antes: ".", seguido: false) && Pegado.pideEspacio(antes: nil, seguido: true))
        for antes in ["", " ", "\n", "\u{A0}", "(", "¿"] { #expect(!Pegado.pideEspacio(antes: antes, seguido: true)) }
        #expect(!Pegado.pideEspacio(antes: nil, seguido: false))
    }

    @Test func theLayoutHasAV() { #expect(AtajoDictado.tecla(de: "V") != nil) }
}
