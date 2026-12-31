import AppKit
import FogarWire
import SwiftUI

/// Conversación: the conversations with Fogar, like Claude or Gemini. The list on the left
/// («Nueva», «en marcha»), the open one on the right: a text box with a microphone (dictation:
/// the agent transcribes each take through the gateway), each message with where it stands (pending, from another
/// device, not sent), the reply as it arrives, what Fogar is doing meanwhile, and a way to cancel,
/// to send now («Enviar ya») and to withdraw a pending message («Quitar»). Everything on screen is
/// the agent's view, plus the older entries already shown (in memory only); nothing is logged.
struct ConversacionView: View {
    @Environment(Conversacion.self) private var conv
    @Environment(AgentLink.self) private var link
    @Environment(\.ventanaVisible) private var ventanaVisible
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @Environment(Avisos.self) private var avisos
    @Environment(\.colorScheme) private var esquema
    @FocusState private var cajaEnfocada: Bool
    @State private var aparecida = false
    /// A file is being dragged over the chat.
    @State private var sueltan = false

    var body: some View {
        let _ = cuerpo("ConversacionView")
        columnas
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: nav.columna)
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: nav.listaEncima)
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Closed, the keyboard goes back to the file; one that cannot take it leaves it to the box.
        .onChange(of: conv.visor.vuelta) {
            Task {
                try? await Task.sleep(for: .milliseconds(80))
                // Without keyboard navigation no button takes it, and it would go to the list of chats.
                if let w = conv.ventana, w.firstResponder === w || !NSApp.isFullKeyboardAccessEnabled,
                   !NSWorkspace.shared.isVoiceOverEnabled { cajaEnfocada = true }
            }
        }
        .navigationTitle("Chats")
        // Another account, or the gateway back (it may have been updated).
        .task(id: Sesion(cuenta: conv.cuenta, listo: link.state.status?.phase == .ready)) {
            if link.state.status?.phase == .ready { await conv.archivados.mirar(link.pasarela) }
        }
        .onAppear {
            aparecida = true
            conv.alEscape = { [bandeja, avisos, nav] in
                if bandeja.mostrar { bandeja.mostrar = false } else if avisos.mostrar { avisos.mostrar = false }
                else if nav.lista && nav.sinSitio { nav.listaEncima = false } else { return false }
                return true
            }
            conv.aLaVista = ventanaVisible
            // Back from Estado or Ajustes: the conversation is the same, no change says so.
            if ventanaVisible { conv.github.refrescar(conv.cabecera?.id) }
            cajaEnfocada = true
        }
        .onDisappear {
            aparecida = false
            conv.aLaVista = false
            conv.github.ocultar()
            // Never keep listening out of sight: an open take goes to the box for review.
            conv.vistaDesaparece()
            // It was over a window that shows something else now.
            if conv.visor.imagen != nil { conv.visor.quitar() }
        }
        .onChange(of: ventanaVisible) { _, v in
            conv.aLaVista = aparecida && v
            if v { conv.github.refrescar(conv.cabecera?.id) } else { conv.github.ocultar() }
        }
        // A PR merged meanwhile turns purple when its conversation is opened again, or on coming
        // back from the browser with this window in sight all along.
        .onChange(of: conv.cabecera?.id) { _, id in conv.github.refrescar(id) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if conv.aLaVista { conv.github.refrescar(conv.cabecera?.id) }
        }
        .onChange(of: conv.borradorNuevo) { cajaEnfocada = true }
        // The new field (`conv.caja`) starts without the cursor the one before had.
        .onChange(of: conv.caja) { if cajaEnfocada { Task { cajaEnfocada = true } } }
        // Esc and Return in a take only count in this window (`Conversacion.admiteTeclasDeToma`).
        .background(VentanaAccesor { conv.ventana = $0 })
        .onChange(of: conv.grabando && conv.enToma) { _, g in
            if g { AccessibilityNotification.Announcement("Grabando").post() }
        }
        // Heard as well as seen: an automatic cut, a lost phrase, a refusal.
        .onChange(of: conv.cabecera?.notice) { _, n in
            if let n { AccessibilityNotification.Announcement(Textos.aviso(n)).post() }
        }
        .onChange(of: conv.aviso) { _, a in
            if let a { AccessibilityNotification.Announcement(a).post() }
        }
        .onChange(of: ultimaRespuesta) { antes, r in
            // A file that comes later is said alone.
            let texto = r.texto == antes.texto ? nil : r.texto.map(RespuestaMarkdown.plano)
            let dicho = [texto, r.archivos == antes.archivos ? nil : r.archivos].compactMap { $0 }.filter { !$0.isEmpty }
            if !dicho.isEmpty { AccessibilityNotification.Announcement("Fogar: \(dicho.joined(separator: ". "))").post() }
        }
    }

    private struct Sesion: Equatable { let cuenta: Int, listo: Bool }

    /// The list, the chat and the document beside it.
    private var columnas: some View {
        let doc = conv.visor.documento
        return GeometryReader { g in
            let r = RepartoVisor(ancho: g.size.width, columna: nav.columna, mitad: nav.mitad, leyendo: doc != nil)
            HStack(spacing: 0) {
                if nav.columna && !r.sinSitio { lista.transition(entra(.leading)) }
                // Its new width at once, so the text wraps only once; what moves is where it is.
                centro(estrecho: doc != nil && r.chat < 640)
                    .frame(width: r.chat)
                    .modifier(Desliza(leyendo: doc != nil, desde: nav.columna && !reduce && Self.quita(g.size.width) ? RepartoVisor.lista : 0))
                if let doc {
                    PanelVisor(doc: doc)
                        .frame(width: r.panel)
                        .overlay(alignment: .leading) { Rectangle().fill(Color.veta).frame(width: 1) }
                        .overlay(alignment: .leading) { asa(r).frame(width: 9).offset(x: -4) }
                        .transition(entra(.trailing))
                }
            }
            .overlay(alignment: .leading) { if r.sinSitio && nav.listaEncima { listaEncima } }
            .onChange(of: r.sinSitio, initial: true) { _, s in nav.sinSitio = s }
        }
    }

    private var lista: some View {
        HStack(spacing: 0) {
            ListaConversaciones()
                .id(conv.cuenta) // another account: no group name half typed
                .frame(width: RepartoVisor.lista - 1)
            Rectangle().fill(Color.velo).frame(width: 1)
        }
        .background(Color.columna)
    }

    /// Asked for while a document has its room: over the chat, until a click beside it.
    private var listaEncima: some View {
        HStack(spacing: 0) {
            lista.compositingGroup().shadow(color: .black.opacity(0.35), radius: 20, x: 8)
            Color.clear.contentShape(Rectangle()).onTapGesture { nav.listaEncima = false }.accessibilityHidden(true)
        }
        .transition(entra(.leading))
    }

    private func asa(_ r: RepartoVisor) -> some View {
        Asa(ancho: r.panel, maximo: max(RepartoVisor.panelMin, r.libre - RepartoVisor.chatMin)) { w in
            conv.visor.alMover?(nil)
            nav.mitad = w.map { r.mitad(panel: $0) } ?? 0.5
        }
    }

    /// A document in a window this wide leaves no room for the list.
    private static func quita(_ ancho: CGFloat) -> Bool { RepartoVisor(ancho: ancho, columna: true, mitad: 0.5, leyendo: true).sinSitio }

    private func entra(_ lado: Edge) -> AnyTransition {
        reduce ? .opacity.animation(.easeOut(duration: Medida.rapido)) : .move(edge: lado).animation(.easeOut(duration: Medida.base))
    }

    /// The open conversation and the box; in a new one, the box in the middle under the question.
    private func centro(estrecho: Bool) -> some View {
        let listo = link.state.status?.phase == .ready
        let nueva = conv.sinEmpezar
        let trabaja = conv.vivo && listo && conv.trabajando(permisos: bandeja.pendientes)
        return VStack(spacing: 0) {
            CabeceraChat(estrecho: estrecho)
            if nueva {
                Spacer(minLength: 0)
                Text("¿Qué hacemos?").titularFogar(32)
                    .frame(maxWidth: Self.anchoNueva, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 60) // the line's loop
                    .padding(.bottom, 14)
            } else {
                // It reads the view itself: this body must not run on every token.
                Hilo()
                    .environment(\.esperaPermiso, conv.cabecera?.id != nil && bandeja.pendientes.contains { $0.conversation == conv.cabecera?.id })
            }
            Composicion(listo: listo, trabaja: trabaja, nueva: nueva, cajaEnfocada: $cajaEnfocada)
                .frame(maxWidth: nueva ? Self.anchoNueva : .infinity)
                .padding(.horizontal, 28)
                .padding(.bottom, nueva ? 18 : 12)
                .padding(.top, 8)
                .layoutPriority(1) // short of room, the thread gives way, not the text being written
            if nueva {
                ElegirAgente()
                    .frame(maxWidth: Self.anchoNueva, alignment: .leading)
                    .padding(.horizontal, 28)
                Spacer(minLength: 0)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The embers under the box while Fogar works. Still: only its opacity moves.
        .background(alignment: .bottom) {
            // Embers are dark: on paper they would be a stain, so there it is only the flame's light.
            EllipticalGradient(colors: esquema == .dark ? [.ascua.opacity(0.34), .rescoldo.opacity(0.22), .clear]
                                   : [.llama.opacity(0.2), .llama.opacity(0.08), .clear],
                               center: .bottom, endRadiusFraction: 1)
                .frame(height: 260)
                .opacity(trabaja ? 1 : 0)
                .animation(.easeInOut(duration: 0.8), value: trabaja)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Under the embers, which show on it.
        .backgroundPreferenceValue(MarcoCaja.self) { caja in
            GeometryReader { g in
                if let caja, let tierra = TrazoChat(ancho: g.size.width, caja: g[caja], nueva: nueva).tierra(alto: g.size.height) {
                    Path(tierra).fill(Color.columna)
                }
            }
        }
        .overlayPreferenceValue(MarcoCaja.self) { caja in
            GeometryReader { g in
                if let caja {
                    let permisos = bandeja.pendientes.filter { $0.conversation == conv.cabecera?.id && conv.cabecera?.id != nil }
                    LineaChat(trazo: TrazoChat(ancho: g.size.width, caja: g[caja], puertas: permisos.count,
                                               rota: !(conv.vivo && listo) && conv.link.enlace != .buscando, nueva: nueva),
                              trabaja: trabaja, foco: cajaEnfocada)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay { if sueltan { SueltaAqui().transition(.opacity) } }
        .overlay { ZonaSuelta(activa: conv.puedeAdjuntar, sobre: $sueltan) { conv.adjuntar($0) }.accessibilityHidden(true) }
        .animation(.easeOut(duration: Medida.rapido), value: sueltan)
    }

    private static let anchoNueva: CGFloat = 680

    /// The last finished reply (VoiceOver reads it once, when it is complete) and its files.
    private var ultimaRespuesta: Dicha {
        // While it loads, what is on screen is from before: not news.
        conv.cabecera?.state == .ready ? Dicha(texto: conv.resumen.ultimaHecha, archivos: conv.resumen.ultimosArchivos) : Dicha()
    }

    private struct Dicha: Equatable { var texto, archivos: String? }
}

/// The chat goes with its list as a document takes its room, or gives it back: at the same pace.
private struct Desliza: ViewModifier {
    let leyendo: Bool
    let desde: CGFloat

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: CGFloat(0), trigger: leyendo) { c, x in c.offset(x: x) } keyframes: { _ in
            MoveKeyframe(leyendo ? desde : -desde)
            LinearKeyframe(0, duration: Medida.base, timingCurve: .easeOut)
        }
    }
}

/// The open chat's name, in the band at the top. With the list hidden, also how to bring
/// it back and start another chat.
private struct CabeceraChat: View {
    let estrecho: Bool
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let _ = cuerpo("CabeceraChat")
        let id = conv.cabecera?.id
        let conLista = nav.columna && !nav.sinSitio
        HStack(spacing: 6) {
            if !conLista {
                BotonColumna()
                BotonNueva()
            }
            if let id {
                // Not in the list: it is still loading, or this chat is older than what it brings.
                let c = conv.lista.first { $0.id == id } ?? conv.archivados.filas?.first { $0.id == id }
                let titulo = c.map { Textos.tituloConversacion($0, primerMensaje: conv.primerMensaje) }
                    ?? conv.primerMensaje.map { Textos.recorte($0) } ?? "Conversación"
                Text(titulo)
                    .font(Tipo.texto(15, peso: 650)).foregroundStyle(Color.hueso)
                    .lineLimit(1)
                    .padding(.leading, conLista ? 0 : 8)
                    .layoutPriority(1)
                    .help(titulo)
                    .accessibilityAddTraits(.isHeader)
                if !estrecho, let c, case let datos = Textos.datosChat(c, aparato: c.device, agente: c.agent), !datos.isEmpty {
                    Text(datos).meta().lineLimit(1).padding(.leading, 4)
                        .layoutPriority(1) // a long title shares the room instead of eating it
                        .help(datos)
                }
            }
            Spacer(minLength: 12)
            // An image over the window has its own: each opens one popover, not two.
            if conv.visor.imagen == nil { PildorasVentana(compacta: estrecho) }
        }
        .padding(.leading, conLista ? 28 : 14)
        .padding(.trailing, 20)
        .frame(height: RootView.cabecera)
        .background(ArrastraVentana())
    }
}

// MARK: El hilo

/// The messages and Fogar's turns, newest at the bottom, in a reading column. Follows new text
/// only while the person is at the bottom: scrolled up to read, it stays put. Tokens scroll
/// without animation. Above the agent's view, the older entries this app kept (`anteriores`);
/// scrolled up to the top, the page before loads by itself while there are more.
struct Hilo: View {
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var sitio = SitioHilo()
    /// What was on screen before this update (`nil`: nothing yet).
    @State private var antes: Pantalla?

    private struct Subida: Equatable {
        let clave: String
        let arriba: Bool
    }

    struct Pantalla: Equatable {
        let id: String?
        let cargada: Bool
    }

    /// A row that arrives while the person looks on moves in; a history that lands, or another
    /// conversation, is just there.
    static func anima(de antes: Pantalla?, a ahora: Pantalla) -> Bool {
        guard let antes, antes.cargada else { return false }
        return antes.id == ahora.id || (antes.id == nil && ahora.cargada)
    }

    var body: some View {
        let _ = cuerpo("Hilo")
        let vista = conv.vista
        let entradas = vista?.entries ?? []
        let anteriores = conv.anteriores
        // Pending messages wait over the box (`Pendientes`), not here; each row keeps its index in
        // the view as its id, so one delivered takes its place without renaming the rows after it.
        let visibles = entradas.enumerated().filter { !Conversacion.esPendiente($0.element) }
        let recibos = Recibo.repartir(conv.recibos.filter { $0.permiso.conversation == vista?.id },
                                      en: anteriores + visibles.map(\.element))
        // An empty one is not here: it is a new chat (`Conversacion.sinEmpezar`).
        let vacio = visibles.isEmpty && anteriores.isEmpty
        let estado = vista?.state ?? .ready
        let pantalla = Pantalla(id: vista?.id, cargada: estado == .ready)
        let anima = Self.anima(de: antes, a: pantalla)
        ScrollViewReader { proxy in
            ScrollView {
                // Rhythm: a reply sits 14 under its question; the next question opens 36 below.
                LazyVStack(alignment: .leading, spacing: 14) {
                    if vacio {
                        switch estado {
                        case .ready: EmptyView()
                        // Its own per conversation: each waits its moment before showing.
                        case .loading: CargandoHilo().containerRelativeFrame(.vertical).id("carga-\(vista?.id ?? "")")
                        case .failed: EmptyView()
                        }
                    }
                    if conv.hayMasAntiguos {
                        // On screen (the top of the history): the page before loads, as in any chat.
                        // The spinner exists only while a page loads (an idle one would keep animating).
                        ZStack {
                            if conv.cargandoAntiguos {
                                ProgressView()
                                    .controlSize(.small)
                                    .accessibilityLabel("Cargando mensajes anteriores")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 16)
                        // One page a climb: the row stays built while a page lands, so it asks again only
                        // if the top is still in sight once the thread has settled around it.
                        .task(id: Subida(clave: conv.claveAntiguos, arriba: sitio.arriba)) {
                            guard sitio.arriba, (try? await Task.sleep(for: .milliseconds(150))) != nil,
                                  sitio.arriba else { return }
                            conv.verMasAntiguosAhora()
                        }
                    }
                    // By position: history entries have no id of their own. The kept ones count
                    // back from the view's first (…, -2, -1), so a page added on top or an entry
                    // added below never renames a row.
                    // Older pages: the agent only plays replies of its own view (no «Escuchar»).
                    // The loop's ids are the rows' own: counted from 0 they would be the view's rows too,
                    // and the thread went to the wrong one.
                    ForEach(Array(zip(-anteriores.count..<0, anteriores)), id: \.0) { n, e in
                        let i = n + anteriores.count
                        conRecibos(recibos[i]) { Entrada(entrada: e) }.id(n)
                            .padding(.top, i > 0 && Self.abre(e, tras: anteriores[i - 1]) ? 22 : 0)
                    }
                    ForEach(Array(visibles.enumerated()), id: \.element.offset) { k, par in
                        let (i, e) = par
                        let previa = k > 0 ? visibles[k - 1].element : anteriores.last
                        conRecibos(recibos[anteriores.count + k]) { fila(e, en: i, de: entradas) }.id(i)
                            .padding(.top, previa.map { Self.abre(e, tras: $0) } ?? false ? 22 : 0)
                            .transition(reduce ? .opacity : .opacity.combined(with: .offset(y: 10)))
                    }
                    ForEach(recibos[anteriores.count + visibles.count] ?? [], id: \.id) { TarjetaPermiso(permiso: $0) }
                    if estado == .failed {
                        HiloFallido(visto: !vacio).padding(.top, vacio ? 96 : 0)
                    }
                }
                .background(SitioHilo.Sonda(sitio: sitio))
                .environment(sitio)
                .padding(.horizontal, 28)
                .padding(.top, 28)
                .padding(.bottom, 27)
                // The thread fills the window (Sito, 2026-12-22): no fixed column, only the margins.
                .frame(maxWidth: .infinity)
                .animation(!anima ? nil : reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.45, dampingFraction: 0.86),
                           value: visibles.count)
            }
            .defaultScrollAnchor(.bottom)
            .scrollIndicators(.automatic)
            // The text fades out before the box instead of being cut by it.
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 20)
                }
            }
            .overlay(alignment: .bottom) {
                if !sitio.alFinal {
                    Button { sitio.irAlFinal(animado: !reduce) } label: { Label("Ir al final", systemImage: "arrow.down") }
                        .buttonStyle(BotonIcono())
                        .background(Circle().fill(Color.piedra))
                        .overlay { Circle().strokeBorder(Color.bordeControl, lineWidth: 1) }
                        .help("Ir al final")
                        .padding(.bottom, 4)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: Medida.rapido), value: sitio.alFinal)
            // `SitioHilo` keeps the end in sight as the thread grows. What I have just written (queued
            // or not) is shown also from further up; anyone else's leaves a reader where they are.
            .onChange(of: Self.mios(entradas)) { antes, ahora in
                if let ultimo = ahora.last, !antes.contains(ultimo) { sitio.irAlFinal() }
            }
            .onChange(of: pantalla, initial: true) { _, p in antes = p }
            .onAppear { conv.visor.alMover = { [weak sitio] in sitio?.sujetar($0) } }
            // Another conversation opened: straight to its end.
            .onChange(of: vista?.id) { sitio.irAlFinal() }
            // A page landed on top while reading there: the row that was first stays in sight.
            .onChange(of: conv.anclaPagina) { _, a in
                if let a, !sitio.alFinal { proxy.scrollTo(a, anchor: .top) }
            }
        }
    }

    private static func mios(_ e: [WireEntry]) -> [String] {
        e.compactMap { if case .message(let m) = $0, m.mine { m.id } else { nil } }
    }

    /// A person's message after a reply, or Fogar writing on its own, opens a new exchange: more
    /// air above it.
    static func abre(_ e: WireEntry, tras previa: WireEntry) -> Bool {
        switch (e, previa) {
        case (.message, .turn): true
        case (.turn(let t), _): t.source == .push
        default: false
        }
    }

    /// An entry and, under it, how the permissions of its turn ended. Always the same stack: one
    /// that arrives leaves the row's own state (an open step) as it was.
    private func conRecibos(_ recibos: [WireApproval]?, @ViewBuilder _ fila: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            fila()
            ForEach(recibos ?? [], id: \.id) { TarjetaPermiso(permiso: $0) }
        }
        .background(SitioHilo.Ancla(sitio: sitio))
    }

    /// An entry of the agent's view, with what «Escuchar» needs as plain values (the rows never
    /// read the whole view, so a token re-renders only the row it changes).
    private func fila(_ e: WireEntry, en i: Int, de entradas: [WireEntry]) -> Entrada {
        guard case .turn(let t) = e, conv.puedeEscuchar(t),
              !Conversacion.sigueMasAbajo(entradas, en: i) else { return Entrada(entrada: e) }
        return Entrada(entrada: e, escuchar: true, escucha: conv.escucha(de: t))
    }
}

