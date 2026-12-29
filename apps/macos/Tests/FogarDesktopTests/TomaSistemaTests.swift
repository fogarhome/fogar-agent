import AppKit
import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A dictation from any app over a real socket, against a scripted agent.
@Suite struct TomaSistemaTests {
    private func toma(_ agent: FakeAgent, _ modo: ModoDictado = .manosLibres,
                      _ f: @escaping (TomaSistema.Suceso) -> Void) -> TomaSistema {
        TomaSistema(modo, silencio: 2000, reserva: ReservaToma(socketPath: agent.path, verificacion: .rutaYUsuario), alPasar: f)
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
            case .captureEnd: [.captureEnded, .conversation(vista(activity: .transcribing)), .dictated(WireDictated(text: "pon la serie", partial: false, incomplete: nil))]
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
            return [.captureEnded, .dictated(WireDictated(text: "ya", partial: false, incomplete: nil))]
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

    /// The agent closes on a request with another one behind it («no ha contestado a tiempo»).
    @Test func theMicrophoneIsAskedForOnlyOnceSubscribed() async throws {
        let registro = Registro()
        let agent = try agente(registro) { if case .subscribeConversation = $0 { [] } else { nil } }
        try await Task.sleep(for: .milliseconds(200))
        let t = toma(agent) { _ in }
        t.empezar()
        #expect(await esperar { registro.pedidos.last == .subscribeConversation })
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.pedidos.last == .subscribeConversation)
        t.cancelar()
    }

    /// The connection is ready before the shortcut, and another one after each take.
    @Test func aReadyConnectionIsUsedAndReplaced() async throws {
        let registro = Registro()
        let agent = try agente(registro) { req in
            guard case .captureEnd = req else { return nil }
            return [.captureEnded, .dictated(WireDictated(text: "ya", partial: false, incomplete: nil))]
        }
        try await Task.sleep(for: .milliseconds(200))
        let reserva = ReservaToma(socketPath: agent.path, verificacion: .rutaYUsuario)
        reserva.activar()
        for n in 1...2 {
            #expect(await esperar { registro.pedidos.filter { $0 == .subscribeConversation }.count == n })
            #expect(!registro.pedidos.dropFirst(registro.pedidos.count - 2).contains { if case .captureStart = $0 { true } else { false } })
            reserva.activar() // One is enough.
            var sucesos: [TomaSistema.Suceso] = []
            let t = TomaSistema(.manosLibres, silencio: 2000, reserva: reserva) { sucesos.append($0) }
            t.empezar()
            #expect(await esperar { sucesos == [.abriendo, .abierta] })
            reserva.activar() // Not another one while it lasts.
            try await Task.sleep(for: .milliseconds(100))
            #expect(agent.accepted == n)
            t.terminar()
            #expect(await esperar { sucesos.last == .texto("ya", parcial: false) })
        }
        #expect(await esperar { agent.accepted == 3 })
        reserva.desactivar()
    }

