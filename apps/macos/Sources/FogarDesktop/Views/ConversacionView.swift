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
    @FocusState private var cajaEnfocada: Bool
    @State private var aparecida = false

    var body: some View {
        HStack(spacing: 0) {
            if nav.columna {
                HStack(spacing: 0) {
                    ListaConversaciones()
                        .id(conv.cuenta) // another account: no group name half typed
                        .frame(width: 260)
                    Rectangle().fill(Color.velo).frame(width: 1)
                }
                .background(Color.columna)
                .transition(.move(edge: .leading))
            }
            centro
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: nav.columna)
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Chats")
        .onAppear {
            aparecida = true
            conv.aLaVista = ventanaVisible
            // Back from Estado or Ajustes: the conversation is the same, no change says so.
            if ventanaVisible { conv.github.refrescar(conv.vista?.id) }
            cajaEnfocada = true
        }
        .onDisappear {
            aparecida = false
            conv.aLaVista = false
            conv.github.ocultar()
            // Never keep listening out of sight: an open take goes to the box for review.
            conv.vistaDesaparece()
        }
        .onChange(of: ventanaVisible) { _, v in
            conv.aLaVista = aparecida && v
            if v { conv.github.refrescar(conv.vista?.id) } else { conv.github.ocultar() }
        }
        // A PR merged meanwhile turns purple when its conversation is opened again, or on coming
        // back from the browser with this window in sight all along.
        .onChange(of: conv.vista?.id) { _, id in conv.github.refrescar(id) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if conv.aLaVista { conv.github.refrescar(conv.vista?.id) }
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
        .onChange(of: conv.vista?.notice) { _, n in
            if let n { AccessibilityNotification.Announcement(Textos.aviso(n)).post() }
        }
        .onChange(of: conv.aviso) { _, a in
            if let a { AccessibilityNotification.Announcement(a).post() }
        }
        .onChange(of: ultimaRespuesta) { _, r in
            if let r, !r.isEmpty { AccessibilityNotification.Announcement("Fogar: \(RespuestaMarkdown.plano(r))").post() }
        }
    }

    /// The open conversation and the box.
    private var centro: some View {
        let listo = link.state.status?.phase == .ready
        return ZStack(alignment: .bottom) {
            // The fire warms up under the box while Fogar listens: the room's own light, no chrome.
            FondoVivo(calor: (conv.grabando && conv.enToma) ? 0.72 : 0.3, humo: 0.6)
                .frame(height: 320)
                .mask(LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
                .opacity(0.55)
                .animation(.easeInOut(duration: 1.2), value: conv.grabando && conv.enToma)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                CabeceraChat()
                Hilo(vista: conv.vista)
                Composicion(listo: listo, cajaEnfocada: $cajaEnfocada)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 24)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The last finished reply (VoiceOver reads it once, when it is complete).
    private var ultimaRespuesta: String? {
        // While it loads, what is on screen is from before: not news.
        guard conv.vista?.state == .ready, case .turn(let t)? = conv.vista?.entries.last, t.outcome == .done, !t.turn_id.isEmpty else { return nil }
        return t.reply
    }
}

/// The open chat's name, in the band at the top. With the list hidden, also how to bring
/// it back and start another chat.
private struct CabeceraChat: View {
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let id = conv.vista?.id
        HStack(spacing: 6) {
            if !nav.columna {
                BotonColumna()
                BotonNueva()
            }
            if let id {
                // Not in the list: it is still loading, or this chat is older than what it brings.
                let c = conv.lista.first { $0.id == id }
                let titulo = c.map { Textos.tituloConversacion($0, primerMensaje: conv.primerMensaje) }
                    ?? conv.primerMensaje.map { Textos.recorte($0) } ?? "Conversación"
                Text(titulo)
                    .font(Tipo.texto(15, peso: 650)).foregroundStyle(Color.hueso)
                    .lineLimit(1)
                    .padding(.leading, nav.columna ? 0 : 8)
                    .layoutPriority(1)
                    .help(titulo)
                    .accessibilityAddTraits(.isHeader)
                if let grupo = c?.group { Text(grupo).meta().lineLimit(1).padding(.leading, 4) }
            }
            Spacer(minLength: 12)
            PildorasVentana()
        }
        .padding(.leading, nav.columna ? 32 : 14)
        .padding(.trailing, 20)
        .frame(height: RootView.cabecera)
        .background(ArrastraVentana())
    }
}

/// The open conversation's approvals, over its box: what Fogar is waiting on in this chat. The
/// same tray as the menu bar and the popover, filtered; no shortcuts here (⌘⏎ never approves from
/// the box).
private struct PermisosDeLaConversacion: View {
    @Environment(Conversacion.self) private var conv
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        let lista = bandeja.de(conversacion: conv.vista?.id)
        if !lista.isEmpty {
            ListaPermisos(items: lista, alto: 260)
                .transition(.opacity)
        }
    }
}