private struct Entrada: View {
    let entrada: WireEntry
    /// The reply offers «Escuchar», and what the agent says of its voice.
    var escuchar = false
    var escucha: WireListenState?
    var body: some View {
        let _ = cuerpo("Entrada")
        switch entrada {
        case .message(let m): MensajeVista(mensaje: m)
        case .turn(let t): TurnoVista(turno: t, escuchar: escuchar, escucha: escucha)
        }
    }
}

/// The history is on its way: said only when it takes a moment, so a quick one does not blink.
private struct CargandoHilo: View {
    @State private var visible = false

    var body: some View {
        let _ = cuerpo("CargandoHilo")
        VStack(spacing: 14) {
            LineaCargando()
            Text(Textos.cargandoHilo).font(Tipo.cuerpo)
        }
        .foregroundStyle(Color.huesoSuave)
        .opacity(visible ? 1 : 0)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { visible = true }
        }
    }
}

private struct HiloFallido: View {
    let visto: Bool

    var body: some View {
        let _ = cuerpo("HiloFallido")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            EstadoIcono(tono: .bad, tam: 13)
            Text(Textos.hiloFallido(visto: visto))
                .font(Tipo.sub).suave()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// A person's message, on the right: mine is a filled bubble; one from another device or person, an
/// outline with who sent it. One that never left says so inside, in pink; one that may have, without
/// it. (A pending one waits over the box: `PanelCaja`.)
private struct MensajeVista: View {
    let mensaje: WireMessage
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("MensajeVista")
        let nota = Textos.notaMensaje(mensaje)
        let fallo = mensaje.state == .failed
        // Our deadline passed with no answer: not known to have failed.
        let duda = fallo && mensaje.error_code == "unknown"
        // Only when it is known who: the history does not say, and it may well be mine.
        let otro = mensaje.mine ? nil : mensaje.from_name.flatMap(Textos.nombreDispositivo)
        let forma = RoundedRectangle(cornerRadius: 20)
        VStack(alignment: .leading, spacing: 2) {
            if let otro {
                Text(otro).font(Tipo.texto(12.5, peso: 600)).foregroundStyle(Color.huesoSuave)
            }
            if !mensaje.text.isEmpty {
                Text(mensaje.text)
                    .font(Tipo.texto(16))
                    .foregroundStyle(Color.hueso)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }
            if !mensaje.attachments.isEmpty {
                let archivos = conv.archivos(de: mensaje)
                ForEach(archivos) { AdjuntoVisto(archivo: $0, entre: archivos).padding(.vertical, 4) }
            }
            if fallo, let nota {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !duda { EstadoIcono(tono: .bad, tam: 12) }
                    Text(nota).font(Tipo.texto(13, peso: duda ? 400 : 550))
                        .foregroundStyle(duda ? Color.huesoSuave : Color.error)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background { if otro == nil && !fallo { forma.fill(Color.burbuja) } }
        .overlay {
            if otro != nil || fallo {
                forma.strokeBorder(!fallo ? Color.bordeControl : duda ? Color.huesoTenue : Color.error, lineWidth: 1.5)
            }
        }
        .frame(maxWidth: Medida.burbuja, alignment: .trailing)
        .padding(.leading, 60)
        .frame(maxWidth: .infinity, alignment: .trailing)
        // Read in one go; with files, its parts, so each of them can be opened.
        .accessibilityElement(children: mensaje.attachments.isEmpty ? .ignore : .contain)
        .accessibilityLabel(mensaje.attachments.isEmpty ? Textos.leido(mensaje) + (fallo ? nota.map { ". \($0)" } ?? "" : "")
            : "Mensaje con archivos. \(Textos.autorMensaje(mensaje))")
    }
}

/// One of Fogar's turns: the reply (plain text on the left, like a page), what it is doing while
/// no text arrives, how it ended when that is news, and «Escuchar» once it is finished.
private struct TurnoVista: View {
    let turno: WireTurn
    let escuchar: Bool
    let escucha: WireListenState?
    /// By position, a row may pass to another turn: it reuses only equal text (`LecturaTurno`).
    @State private var lectura = LecturaTurno()
    @Environment(\.esperaPermiso) private var espera

    var body: some View {
        let _ = cuerpo("TurnoVista")
        VStack(alignment: .leading, spacing: 12) {
            if turno.source == .push {
                // No ember: the flame dot means «happening now», and a push is a message, not work.
                Text(Textos.pushEtiqueta).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
            }
            VStack(alignment: .leading, spacing: 10) {
                // The reply cut where its steps fold in (v13); by position: pieces have no id.
                ForEach(Array(lectura.leer(turno.reply, turno.steps).enumerated()), id: \.offset) { _, pieza in
                    switch pieza {
                    case .pasos(let p): PasosTurno(idTurno: Pasos.turno(turno), fin: turno.outcome, pasos: p)
                    case .texto(_, let bloques):
                    // Markdown read, never trusted: plain text when it does not parse, web links only.
                    // GitHub badges once the reply is finished (mid-stream a URL may be cut): they
                    // fade in where the link was.
                    let terminado = turno.outcome != nil
                    RespuestaBloques(bloques: bloques, tarjetas: terminado)
                        .foregroundStyle(Color.hueso)
                        // Grows with the window up to ~105 characters a line: past that, the eye
                        // loses the next line (WCAG 1.4.8 AAA asks for 80; Sito prefers less margin).
                        .frame(maxWidth: Medida.prosa, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: Medida.base), value: terminado)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Fogar")
                    }
                }
                // Only a reply with files reads the conversation.
                if !turno.files.isEmpty || turno.files_left_out > 0 { ArchivosRespuesta(turno: turno) }
                if turno.outcome != nil, turno.conTexto {
                    HStack(alignment: .top, spacing: 2) {
                        // As it was written: a list or a table stays one where it is pasted.
                        BotonCopiar(texto: turno.reply, que: "la respuesta")
                        if escuchar { BotonEscuchar(turno: turno, estado: escucha) }
                    }
                    // The first icon, not its hover square, lines up with the text.
                    .padding(.leading, -6)
                }
                // A running step already says what it is on.
                if turno.outcome == nil, let p = turno.progress, !turno.steps.contains(where: { $0.state == .running }) {
                    HStack(spacing: 10) {
                        if !espera { Brasa(tam: 8, fija: true) } // the light on the line is what moves
                        Text(Textos.progreso(p, herramienta: turno.tool)).meta()
                            .contentTransition(.opacity)
                    }
                    .animation(.easeOut(duration: Medida.base), value: p)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.updatesFrequently)
                }
                if let f = Textos.desenlace(turno) {
                    // Stopped on purpose is said quietly; anything else failed: the arch, in `error`.
                    let tono: Tono = turno.outcome == .cancelled || turno.outcome == .replaced ? .off : .bad
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if turno.outcome == .interrupted { LineaCortada() }
                        else if tono == .bad { EstadoIcono(tono: .bad, tam: 12) }
                        Text(f).font(Tipo.texto(13, peso: tono == .bad ? 550 : 400)).foregroundStyle(tono.colorTexto)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// The speaker under a finished reply: the agent plays its voice. While it loads (spinner) or
/// plays it is the stop square. What went wrong stays beside it as a quiet note until the next press.
private struct BotonEscuchar: View {
    let turno: WireTurn
    let estado: WireListenState?
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("BotonEscuchar")
        let sonando = estado == .loading || estado == .playing
        HStack(spacing: 6) {
            Button {
                if sonando { conv.pararEscuchaAhora() } else { conv.escucharAhora(turno) }
            } label: {
                if estado == .loading {
                    Giro().frame(width: 13, height: 13)
                } else {
                    Image(systemName: sonando ? "stop.fill" : "speaker.wave.2")
                }
            }
            .buttonStyle(BotonIcono())
            .disabled(conv.pidiendoEscucha)
            .help(sonando ? "Parar la voz" : "Escuchar esta respuesta")
            .accessibilityLabel(estado == .loading ? "Preparando la voz. Parar" : sonando ? "Parar la voz" : "Escuchar esta respuesta")
            .accessibilityHint("Respuesta: \(Textos.inicio(RespuestaMarkdown.plano(turno.reply)))")
            if let nota = estado.flatMap(Textos.escucha) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(nota).meta()
                }
                .accessibilityElement(children: .combine)
            }
        }
        .onChange(of: estado) { _, e in
            if let nota = e.flatMap(Textos.escucha) { AccessibilityNotification.Announcement(nota).post() }
        }
    }
}

// MARK: La caja

/// Where the text box is, for the line around it.
private struct MarcoCaja: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Under the box of a new chat, who will answer: only when the gateway offers more than one.
private struct ElegirAgente: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("ElegirAgente")
        if conv.agentes.count > 1 {
            // Empty after losing the agent: the choice may be gone with it, so it is asked again.
            let actual = conv.agenteNuevo ?? conv.cabecera?.default_agent ?? ""
            Menu {
                ForEach(conv.agentes, id: \.self) { a in
                    Button { conv.nuevaAhora(agente: a) } label: {
                        if a == actual { Label(a, systemImage: "checkmark") } else { Text(a) }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Text("Agente").foregroundStyle(Color.huesoTenue)
                    Text(actual.isEmpty ? "Elegir" : actual)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
            }
            .menuStyle(.button)
            .buttonStyle(Pildora(pequena: true))
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!conv.vivo)
            .accessibilityLabel("Agente: \(actual.isEmpty ? "sin elegir" : actual)")
        }
    }
}

/// The text box and everything around it: the line about what went wrong, the box itself (the
/// field, or the take while recording) and the permission action when the microphone needs one.
/// Like Claude's box: the microphone starts a take; the take shows what Fogar hears and has two
/// buttons only, stop (the text stays in the box to edit) and send.
private struct Composicion: View {
    let listo: Bool
    let trabaja: Bool
    /// In a new chat the line goes all around the box.
    let nueva: Bool
    var cajaEnfocada: FocusState<Bool>.Binding
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    /// The send button of an open take has the focus (keyboard, VoiceOver).
    @FocusState private var enviarEnfocado: Bool

    var body: some View {
        let _ = cuerpo("Composicion")
        let micro = conv.estadoMicro(listo: listo)
        let enToma = conv.enToma
        VStack(alignment: .leading, spacing: 10) {
            AvisoAprendido()
            if let linea = lineaArriba {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    EstadoIcono(tono: linea.tono, tam: 12)
                    // No `fixedSize(vertical:)` here nor below: the window takes its minimum size from
                    // the content (`.windowResizability(.contentSize)`), and a vertically fixed long
                    // line made that minimum taller than the window, pushing the sidebar and the box
                    // out of it (S4 PR 7).
                    Text(linea.texto).font(Tipo.texto(14, peso: linea.tono == .bad ? 550 : 400))
                        .foregroundStyle(linea.tono.colorTexto)
                }
                .padding(.horizontal, 6)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
            }
            VStack(spacing: 0) {
                PanelCaja(trabaja: trabaja)
                VStack(spacing: 8) {
                    if !conv.adjuntos.isEmpty { FichasAdjuntos() }
                    HStack(alignment: .bottom, spacing: 8) {
                        contenido
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if enToma {
                            SalidasDeLaToma(enviarEnfocado: $enviarEnfocado)
                                .transition(cambio)
                        } else {
                            if conv.archivados.adjuntos != nil { BotonAdjuntar() }
                            BotonMicro(estado: micro)
                            BotonDerecho()
                        }
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 11)
                .padding(.vertical, 10)
                // Its edge is the line (`LineaChat`), heavier with the keyboard in it.
                .background {
                    if nueva { RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.columna) }
                    else { PanelCaja.forma.fill(Color.columna) }
                }
                .anchorPreference(key: MarcoCaja.self, value: .bounds) { $0 }
            }
            .animation(reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.32, dampingFraction: 0.86), value: enToma)
            if micro == .pedirPermiso || micro == .denegado {
                HStack(spacing: 10) {
                    if micro == .pedirPermiso {
                        Button { conv.pedirPermisoAhora() } label: { Text("Permitir el micrófono") }
                            .buttonStyle(Pildora(pequena: true, ocupado: conv.pidiendoPermiso))
                            .disabled(conv.pidiendoPermiso)
                    } else {
                        Button { conv.abrirAjustesMicro() } label: { Text("Abrir Ajustes del Sistema") }
                            .buttonStyle(Pildora(pequena: true))
                    }
                    Text(Textos.micro(micro)).meta()
                }
                .padding(.horizontal, 4)
            } else if micro == .sinTranscriptor || micro == .desconocido {
                Text(Textos.micro(micro)).meta().padding(.horizontal, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: lineaArriba?.texto)
        .animation(reduce ? nil : .easeOut(duration: Medida.base),
                   value: conv.resumen.pendientes.isEmpty)
        // The focus follows the box: to Send when the take opens, back to the field when it ends.
        .onChange(of: enToma) { _, t in
            if t { enviarEnfocado = true } else { cajaEnfocada.wrappedValue = true }
        }
    }

    /// Field ⇄ take: a crossfade with a short rise; only the fade under reduce motion.
    private var cambio: AnyTransition {
        reduce ? .opacity : .opacity.combined(with: .offset(y: 4))
    }

    @ViewBuilder private var contenido: some View {
        if conv.enToma {
            TomaVista().transition(cambio)
        } else if conv.transcribiendo {
            HStack(spacing: 10) {
                Giro().frame(width: 14, height: 14).foregroundStyle(Color.huesoSuave)
                Text("Transcribiendo…").font(Tipo.cuerpo).suave()
            }
            .frame(minHeight: 34)
        } else {
            CampoTexto(cajaEnfocada: cajaEnfocada).transition(cambio)
        }
    }

    private struct Linea { let tono: Tono; let texto: String }

    /// One line at most: the model's own feedback first, then the agent's notice, then the link.
    private var lineaArriba: Linea? {
        if let a = conv.aviso { return Linea(tono: .bad, texto: a) }
        if conv.vivo, conv.cabecera?.read_only == true { return Linea(tono: .warn, texto: Textos.soloLectura) }
        if conv.vivo, let n = conv.cabecera?.notice { return Linea(tono: .warn, texto: Textos.aviso(n)) }
        if let e = Textos.enlace(conv.link.enlace, listo: listo) { return Linea(tono: conv.link.enlace == .buscando ? .off : .bad, texto: e) }
        return nil
    }
}

/// The text field: Return sends, Option-Return adds a line.
private struct CampoTexto: View {
    var cajaEnfocada: FocusState<Bool>.Binding
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("CampoTexto")
        @Bindable var conv = conv
        TextField("Escribe a Fogar…", text: $conv.texto, axis: .vertical)
            .textFieldStyle(.plain)
            .font(Tipo.texto(16))
            .foregroundStyle(Color.hueso)
            .lineLimit(1...8)
            .lineSpacing(3)
            .padding(.horizontal, 6)
            .padding(.vertical, 7)
            .focused(cajaEnfocada)
            .id(conv.caja)
            .onSubmit { conv.enviarAhora() }
            .accessibilityLabel("Mensaje para Fogar")
            .accessibilityHint("Intro envía. Opción e Intro añade una línea.")
    }
}

/// Send, or cancel while Fogar answers. Meanwhile, with text in the box, «Enviar ya» cuts the
/// answer and sends it (Return still sends it to wait its turn).
private struct BotonDerecho: View {
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("BotonDerecho")
        Group {
            if conv.cancelable {
                if conv.puedeEnviarYa {
                    BotonRedondo(icono: "arrow.up.to.line", etiqueta: "Enviar ya", ocupado: conv.enviando) {
                        conv.enviarYaAhora()
                    }
                    .help("Enviar ya: corta la respuesta y Fogar pasa a tu mensaje")
                    .accessibilityHint("Corta la respuesta de Fogar y envía tu mensaje ahora. Intro lo deja esperando su turno.")
                    .transition(entra)
                }
                BotonRedondo(icono: "stop.fill", etiqueta: "Cancelar", principal: true) {
                    conv.cancelarAhora()
                }
                // ⌘. is handled by the app itself (`Conversacion.tecla`), wherever the focus is.
                .help("Cancelar la respuesta (⌘.)")
                .transition(entra)
            } else {
                BotonRedondo(icono: "arrow.up", etiqueta: "Enviar", principal: true, ocupado: conv.enviando) {
                    conv.enviarAhora()
                }
                .disabled(!conv.puedeEnviar)
                .help("Enviar (Intro)")
                .transition(entra)
            }
        }
        .animation(reduce ? .easeOut(duration: Medida.rapido) : .spring(duration: 0.3, bounce: 0), value: conv.cancelable)
    }

