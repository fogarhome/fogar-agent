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
        #expect(await esperar { sucesos == [.nivel(90)] })
        t.terminar()
        #expect(await esperar { sucesos.count == 2 })
        #expect(sucesos == [.nivel(90), .texto("pon la serie", parcial: false)])
        #expect(registro.pedidos.contains(.captureStart(WireCaptureStart(gesture: .toggle, mode: .handsFree, then: .deliver))))
        #expect(registro.pedidos.last == .captureEnd(WireCaptureEnd(then: .deliver)))
    }

    /// A key released before the microphone opened still ends the take.
    @Test func anEndBeforeTheStartIsNotLost() async throws {
        let agent = try agente(Registro()) { req in
            guard case .captureEnd = req else { return nil }
            return [.captureEnded, .dictated(WireDictated(text: "", partial: false))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .mantener) { sucesos.append($0) }
        t.empezar()
        t.terminar()
        #expect(await esperar { sucesos == [.texto("", parcial: false)] })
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
        #expect(await esperar { sucesos == [.transcribiendo, .texto("hola", parcial: true)] })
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
            #expect(await esperar { !sucesos.isEmpty })
            #expect(sucesos == [.fallo(texto)])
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
        #expect(sucesos == [.fallo(Textos.dictadoPideMicro)])
    }

    @Test func aCancelledTakeSaysNothingMore() async throws {
        let agent = try agente(Registro()) { _ in nil }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent) { sucesos.append($0) }
        t.empezar()
        try await Task.sleep(for: .milliseconds(200))
        t.cancelar()
        try await Task.sleep(for: .milliseconds(300))
        #expect(sucesos.isEmpty)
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
        #expect(!Pegado.entregar("hola", en: nil, portapapeles: p))
        #expect(p.string(forType: .string) == "hola")
        #expect(p.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
    }

    @Test func theLayoutHasAV() { #expect(AtajoDictado.tecla(de: "V") != nil) }
}