// MARK: El hilo

/// The messages and Fogar's turns, newest at the bottom, in a reading column. Follows new text
/// only while the person is at the bottom: scrolled up to read, it stays put. Tokens scroll
/// without animation. Above the agent's view, the older entries this app kept (`anteriores`);
/// scrolled up to the top, the page before loads by itself while there are more.
struct Hilo: View {
    let vista: WireConversation?
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    /// The bottom marker is on screen (a lazy stack reports it appearing and disappearing).
    @State private var alFinal = true
    /// What was on screen before this update (`nil`: nothing yet).
    @State private var antes: Pantalla?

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
        let entradas = vista?.entries ?? []
        let anteriores = conv.anteriores
        // Pending messages wait over the box (`Pendientes`), not here; each row keeps its index in
        // the view as its id, so one delivered takes its place without renaming the rows after it.
        let visibles = entradas.enumerated().filter { !Conversacion.esPendiente($0.element) }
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
                        case .ready: Vacio().padding(.top, 96)
                        // Its own per conversation: each waits its moment before showing.
                        case .loading: CargandoHilo().padding(.top, 96).id("carga-\(vista?.id ?? "")")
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
                        .task(id: conv.claveAntiguos) { conv.verMasAntiguosAhora() }
                    }
                    // By position: history entries have no id of their own. The kept ones count
                    // back from the view's first (…, -2, -1), so a page added on top or an entry
                    // added below never renames a row.
                    // Older pages: the agent only plays replies of its own view (no «Escuchar»).
                    ForEach(Array(anteriores.enumerated()), id: \.offset) { i, e in
                        Entrada(entrada: e).id(i - anteriores.count)
                            .padding(.top, i > 0 && Self.abre(e, tras: anteriores[i - 1]) ? 22 : 0)
                    }
                    ForEach(Array(visibles.enumerated()), id: \.element.offset) { k, par in
                        let (i, e) = par
                        let previa = k > 0 ? visibles[k - 1].element : anteriores.last
                        fila(e, en: i, de: entradas).id(i)
                            .padding(.top, previa.map { Self.abre(e, tras: $0) } ?? false ? 22 : 0)
                            .transition(reduce ? .opacity : .opacity.combined(with: .offset(y: 10)))
                    }
                    if estado == .failed {
                        HiloFallido(visto: !vacio).padding(.top, vacio ? 96 : 0)
                    }
                    Color.clear.frame(height: 1).id("fin")
                        .onAppear { alFinal = true }
                        .onDisappear { alFinal = false }
                }
                .padding(.horizontal, 32)
                .padding(.top, 28)
                .padding(.bottom, 12)
                // The thread fills the window (Sito, 2026-12-22): no fixed column, only the margins.
                .frame(maxWidth: .infinity)
                .animation(!anima ? nil : reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.45, dampingFraction: 0.86),
                           value: visibles.count)
            }
            .defaultScrollAnchor(.bottom)
            .scrollIndicators(.automatic)
            // A new entry: always to the bottom (I just wrote, or someone did), gently.
            .onChange(of: visibles.count) {
                withAnimation(reduce || !anima ? nil : .easeOut(duration: Medida.base)) { proxy.scrollTo("fin", anchor: .bottom) }
            }
            .onChange(of: pantalla, initial: true) { _, p in antes = p }
            // Another conversation opened: straight to its end.
            .onChange(of: vista?.id) { proxy.scrollTo("fin", anchor: .bottom) }
            // A page landed on top: the row that was first stays in sight.
            .onChange(of: conv.anclaPagina) { _, a in
                if let a { proxy.scrollTo(a, anchor: .top) }
            }
            // New text in the last turn: follow it only from the bottom, without animating per token.
            .onChange(of: firma(visibles.map(\.element))) {
                if alFinal { proxy.scrollTo("fin", anchor: .bottom) }
            }
        }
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

    /// An entry of the agent's view, with what «Escuchar» needs as plain values (the rows never
    /// read the whole view, so a token re-renders only the row it changes).
    private func fila(_ e: WireEntry, en i: Int, de entradas: [WireEntry]) -> Entrada {
        guard case .turn(let t) = e, conv.puedeEscuchar(t),
              !Conversacion.sigueMasAbajo(entradas, en: i) else { return Entrada(entrada: e) }
        return Entrada(entrada: e, escuchar: true, escucha: conv.escucha(de: t))
    }

    /// Changes whenever the last entry grows (a token, a progress step, its end, a state).
    private func firma(_ e: [WireEntry]) -> String {
        switch e.last {
        case .turn(let u)?: "\(u.turn_id).\(u.reply.utf8.count).\(u.steps.count).\(u.progress?.rawValue ?? "").\(u.outcome?.rawValue ?? "")"
        case .message(let m)?: "\(m.id).\(m.state.rawValue)"
        case nil: ""
        }
    }
}