    /// A disc comes in from 95 %, or only fades under reduce motion.
    private var entra: AnyTransition { reduce ? .opacity : .scale(scale: 0.95).combined(with: .opacity) }
}

/// The take: «Grabando» only once the agent says the microphone is open (before that, «Abriendo
/// el micrófono…»), and what Fogar understands so far, as it arrives.
private struct TomaVista: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("TomaVista")
        let grabando = conv.grabando
        let parcial = grabando ? conv.enDirecto : ""
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if grabando {
                    Brasa(tam: 8)
                    Text("Grabando").meta()
                } else {
                    Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
                    Text("Abriendo el micrófono…").meta()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(grabando ? "Grabando" : "Abriendo el micrófono")
            if grabando {
                Text(parcial.isEmpty ? "Te escucho…" : parcial)
                    .font(Tipo.texto(16))
                    .foregroundStyle(parcial.isEmpty ? Color.huesoTenue : Color.hueso)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: Medida.rapido), value: parcial)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }
}

/// The two ways out of a take, where the microphone and Send were: stop (the text stays in the
/// box to edit or send, `review`) and send (`send`). Both also work while the take is still
/// opening: it ends as soon as the agent opens it. Esc discards and Return sends (`Conversacion.tecla`).
private struct SalidasDeLaToma: View {
    var enviarEnfocado: FocusState<Bool>.Binding
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("SalidasDeLaToma")
        let cerrando = conv.toma == .cerrando
        HStack(spacing: 8) {
            BotonRedondo(icono: "checkmark", etiqueta: "Parar y revisar") { conv.parar() }
                .help("Parar: el texto se queda en la caja")
            BotonRedondo(icono: "arrow.up", etiqueta: "Enviar", principal: true) { conv.enviarToma() }
                .focused(enviarEnfocado)
                .help("Enviar (Intro)")
        }
        .disabled(cerrando)
    }
}