    /// The agent started again: the ready one is dead, and the take opens its own.
    @Test func aDeadReadyConnectionIsNotUsed() async throws {
        let reserva: ReservaToma
        let base = agenteConversacion(Registro())
        let agent = try FakeAgent(cerrarTras: { [veces = Registro()] req in
            guard case .subscribeConversation = req else { return false }
            veces.anotar(req)
            return veces.pedidos.count == 1
        }, base)
        try await Task.sleep(for: .milliseconds(200))
        reserva = ReservaToma(socketPath: agent.path, verificacion: .rutaYUsuario)
        reserva.activar()
        #expect(await esperar { reserva.lista?.cerrada == true })
        var sucesos: [TomaSistema.Suceso] = []
        let t = TomaSistema(.manosLibres, silencio: 2000, reserva: reserva) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos == [.abriendo, .abierta] })
        #expect(agent.accepted == 2)
        reserva.desactivar()
        t.cancelar()
    }

    /// Fn on its own way to something else.
    @Test func aTapIsNotADictation() async throws {
        let agent = try agente(Registro()) { req in
            guard case .captureEnd = req else { return nil }
            return [.captureEnded, .dictated(WireDictated(text: "", partial: false, incomplete: nil))]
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
            return [.captureStarted, .conversation(vista(activity: .transcribing)), .dictated(WireDictated(text: "hola", partial: true, incomplete: nil))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .hastaCallar) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos == [.abriendo, .abierta, .transcribiendo, .texto("hola", parcial: true)] })
        #expect(registro.pedidos.contains(
            .captureStart(WireCaptureStart(gesture: .toggle, mode: .auto(WireAutoMode(silence_ms: 2000)), then: .deliver))))
    }

    /// IPC v23: the activity can come in a patch's `head`; the take needs no base to read it.
    @Test func theAgentEndsItOnSilenceInAPatch() async throws {
        let agent = try agente(Registro()) { req in
            guard case .captureStart = req else { return nil }
            let fin = WireConversationPatch(seq: 9, head: vista(activity: .transcribing), drop: 0, keep: 0,
                                            append: nil, tail: [], count: 0)
            return [.captureStarted, .conversationPatch(fin), .dictated(WireDictated(text: "hola", partial: true, incomplete: nil))]
        }
        try await Task.sleep(for: .milliseconds(200))
        var sucesos: [TomaSistema.Suceso] = []
        let t = toma(agent, .hastaCallar) { sucesos.append($0) }
        t.empezar()
        #expect(await esperar { sucesos == [.abriendo, .abierta, .transcribiendo, .texto("hola", parcial: true)] })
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
            case .captureEnd(let e): e.then == .discard ? [.captureEnded, .dictated(WireDictated(text: "tarde", partial: false, incomplete: nil))] : [.captureEnded]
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
        #expect(Pegado.enUnaLinea(Pegado.limpio("  rm -rf\n\n\u{1B}[2J hola\r\n")) == "rm -rf [2J hola")
        #expect(["com.apple.Terminal", "dev.warp.Warp-Stable", "com.microsoft.VSCode", "dev.kiro.desktop"].allSatisfy(Pegado.tieneTerminal))
        #expect(!["com.anthropic.claudefordesktop", "com.apple.Notes"].contains(where: Pegado.tieneTerminal))
        #expect(Pegado.limpio("¿qué tal, señor?") == "¿qué tal, señor?")
        #expect(Pegado.limpio("\n\t ").isEmpty)
    }

    @Test func aDictatedListKeepsItsLines() {
        #expect(Pegado.limpio("Compra:\r\n1. Pan \n2.\u{7}Leche\n\n\n\nY ya\n") == "Compra:\n1. Pan\n2. Leche\n\nY ya")
    }

    /// The panel's y grows down, the screen's up.
    @Test func onlyTheCloseButtonTakesTheClick() {
        let ventana = CGRect(x: 100, y: 50, width: 460, height: 210), zona = CGRect(x: 400, y: 120, width: 28, height: 28)
        #expect(PanelDictado.toca(CGPoint(x: 510, y: 130), zona, en: ventana))
        #expect(!PanelDictado.toca(CGPoint(x: 510, y: 180), zona, en: ventana))
        #expect(!PanelDictado.toca(CGPoint(x: 510, y: 130), .zero, en: ventana))
    }

    /// Without an app to paste in it stays on the clipboard, marked for the clipboard managers.
    @Test func withoutItsAppItIsOnlyCopied() {
        let p = NSPasteboard(name: NSPasteboard.Name("fogar-t-\(UUID().uuidString)"))
        defer { p.releaseGlobally() }
        #expect(Pegado.entregar("hola", en: nil, portapapeles: p) == .oculto)
        #expect(p.string(forType: .string) == "hola")
        #expect(p.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
    }

    /// #127: words missing are only copied, whatever is in front.
    @Test func wordsMissingAreOnlyCopied() {
        let p = NSPasteboard(name: NSPasteboard.Name("fogar-t-\(UUID().uuidString)"))
        defer { p.releaseGlobally() }
        guard let delante = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        // `oculto` when the Mac that runs this has a password field open.
        #expect([.copiado, .oculto].contains(Pegado.entregar("hola", en: delante, seguido: true, pegar: false, portapapeles: p)))
        #expect(p.string(forType: .string) == "hola")
    }

    @Test func twoDictationsInARowAreNotGlued() {
        #expect(Pegado.pideEspacio(antes: ".", seguido: false) && Pegado.pideEspacio(antes: nil, seguido: true))
        for antes in ["", " ", "\n", "\u{A0}", "(", "¿"] { #expect(!Pegado.pideEspacio(antes: antes, seguido: true)) }
        #expect(!Pegado.pideEspacio(antes: nil, seguido: false))
    }

    @Test func theLayoutHasAV() { #expect(AtajoDictado.tecla(de: "V") != nil) }
}