private struct Entrada: View {
    let entrada: WireEntry
    /// The reply offers «Escuchar», and what the agent says of its voice.
    var escuchar = false
    var escucha: WireListenState?
    var body: some View {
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
        HStack(spacing: 10) {
            Giro().frame(width: 14, height: 14)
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

private struct Vacio: View {
    var body: some View {
        VStack(spacing: 18) {
            LineaViva(pose: .rest, etiqueta: "Fogar", quieta: true)
                .frame(width: 150)
                .accessibilityHidden(true)
            Text("¿En qué te ayudo?").titularFogar(26)
            Text("Escribe y Fogar te contesta aquí. Lo que escribas desde otro dispositivo también aparece.")
                .font(Tipo.sub).suave()
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// A person's message: a bubble on the right, and under it what is worth knowing: it came from
/// another device, or it never left this Mac. (A pending one waits over the box: `Pendientes`.)
private struct MensajeVista: View {
    let mensaje: WireMessage

    var body: some View {
        let nota = Textos.notaMensaje(mensaje)
        VStack(alignment: .trailing, spacing: 6) {
            Text(mensaje.text)
                .font(Tipo.cuerpo)
                .foregroundStyle(Color.hueso)
                .lineSpacing(3)
                .textSelection(.enabled)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: Medida.radioVidrio).fill(Color.burbuja))
            if let nota {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if mensaje.state == .failed {
                        EstadoIcono(tono: .bad, tam: 12)
                        Text(nota).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.error)
                    } else {
                        Text(nota).meta()
                    }
                }
            }
        }
        .frame(maxWidth: Medida.burbuja, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Textos.autorMensaje(mensaje)): \(mensaje.text)" + (nota.map { ". \($0)" } ?? ""))
    }
}

/// The messages waiting for Fogar, fixed over the box like a chat's queue (the reply arriving in
/// the thread never pushes them out of sight): each with «Enviar ya» (mine) and «Quitar».
/// Delivered, a message leaves this list and takes its place in the thread.
private struct Pendientes: View {
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let lista = Conversacion.pendientes(conv.vista?.entries ?? [])
        if !lista.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(Textos.pendientesCabecera).meta()
                    .padding(.horizontal, 10)
                    .padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                // A long queue scrolls in a bounded strip: the box and the thread keep their room.
                if lista.count > 3 {
                    ScrollView { filas(lista) }.frame(height: 136)
                } else {
                    filas(lista)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
            .overlay {
                RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1)
            }
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Mensajes en cola")
        }
    }