/// Files for the message: chosen here, dropped on the chat or pasted.
private struct BotonAdjuntar: View {
    @Environment(Conversacion.self) private var conv
    @State private var hover = false
    @State private var eligiendo = false

    var body: some View {
        let _ = cuerpo("BotonAdjuntar")
        let usable = conv.puedeAdjuntar
        Button { eligiendo = true } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.hueso)
                .frame(width: 34, height: 34)
                .background(Circle().fill(hover && usable ? Color.veloAlto : .clear))
                .contentShape(Circle())
                .opacity(usable ? 1 : Medida.apagado)
        }
        .buttonStyle(Pulsable())
        .disabled(!usable)
        .onHover { hover = $0 }
        .help("Adjuntar un archivo o una imagen")
        .accessibilityLabel("Adjuntar")
        .fileImporter(isPresented: $eligiendo, allowedContentTypes: Adjuntar.tipos, allowsMultipleSelection: true) { r in
            if case .success(let u) = r { conv.adjuntar(u.map(OrigenAdjunto.archivo)) }
        }
    }
}

/// The microphone: click (or Space, or VoiceOver's action) to start a take. Without permission it
/// asks for it, or opens System Settings when it was denied.
private struct BotonMicro: View {
    let estado: EstadoMicro
    @Environment(Conversacion.self) private var conv
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("BotonMicro")
        let usable = estado == .listo || estado == .pedirPermiso || estado == .denegado
        Button(action: accion) {
            Image(systemName: estado == .listo || estado == .pedirPermiso ? "mic" : "mic.slash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.hueso)
                .frame(width: 34, height: 34)
                .background(Circle().fill(hover && usable ? Color.veloAlto : .clear))
                .contentShape(Circle())
                .opacity(usable ? 1 : Medida.apagado)
        }
        .buttonStyle(Pulsable())
        .disabled(!usable)
        .onHover { hover = $0 }
        .help(Textos.micro(estado))
        .accessibilityLabel(estado == .pedirPermiso ? "Permitir el micrófono"
                            : estado == .denegado ? "Micrófono denegado: abrir Ajustes del Sistema" : "Hablar")
        .accessibilityHint(Textos.micro(estado))
    }

