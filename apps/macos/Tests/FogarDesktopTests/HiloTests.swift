import AppKit
import FogarWire
import SwiftUI
import Testing
@testable import FogarDesktop

/// Where the open chat stands, in a real window that is never shown (tests run while someone uses the Mac): at its last message whatever history it has,
/// and still while the person reads further up.
@Suite(.serialized, .sinCompetir) struct HiloEnSuSitio {
    /// History «1»…«n» of which the view has the last `enVista`; the rest comes in pages of 20.
    nonisolated static func entradas(_ n: ClosedRange<Int>) -> [WireEntry] {
        n.map { pasado("\($0)") }
    }

    final class Escena {
        let link: ConversationLink
        let conv: Conversacion
        let ventana: NSWindow
        let agente: FakeAgent

        init(total: Int, enVista: Int) async throws {
            let vistaInicial: @Sendable (Int, [WireEntry]) -> WireConversation = { total, mas in
                let desde = max(1, total - enVista + 1)
                return vista(entradas: (total > 0 ? entradas(desde...total) : []) + mas, masAntiguos: desde > 1,
                             desde: total > 0 ? "\(desde)" : nil)
            }
            let registro = Registro()
            let base = agenteConversacion(registro, inicial: vista(id: "otra"))
            // A page takes a moment, so a test can look at the thread before it lands.
            agente = try FakeAgent(pausa: { if case .loadOlder = $0 { .milliseconds(400) } else { nil } }) { req in
                registro.anotar(req)
                let abierta = registro.pedidos.reversed().lazy.compactMap { if case .openConversation(let o) = $0 { o.id } else { nil } }.first ?? ""
                switch req {
                case .openConversation(let o) where o.id == "corta":
                    return [.conversationOpened, .conversation(vista(entradas: entradas(49...50), id: "corta", masAntiguos: true, desde: "49"))]
                case .openConversation: return [.conversationOpened, .conversation(vistaInicial(total, []))]
                case .loadOlder(let l):
                    let hasta = Int(l.before ?? "") ?? 1, desde = max(1, hasta - 20)
                    return [.olderPage(WireOlderPage(conversation: abierta, entries: entradas(desde...(hasta - 1)),
                                                     has_more: desde > 1, next: "\(desde)"))]
                // Another device writes / this one does.
                case .cancelTurn:
                    return [.turnCancelSent, .conversation(vistaInicial(total, [.message(mensaje("de otro", mio: false, de: "Cocina"))]))]
                case .sendText:
                    return [.textAccepted, .conversation(vistaInicial(total, [.message(mensaje("mío"))]))]
                default: return base(req)
                }
            }
            (link, conv) = try await conectar(agente)
            ventana = NSWindow(contentRect: .init(x: 60, y: 60, width: 760, height: 560), styleMask: [.borderless],
                               backing: .buffered, defer: false)
            ventana.isReleasedWhenClosed = false
            ventana.contentView = NSHostingView(rootView: Raiz(conv: conv).environment(conv))
            await conv.abrir("c1")
            #expect(await esperar { conv.vista?.id == "c1" })
            await reposo()
        }

        struct Raiz: View {
            let conv: Conversacion
            var body: some View { Hilo(vista: conv.vista).frame(width: 760, height: 560) }
        }

        func cerrar() { link.stop() }

        /// Pages asked for and laid out.
        func reposo() async {
            var antes = -1
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if !conv.cargandoAntiguos, conv.anteriores.count == antes { return }
                antes = conv.anteriores.count
            }
        }

        var scroll: NSScrollView {
            func busca(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(busca) }
            return busca(ventana.contentView!).max { $0.frame.height < $1.frame.height }!
        }
        /// Points of thread below what is on screen.
        var falta: CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY }

        /// As the person's own scrolling does (AppKit's notification for it), until it is there:
        /// rows not measured yet change the height as they come into sight.
        func subir(a y: CGFloat) async {
            let previas = conv.anteriores.count
            for _ in 0..<10 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                try? await Task.sleep(for: .milliseconds(60))
                if abs(scroll.contentView.bounds.minY - y) < 1 || conv.anteriores.count != previas { return }
            }
        }
    }

    /// Short with older pages (it loads them until the window is full), long, whole and empty.
    @Test(arguments: [(50, 2), (90, 30), (4, 4), (0, 0), (30, 9)])
    func seAbreEnElUltimoMensaje(total: Int, enVista: Int) async throws {
        let e = try await Escena(total: total, enVista: enVista)
        defer { e.cerrar() }
        #expect(abs(e.falta) <= 2)
    }

    /// From a chat read further up to a short one.
    @Test func otroChatNoHeredaElSitio() async throws {
        let e = try await Escena(total: 90, enVista: 30)
        defer { e.cerrar() }
        await e.subir(a: 200)
        await e.reposo()
        await e.conv.abrir("corta")
        #expect(await esperar { e.conv.vista?.id == "corta" })
        await e.reposo()
        #expect(abs(e.falta) <= 2)
    }

    @Test func leerArribaConservaElSitio() async throws {
        let e = try await Escena(total: 90, enVista: 30)
        defer { e.cerrar() }
        // Twice: each climb to the top brings one page, and the row being read stays where it was.
        for paginas in 1...2 {
            await e.subir(a: 0)
            let falta = e.falta
            #expect(await esperar { e.conv.anteriores.count >= 20 * paginas })
            await e.reposo()
            #expect(e.conv.anteriores.count == 20 * paginas)
            // It moves up by the spinner's room and what the heights not measured yet were off by; a
            // page is ~950 pt.
            #expect(abs(e.falta - falta) < 120, "before \(falta), after \(e.falta)")
        }
        await e.subir(a: e.scroll.documentView!.frame.height / 2)
        await e.reposo()
        let y = e.scroll.contentView.bounds.minY
        _ = try await e.link.pedir(.cancelTurn) // a message from another device
        #expect(await esperar { e.conv.vista?.entries.count == 31 })
        await e.reposo()
        #expect(abs(e.scroll.contentView.bounds.minY - y) < 4, "a new message leaves the reader alone")
        _ = try await e.link.pedir(.sendText(WireSendText(text: "mío", interrupt: false)))
        #expect(await esperar { if case .message(let m)? = e.conv.vista?.entries.last { m.mine } else { false } })
        await e.reposo()
        #expect(abs(e.falta) <= 2, "one's own message is shown")
    }
}