    private func filas(_ l: [WireMessage]) -> some View {
        VStack(spacing: 0) {
            ForEach(l.enumerated().map { IdFila($0.offset, $0.element) }) { f in FilaPendiente(mensaje: f.mensaje) }
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: l.map(\.id))
    }

    /// A row keeps its identity while its text or state changes: the gateway's id, or its place
    /// when it has none.
    private struct IdFila: Identifiable {
        let id: String
        let mensaje: WireMessage
        init(_ i: Int, _ m: WireMessage) {
            id = m.id.isEmpty ? "#\(i)" : m.id
            mensaje = m
        }
    }
}

/// One pending message: one line of its text (all of it in the tooltip and for VoiceOver), who
/// sent it when it was another device, and its two ways out.
private struct FilaPendiente: View {
    let mensaje: WireMessage
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let quitando = conv.quitando.contains(mensaje.id)
        let enCamino = conv.reenvios[mensaje.id] != nil
        let conId = !mensaje.id.isEmpty
        let quitable = conId && conv.vivo && !quitando && !enCamino
        let enviable = conv.puedeEnviarYa(pendiente: mensaje)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.huesoTenue)
            Text(mensaje.text)
                .font(Tipo.texto(14))
                .foregroundStyle(Color.hueso)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(mensaje.text)
            if !mensaje.mine {
                Text(Textos.autorMensaje(mensaje)).meta().lineLimit(1).fixedSize()
            }
            Spacer(minLength: 8)
            if quitando || enCamino {
                Giro().frame(width: 11, height: 11).foregroundStyle(Color.huesoSuave)
            }
            if mensaje.mine && conId {
                Button("Enviar ya") { conv.enviarYaAhora(pendiente: mensaje) }
                    .buttonStyle(AccionTexto())
                    .disabled(!enviable)
                    .help("Enviar ya: corta la respuesta y Fogar pasa a este mensaje")
            }
            if conId {
                Button("Quitar") { conv.quitarAhora(mensaje.id) }
                    .buttonStyle(AccionTexto())
                    .disabled(!quitable)
                    .help("Quitar este mensaje antes de que Fogar lo lea")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Textos.autorMensaje(mensaje)), en cola: \(mensaje.text)")
        // The buttons are inside the ignored children: VoiceOver gets them as actions.
        .accessibilityActions {
            if enviable {
                Button("Enviar ya") { conv.enviarYaAhora(pendiente: mensaje) }
            }
            if quitable {
                Button("Quitar") { conv.quitarAhora(mensaje.id) }
            }
        }
    }
}