    private func accion() {
        switch estado {
        case .listo: conv.grabar()
        case .pedirPermiso: conv.pedirPermisoAhora()
        case .denegado: conv.abrirAjustesMicro()
        default: break
        }
    }
}

/// A round icon button for the box (send, cancel, stop).
private struct BotonRedondo: View {
    let icono: String
    let etiqueta: String
    var principal = false
    var ocupado = false
    let accion: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("BotonRedondo")
        Button(action: accion) {
            ZStack {
                if ocupado {
                    Giro().frame(width: 14, height: 14)
                } else {
                    Image(systemName: icono).font(.system(size: 14, weight: .bold))
                }
            }
            .foregroundStyle(principal ? Color.sobreAccion : Color.hueso)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Self.fondo(principal: principal, hover: hover && isEnabled)))
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : Medida.apagado)
        }
        .buttonStyle(Pulsable())
        .onHover { hover = $0 }
        .accessibilityLabel(etiqueta)
    }

    static func fondo(principal: Bool, hover: Bool) -> Color {
        principal ? (hover ? .accionAlta : .accion) : (hover ? .veloAlto : .velo)
    }
}

/// The round discs: down to 97 % the moment they are pressed, back in 120 ms. Still under reduce
/// motion and when disabled (DESIGN.md, Controls).
private struct Pulsable: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeBody(configuration: Configuration) -> some View {
        let abajo = configuration.isPressed && isEnabled && !reduce
        configuration.label
            .scaleEffect(abajo ? 0.97 : 1)
            .animation(abajo ? nil : .easeOut(duration: Medida.pulsar), value: abajo)
    }
}

// MARK: Luces

/// An ember that breathes: the «now» of the dashboard (recording, a step in progress). Still under
/// reduce motion and while the window is not on screen.
struct Brasa: View {
    var tam: CGFloat = 8
    /// Beside something that already moves for the same reason.
    var fija = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.ventanaVisible) private var visible
    @State private var respira = false

    var body: some View {
        let _ = cuerpo("Brasa")
        let quieta = fija || reduce || !visible
        Circle()
            .fill(Color.llama)
            .frame(width: tam, height: tam)
            .background {
                Circle().fill(Color.llama.opacity(0.45))
                    .scaleEffect(quieta ? 1.6 : respira ? 2.3 : 1.1)
                    .opacity(quieta ? 0.5 : respira ? 0 : 0.7)
            }
            .onAppear { arrancar(quieta) }
            .onChange(of: quieta) { _, q in arrancar(q) }
            .accessibilityHidden(true)
    }

    private func arrancar(_ quieta: Bool) {
        guard !quieta else { respira = false; return }
        respira = false
        withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { respira = true }
    }
}

/// Reports the window this view lives in (and nil when it leaves it).
private struct VentanaAccesor: NSViewRepresentable {
    let alCambiar: (NSWindow?) -> Void

    func makeNSView(context: Context) -> Vista {
        let v = Vista()
        v.alCambiar = alCambiar
        return v
    }

    func updateNSView(_ v: Vista, context: Context) { v.alCambiar = alCambiar }

    final class Vista: NSView {
        var alCambiar: (NSWindow?) -> Void = { _ in }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            alCambiar(window)
        }
    }
}