/// One of Fogar's turns: the reply (plain text on the left, like a page), what it is doing while
/// no text arrives, how it ended when that is news, and «Escuchar» once it is finished.
private struct TurnoVista: View {
    let turno: WireTurn
    let escuchar: Bool
    let escucha: WireListenState?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if turno.source == .push {
                // No ember: the flame dot means «happening now», and a push is a message, not work.
                Text(Textos.pushEtiqueta).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
            }
            VStack(alignment: .leading, spacing: 10) {
                // The reply cut where its steps fold in (v13); by position: pieces have no id.
                ForEach(Array(Pasos.piezas(turno.reply, turno.steps).enumerated()), id: \.offset) { _, pieza in
                    switch pieza {
                    case .pasos(let p): PasosTurno(turno: turno, pasos: p)
                    case .texto(let reply):
                    // Markdown read, never trusted: plain text when it does not parse, web links only.
                    // GitHub badges once the reply is finished (mid-stream a URL may be cut): they
                    // fade in where the link was.
                    let terminado = turno.outcome != nil
                    RespuestaBloques(bloques: BloquesMarkdown.leer(reply), tarjetas: terminado)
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
                if turno.outcome != nil, !turno.reply.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        if escuchar { BotonEscuchar(turno: turno, estado: escucha) }
                        // As it was written: a list or a table stays one where it is pasted.
                        BotonCopiar(texto: turno.reply, que: "la respuesta")
                            .padding(.leading, escuchar ? 0 : -8)
                    }
                }
                if turno.outcome == nil, let p = turno.progress {
                    HStack(spacing: 10) {
                        Brasa(tam: 8)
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
                        if tono == .bad { EstadoIcono(tono: .bad, tam: 12) }
                        Text(f).font(Tipo.texto(13, peso: tono == .bad ? 550 : 400)).foregroundStyle(tono.colorTexto)
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// «Escuchar» under a finished reply: the agent plays its voice. While it loads (spinner) or
/// plays it is «Parar». What went wrong stays as a quiet note until the next Escuchar or Parar.
private struct BotonEscuchar: View {
    let turno: WireTurn
    let estado: WireListenState?
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let sonando = estado == .loading || estado == .playing
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if sonando { conv.pararEscuchaAhora() } else { conv.escucharAhora(turno) }
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        if estado == .loading {
                            Giro().frame(width: 11, height: 11)
                        } else {
                            Image(systemName: sonando ? "stop.fill" : "speaker.wave.2").font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .frame(width: 14, height: 14)
                    Text(sonando ? "Parar" : "Escuchar")
                }
            }
            .buttonStyle(AccionTexto(fondoEnReposo: false))
            // The pill's inset pulled back, so the icon stays on the prose's edge.
            .padding(.leading, -8)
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

/// The text box and everything around it: the line about what went wrong, the box itself (the
/// field, or the take while recording) and the permission action when the microphone needs one.
/// Like Claude's box: the microphone starts a take; the take shows what Fogar hears and has two
/// buttons only, stop (the text stays in the box to edit) and send.
private struct Composicion: View {
    let listo: Bool
    var cajaEnfocada: FocusState<Bool>.Binding
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    /// The send button of an open take has the focus (keyboard, VoiceOver).
    @FocusState private var enviarEnfocado: Bool

    var body: some View {
        let micro = conv.estadoMicro(listo: listo)
        let enToma = conv.enToma
        VStack(alignment: .leading, spacing: 10) {
            PermisosDeLaConversacion()
            Pendientes()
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
            HStack(alignment: .bottom, spacing: 8) {
                contenido
                    .frame(maxWidth: .infinity, alignment: .leading)
                if enToma {
                    SalidasDeLaToma(enviarEnfocado: $enviarEnfocado)
                        .transition(cambio)
                } else {
                    BotonMicro(estado: micro)
                    BotonDerecho()
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: Medida.radioVidrio).fill(Color.piedra))
            .overlay {
                // Recording wins over focus; the focus ring is 2 pt (WCAG 2.4.13), not animated.
                let grabando = conv.grabando && conv.enToma
                let foco = cajaEnfocada.wrappedValue && !grabando
                RoundedRectangle(cornerRadius: Medida.radioVidrio)
                    .strokeBorder(grabando ? Color.llama.opacity(0.55) : foco ? Color.huesoSuave : Color.bordeControl,
                                  lineWidth: foco ? 2 : 1)
            }
            .animation(reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.32, dampingFraction: 0.86), value: enToma)
            .animation(.easeOut(duration: Medida.base), value: conv.grabando && conv.enToma)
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
                   value: Conversacion.pendientes(conv.vista?.entries ?? []).isEmpty)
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
        if conv.vivo, conv.vista?.read_only == true { return Linea(tono: .warn, texto: Textos.soloLectura) }
        if conv.vivo, let n = conv.vista?.notice { return Linea(tono: .warn, texto: Textos.aviso(n)) }
        if let e = Textos.enlace(conv.link.enlace, listo: listo) { return Linea(tono: .off, texto: e) }
        return nil
    }
}

/// The text field: Return sends, Option-Return adds a line.
private struct CampoTexto: View {
    var cajaEnfocada: FocusState<Bool>.Binding
    @Environment(Conversacion.self) private var conv

    var body: some View {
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
        let grabando = conv.grabando
        let parcial = grabando ? conv.vista?.live ?? "" : ""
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

/// The microphone: click (or Space, or VoiceOver's action) to start a take. Without permission it
/// asks for it, or opens System Settings when it was denied.
private struct BotonMicro: View {
    let estado: EstadoMicro
    @Environment(Conversacion.self) private var conv
    @State private var hover = false

    var body: some View {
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
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.ventanaVisible) private var visible
    @State private var respira = false

    var body: some View {
        let quieta = reduce || !visible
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
