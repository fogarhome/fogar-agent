import AppKit
import FogarWire
import Foundation
import Observation

/// What the microphone button can do right now. One sentence each in `Textos`.
enum EstadoMicro: Equatable {
    case listo
    /// The conversation connection is down, or the agent is not linked to the gateway.
    case sinConexion
    /// The agent only talks about the conversation with the app signed like it.
    case soloAppFirmada
    /// The gateway has no live transcriber: text still works.
    case sinTranscriptor
    /// macOS never asked: the button asks (`request_mic_permission`).
    case pedirPermiso
    /// Denied or restricted in System Settings.
    case denegado
    /// The agent does not know the permission (`unknown`): no take is offered.
    case desconocido
}

/// What the conversation list says besides its rows. One sentence each in `Textos`.
enum AvisoLista: Equatable {
    case ninguna
    case cargando
    case fallida
    case sinAgente
    case sinGateway
}

/// The take as this app drives it. The agent's `activity` is the truth about the microphone; this
/// only remembers what the person asked for.
enum Toma: Equatable {
    case ninguna
    /// `capture_start` sent, no answer yet. `fin`: how to end it as soon as the agent says it
    /// opened (send, stop or Esc pressed meanwhile).
    case abriendo(fin: WireThen?)
    /// Open: the box shows the live transcript and the two ways out (send, stop).
    case abierta
    /// `capture_end` sent.
    case cerrando
}

/// A key the app handles itself, before any view or menu: SwiftUI shortcuts on in-window buttons
/// depend on that button being in the key window's live view tree (#33).
nonisolated enum Tecla: Equatable, Sendable {
    /// ⌘. — cancel Fogar's reply.
    case cancelar
    /// Esc — discard the open take.
    case escape
    /// Return — send the open take.
    case intro
    /// ⌘V — files, or an image alone, go to the message.
    case pegar
    /// ← → — the file before or after, in the viewer.
    case izquierda, derecha

    /// The plain ⌘., ⌘V, Esc, Return or arrow of a key-down event (no other modifier; only an arrow repeats).
    static func de(_ e: NSEvent) -> Tecla? {
        guard e.type == .keyDown else { return nil }
        if e.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
            if e.keyCode == 123 { return .izquierda } // kVK_LeftArrow
            if e.keyCode == 124 { return .derecha } // kVK_RightArrow
        }
        guard !e.isARepeat else { return nil }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch mods {
        case [.command] where e.charactersIgnoringModifiers == ".": return .cancelar
        case [.command] where e.charactersIgnoringModifiers == "v": return .pegar
        case [] where e.keyCode == 53: return .escape // kVK_Escape
        case [] where e.keyCode == 36 || e.keyCode == 76: return .intro // kVK_Return, kVK_ANSI_KeypadEnter
        default: return nil
        }
    }
}

/// Counts of the history-id work in `Conversacion.releida`, read by the tests (per streamed token:
/// one lookup, no set built). Main actor, like everything in this target.
enum MedidasConversacion {
    /// Sets of history ids built: by `releida(_:anteriores:)` and by `guardarAnteriores`.
    static var conjuntosHistoria = 0
    /// `releida(_:ya:)` calls: one per view of the same conversation.
    static var consultasHistoria = 0
}

/// Where the older history goes on: the `before` of the next page (`nil`: no history id to ask
/// from) and whether there is more.
struct CursorAntiguos: Equatable {
    var antes: String?
    var mas: Bool
}

extension CursorAntiguos {
    /// From a view: its oldest history entry, and whether the agent has older.
    init(_ v: WireConversation) { self.init(antes: v.older_from, mas: v.has_older) }

    /// The same, from the view's header (`ConversationLink.cabecera`).
    init(_ c: CabeceraConversacion) { self.init(antes: c.older_from, mas: c.has_older) }
}

/// The conversation section's model: the list, the text box, the take and the one-line
/// feedback. Everything it shows comes from the agent's view and list.
@Observable
final class Conversacion {
    /// `fogar_ports::ipc::SEND_TEXT_MAX_BYTES`.
    static let textoMaxBytes = 8 * 1024

    let link: ConversationLink
    /// The state of the pull requests the replies link to (v17).
    let github: EstadosGithub
    /// The text box: the draft of `chatDeLaCaja` (`nil`: of a new conversation).
    var texto = ""
    @ObservationIgnored private var chatDeLaCaja: String?
    /// What was left unsent in the others, by conversation. Memory only.
    @ObservationIgnored private var borradores: [String?: String] = [:]
    /// The files in the box, and those left in the others. Memory only.
    /// shortcut: no limit for all the chats together; add one if somebody leaves files in many.
    private(set) var adjuntos: [Adjunto] = []
    @ObservationIgnored private var adjuntosDe: [String?: [Adjunto]] = [:]
    /// Those on their way: only their own chat waits for them.
    private(set) var subiendo: Set<UUID> = []
    /// Created for a message with files that could not go yet: the next try uses it.
    @ObservationIgnored private var creado: (id: String, agente: String?)?
    /// The images of the messages seen, small. Only this account's.
    @ObservationIgnored let miniaturas = NSCache<NSString, CGImage>()
    @ObservationIgnored let pasarela: Pasarela
    /// The file seen large, of the chat on screen.
    @ObservationIgnored let visor = Visor()
    /// Bumped when the account changes.
    private(set) var cuenta = 0
    private(set) var archivados = Archivados()
    /// Bumped when the box moves on to another draft (or account): it is a new field, or ⌘Z would
    /// bring back the text of the one before.
    private(set) var caja = 0
    private(set) var toma: Toma = .ninguna
    /// The agent chosen for the next new conversation; `nil`: the default one. Empty: not known.
    private(set) var agenteNuevo: String?
    /// The take the agent works on is this chat's, not a dictation for another app.
    @ObservationIgnored private var tomaPropia = false
    /// The chat this app's last take was dictated in (`.some(nil)`: a new one): its draft goes to
    /// that box, even with another chat open by then. `nil`: no take yet.
    @ObservationIgnored private var tomaDe: String??
    /// One sentence about the last thing that went wrong (cleared by the next action).
    private(set) var aviso: String?
    /// A text is on its way (from the box or an «Enviar ya» sent again): one at a time.
    var enviando: Bool { envios > 0 || adjuntos.contains { subiendo.contains($0.id) } }
    private var envios = 0
    /// The system's microphone prompt may be open: no second request meanwhile.
    private(set) var pidiendoPermiso = false
    /// Whether the conversation is on screen (section selected, window visible): Esc and Return
    /// only end a take then. (A reply the person asked to hear plays on out of sight.)
    var aLaVista = false
    /// The draft last copied into the box, so the same draft is not copied twice.
    @ObservationIgnored private var ultimoBorrador: String?
    /// Bumped when the draft lands in the box (the view focuses the field).
    private(set) var borradorNuevo = 0
    /// The conversation asked to open, until the agent shows it or says no: the list keeps it
    /// selected meanwhile (a later request replaces it, so fast arrows never jump back).
    private(set) var abriendo: String?
    /// «Nueva» asked for, and the one before still on screen.
    private var abriendoNueva = false
    /// What is on screen is not the conversation the agent would send to.
    private var cambiando: Bool { abriendo != nil || abriendoNueva }
    /// The last of those requests, and whether the agent took it: any view after that is where it
    /// is, even if it moved on and the one asked for never showed.
    @ObservationIgnored private var peticion = 0
    @ObservationIgnored private var confirmada = false
    /// A text sent with nothing open is creating its conversation, and nobody asked for another.
    @ObservationIgnored private var creando = false
    /// The open conversation's older entries this app already showed, oldest first: the pages of
    /// older history loaded and what the agent's bounded view left out since. Memory only.
    private(set) var anteriores: [WireEntry] = []
    /// The history ids of `anteriores`, rebuilt whenever it is written (`guardarAnteriores`,
    /// `empezarAnteriores`, its only writers): `releida` asks on every view, a token included.
    @ObservationIgnored private var idsAnteriores: Set<String> = []
    /// The permissions seen closed, of every chat, oldest first.
    private(set) var recibos: [Recibo] = []
    /// What the tray held when the account changed: a late push of it is not the next person's.
    @ObservationIgnored private var permisosDeOtro: Set<String> = []
    /// A page is on its way.
    private(set) var cargandoAntiguos = false
    /// After a page lands: the row (`Hilo`'s id) that was on top, to keep it in sight.
    private(set) var anclaPagina: Int?
    /// Pending messages whose «Quitar» is on its way.
    private(set) var quitando: Set<String> = []
    /// «Recibir avisos en este Mac» is on its way, and what went wrong with it (Ajustes says it).
    private(set) var cambiandoAvisos = false
    private(set) var errorAvisos: String?
    /// Where the next older page starts. The agent keeps no cursor: the app does. `nil` = from
    /// the view (`older_from`, `has_older`); set once entries left the view or a page landed.
    private(set) var cursor: CursorAntiguos?
    /// Every task this model starts (forgotten when done), so none is left without an owner.
    @ObservationIgnored private var tareas: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var siguienteTarea: UInt64 = 0

    init(link: ConversationLink) {
        self.link = link
        pasarela = Pasarela(socketPath: link.socketPath, verificacion: link.verificacion)
        miniaturas.countLimit = 60
        github = EstadosGithub(link: link)
        link.alCambiar = { [weak self] v in self?.actualizar(v) }
        link.alPerder = { [weak self] in self?.perdido() }
        link.alCambiarPermisos = { [weak self] items in
            guard let self else { return }
            guardarRecibos(Recibo.sumar(items.filter { !self.permisosDeOtro.contains($0.id) }, a: recibos, vista: vista), en: vista)
        }
    }

    /// The whole view: changes on every streamed token. The thread needs it; anything that needs
    /// only a field or a fact about the entries reads `cabecera`, `resumen` or `enDirecto`, which
    /// a token does not change (`ConversationLink.proyectar`).
    var vista: WireConversation? { link.vista }
    var cabecera: CabeceraConversacion? { link.cabecera }
    var resumen: ResumenEntradas { link.resumen }
    var enDirecto: String { link.enDirecto }
    var lista: [WireSummary] { link.lista }

    // MARK: Derived state

    /// The conversation connection is up (otherwise the view on screen is the last one seen).
    var vivo: Bool { link.enlace == .viva }

    /// The agent's microphone is open (its own word, never this app's guess).
    var grabando: Bool { vivo && cabecera?.activity == .recording }

    /// This chat's take is being transcribed.
    var transcribiendo: Bool { vivo && cabecera?.activity == .transcribing && tomaPropia }

    /// A turn of the open conversation runs (on any device) or a message waits: «Cancelar» makes
    /// sense.
    var cancelable: Bool {
        vivo && enCurso
    }

    /// `Self.cancelable(vista)`, from the snapshots: also with the connection down.
    private var enCurso: Bool { cabecera.map { $0.activity == .awaitingReply || resumen.turnoEnMarcha } ?? false }

    static func cancelable(_ v: WireConversation) -> Bool {
        v.activity == .awaitingReply || v.entries.contains {
            switch $0 {
            case .turn(let t): t.outcome == nil && !t.turn_id.isEmpty
            case .message(let m): m.state == .pending
            }
        }
    }

    /// Nothing written yet: a new chat, or one with no messages (never one still loading).
    var sinEmpezar: Bool {
        guard let c = cabecera else { return true }
        return c.state == .ready && resumen.vacia && anteriores.isEmpty && !hayMasAntiguos
            && !enCurso && abriendo == nil
    }

    /// Fogar is on this chat now. Stopped at a permission of it, it is the person's turn.
    func trabajando(permisos: [WireApproval]) -> Bool {
        guard enCurso else { return false }
        return !permisos.contains { $0.conversation == cabecera?.id }
    }

    func avisoLista(listo: Bool) -> AvisoLista? {
        // Connecting (the app's first moment, a short drop): not offline yet, as the box says.
        if link.enlace == .buscando { return lista.isEmpty ? .cargando : nil }
        return Self.avisoLista(vivo: vivo, listo: listo, estado: link.estadoLista, vacia: lista.isEmpty)
    }

    /// `listo`: the agent's status says the link to the gateway is ready (without it the list
    /// cannot come, and «loading» would never end).
    static func avisoLista(vivo: Bool, listo: Bool, estado: WireListState, vacia: Bool) -> AvisoLista? {
        // Offline is said also over the chats from before: they may be out of date.
        guard vivo else { return .sinAgente }
        guard listo else { return .sinGateway }
        if estado == .ready { return vacia ? .ninguna : nil }
        return estado == .failed ? .fallida : .cargando
    }

    func estadoMicro(listo: Bool) -> EstadoMicro {
        Self.estadoMicro(enlace: link.enlace, cabecera: cabecera, listo: listo)
    }

    /// `listo`: the agent's status says the link to the gateway is ready.
    static func estadoMicro(enlace: EnlaceConversacion, vista: WireConversation?, listo: Bool) -> EstadoMicro {
        estadoMicro(enlace: enlace, cabecera: vista.map { CabeceraConversacion($0) }, listo: listo)
    }

    static func estadoMicro(enlace: EnlaceConversacion, cabecera: CabeceraConversacion?, listo: Bool) -> EstadoMicro {
        switch enlace {
        case .soloAppFirmada: return .soloAppFirmada
        case .viva: break
        default: return .sinConexion
        }
        guard let v = cabecera, listo else { return .sinConexion }
        switch v.mic {
        case .notDetermined: return .pedirPermiso
        case .denied, .restricted: return .denegado
        case .unknown: return .desconocido
        case .granted: break
        }
        // The agent reports the transcriber `up` while it can dictate (online, with an account),
        // and `down` for a while after the gateway said it cannot transcribe (4901).
        return v.transcriber == .up ? .listo : .sinTranscriptor
    }

    /// Text that may be sent now (trimmed, within the agent's limit, no take open), to the
    /// conversation on screen: `send_text` names none.
    var puedeEnviar: Bool {
        let t = texto.trimmingCharacters(in: .whitespacesAndNewlines)
        return !(t.isEmpty && adjuntos.isEmpty) && vivo && toma == .ninguna && !enviando && !cambiando
            && adjuntos.allSatisfy { $0.listo != nil } && problemas.isEmpty
    }

    /// Files can go in this box: the gateway takes them, and nothing is being said into it.
    var puedeAdjuntar: Bool { vivo && !enToma && !transcribiendo && archivados.adjuntos != nil && cabecera?.read_only != true }

    var problemas: [UUID: String] { archivados.adjuntos.map { Adjuntar.problemas(adjuntos, $0) } ?? [:] }

    /// «Enviar ya»: text to send while Fogar answers in the open conversation (the answer is cut).
    var puedeEnviarYa: Bool { puedeEnviar && cabecera?.id != nil && cancelable }

    /// The agents «Nueva» offers (only names safe to show; empty = just «Nueva»).
    var agentes: [String] { vivo ? (cabecera?.agents ?? []).compactMap(Textos.nombreSeguro) : [] }

    /// Older entries can be asked for: there are more, room here, and a history id to ask from
    /// (or, from the view itself, none: the agent then reads the conversation again).
    var hayMasAntiguos: Bool {
        guard vivo, let v = cabecera, v.id != nil, v.state == .ready, anteriores.count < Self.anterioresMax, let c = desde else { return false }
        return c.mas && (c.antes != nil || (cursor == nil && !resumen.conHistoria))
    }

    /// History, as the agent's: a past message or a turn without a run id.
    static func esHistoria(_ e: WireEntry) -> Bool {
        switch e {
        case .message(let m): m.state == .past
        case .turn(let t): t.turn_id.isEmpty
        }
    }

    /// Changes whenever another page may be asked for (the history scrolled to the top asks again).
    var claveAntiguos: String { "\(cabecera?.id ?? "")|\(desde?.antes ?? "")|\(anteriores.count)|\(hayMasAntiguos)" }

    /// Where the next page starts now (internal so the tests can compare it).
    var desde: CursorAntiguos? { cursor ?? cabecera.map { CursorAntiguos($0) } }

    /// The open conversation's first message, when the app has its start (nothing older to
    /// load): a name for one the gateway has not titled (`Textos.tituloConversacion`).
    var primerMensaje: String? {
        guard let v = cabecera, v.id != nil, desde?.mas == false else { return nil }
        // `Self.primerMensaje(anteriores + vista.entries)`, without joining the two.
        return Self.primerMensaje(anteriores) ?? resumen.primerMensaje
    }

    static func primerMensaje(_ entradas: [WireEntry]) -> String? {
        for case .message(let m) in entradas { return m.enUnaLinea }
        return nil
    }

    /// Older entries kept at most (about 25 pages).
    static let anterioresMax = 500
    /// Withdraw, older pages and the notification device wait for a gateway call in the agent
    /// (its `http_timeout` plus queueing, ~15 s): a little longer here.
    static let plazoAccion = Duration.seconds(20)

    // MARK: The agent's view

    /// Called before `link.vista` moves on to `v` (so `vista` is still the previous view).
    private func actualizar(_ v: WireConversation) {
        // A new chat that gets its name on being written in is the same one.
        if vista?.id != v.id, !(vista?.id == nil && creando) { visor.cerrar() }
        seguirArchivos(v)
        cambiarCaja(a: v.id)
        guardarRecibos(recibos, en: v)
        if v.id != nil, agenteNuevo != nil { agenteNuevo = nil }
        if confirmada || v.id == abriendo { abriendo = nil }
        if confirmada || v.id == nil { abriendoNueva = false }
        confirmada = false
        var releida = false
        if let antes = vista, antes.id == v.id, v.id != nil, !Self.releida(v.entries, ya: idsAnteriores),
           let caidas = Self.caidas(antes: antes.entries, ahora: v.entries) {
            if !caidas.isEmpty {
                // Before any page, the next one starts where the view did then (not at the newer
                // `older_from`, which would repeat what just left).
                if cursor == nil { cursor = CursorAntiguos(antes) }
                guardarAnteriores(anteriores + caidas)
            }
        } else {
            // Another conversation, or this one read again (a resync): what was kept no longer
            // joins up, and paging starts again from the view.
            empezarAnteriores()
            releida = true
        }
        // The draft (a reviewed take or an automatic cut) goes to the box, never sent on its own.
        if let d = v.draft, d != ultimoBorrador {
            ultimoBorrador = d
            let suyo = tomaDe ?? chatDeLaCaja
            if suyo == chatDeLaCaja {
                let actual = Self.limpio(texto)
                texto = actual.isEmpty ? d : actual + " " + d
                borradorNuevo += 1
            } else {
                aCaja(d, de: suyo)
                aviso = Textos.dictadoEnSuChat
            }
        } else if v.draft == nil {
            ultimoBorrador = nil
        }
        // After `capture_started`, any view without `recording` means the take is over (cut by the
        // agent, or ended): the agent pushes the newest view only, never an older one. This relies
        // on the core publishing the `recording` view BEFORE it answers `capture_started` (asked
        // of S2 3b in the orchestrator's issue on that order); until then a stale `idle` view
        // right after the answer would end the take here.
        if v.activity != .recording {
            switch toma {
            case .abierta, .cerrando: toma = .ninguna
            default: break
            }
            if v.activity != .transcribing, toma == .ninguna { tomaPropia = false }
        }
        // A view read again carries its history without the gateway's ids: «gone» cannot be told
        // from «delivered» by id, and sending again would cut the reply to that same message.
        if releida || vista?.state != .ready { reenviosACaja(otra: vista?.id != v.id) } else if !reenvios.isEmpty { resolverReenvios(v) }
    }

    private func guardarRecibos(_ r: [Recibo], en v: WireConversation?) {
        var r = r
        if let v { for i in r.indices { r[i].situar(en: v) } }
        if r != recibos { recibos = r } // most pushes change nothing: the thread is not drawn again
    }

    /// The box goes on to conversation `id`: what it held stays with the one before.
    private func cambiarCaja(a id: String?) {
        guard id != chatDeLaCaja else { return }
        if id == creado?.id { creado = nil } // it is one more chat from now on
        let suyo = borradores.removeValue(forKey: id)
        let suyos = adjuntosDe.removeValue(forKey: id) ?? []
        let anterior = chatDeLaCaja
        // Nobody asked to change, so what is typed goes on: the first view, the conversation just
        // created, or the one open gone (its draft would have no row to come back from).
        let cerrada = id == nil && !cambiando
        let sigue = vista == nil || cerrada || (anterior == nil && creando)
        chatDeLaCaja = id
        creando = false
        if sigue {
            if tomaDe == .some(anterior) { tomaDe = .some(id) }
            if cerrada {
                for r in reenvios.values { aCaja(r.texto, de: id) }
                reenvios = [:]
                if !Self.limpio(texto).isEmpty || !adjuntos.isEmpty { aviso = Textos.conversacionCerrada }
            }
            if let suyo { aCaja(suyo, de: id) }
            adjuntos += suyos
            return
        }
        if !Self.limpio(texto).isEmpty { borradores[anterior] = texto }
        texto = suyo ?? ""
        if !adjuntos.isEmpty { adjuntosDe[anterior] = adjuntos }
        adjuntos = suyos
        caja += 1
    }

    private static func limpio(_ t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The conversation connection dropped: the agent ended any take with it (`discard`). The
    /// views after it are read again, so an «Enviar ya» on its way goes back to the box.
    private func perdido() {
        toma = .ninguna
        tomaPropia = false
        abriendo = nil
        abriendoNueva = false
        if agenteNuevo != nil { agenteNuevo = "" }
        reenviosACaja()
    }

    /// Signed out, or another account: the text of whoever was here goes. `ultimoBorrador` stays:
    /// a late view still carrying their draft must not copy it again.
    func olvidarCuenta() {
        cuenta += 1
        panelGuardar?.cancel(nil)
        visor.cerrar()
        archivados.cerrar()
        archivados = Archivados()
        caja += 1
        texto = ""
        borradores = [:]
        adjuntos = []
        adjuntosDe = [:]
        creado = nil
        miniaturas.removeAllObjects()
        tomaDe = nil
        abriendo = nil
        abriendoNueva = false
        agenteNuevo = nil
        creando = false
        reenvios = [:]
        aviso = nil
        recibos = []
        permisosDeOtro = Set((link.permisos?.items ?? []).map(\.id))
        github.olvidar()
        link.olvidarCuenta()
        if vista == nil { chatDeLaCaja = nil }
        empezarAnteriores()
    }

    // MARK: Older entries

    /// What the agent's bounded view left out between two views of the same conversation: the
    /// entries before the new first one. `nil` when the new view does not follow on from the old
    /// (the new first entry is not there): what was kept no longer joins up.
    static func caidas(antes: [WireEntry], ahora: [WireEntry]) -> [WireEntry]? {
        guard let primera = ahora.first else { return antes.isEmpty ? [] : nil }
        guard let d = antes.firstIndex(where: { mismaEntrada($0, primera) }) else { return nil }
        // A message still waiting leaves only when withdrawn or delivered (it moves to the end).
        return antes[..<d].filter { if case .message(let m) = $0 { m.state != .pending } else { true } }
    }

    /// `b` (newer view) is `a`: by history id for history, by the gateway's id for live entries.
    /// Never by text (the agent may cut it, and two entries may say the same).
    static func mismaEntrada(_ a: WireEntry, _ b: WireEntry) -> Bool {
        if historia(a) != nil || historia(b) != nil { return historia(a) == historia(b) }
        switch (a, b) {
        case (.message(let x), .message(let y)): return !x.id.isEmpty && x.id == y.id
        case (.turn(let x), .turn(let y)): return !x.turn_id.isEmpty && x.turn_id == y.turn_id
        default: return false
        }
    }

    static func historia(_ e: WireEntry) -> String? {
        switch e {
        case .message(let m): m.history_id
        case .turn(let t): t.history_id
        }
    }

    /// The view holds history the app already kept: the agent read it again (a resync).
    static func releida(_ entradas: [WireEntry], anteriores: [WireEntry]) -> Bool {
        MedidasConversacion.conjuntosHistoria += 1
        return releida(entradas, ya: Set(anteriores.compactMap(historia)))
    }

    /// The same, with the history ids of what was kept already gathered (`idsAnteriores`).
    static func releida(_ entradas: [WireEntry], ya: Set<String>) -> Bool {
        MedidasConversacion.consultasHistoria += 1
        return entradas.contains { historia($0).map(ya.contains) ?? false }
    }

    /// Keeps at most `anterioresMax`, the oldest going first (no more pages after that: they
    /// would leave a gap).
    private func guardarAnteriores(_ e: [WireEntry]) {
        anteriores = Array(e.suffix(Self.anterioresMax))
        idsAnteriores = Set(anteriores.compactMap(Self.historia))
        MedidasConversacion.conjuntosHistoria += 1
    }

    private func empezarAnteriores() {
        if !anteriores.isEmpty {
            anteriores = []
            idsAnteriores = []
        }
        if cursor != nil { cursor = nil }
        if anclaPagina != nil { anclaPagina = nil }
    }

    /// The page before the cursor (scrolled to the top of the history), named (`before`) so the
    /// agent never guesses; `nil` only from the view with none of its history left (the agent
    /// reads it again). Its own connection: it waits on the gateway, and a Cancel never waits
    /// behind it.
    func verMasAntiguos() async {
        guard hayMasAntiguos, !cargandoAntiguos, let abierta = vista?.id else { return }
        let antes = desde?.antes
        // Automatic (scrolled to the top): never clears another notice, and a passing state
        // (busy, not ready) says nothing; the next scroll to the top asks again.
        cargandoAntiguos = true
        defer { cargandoAntiguos = false }
        do {
            switch try await link.pedirAparte(.loadOlder(WireLoadOlder(before: antes)), plazo: Self.plazoAccion) {
            case .olderPage(let p):
                // Only for the conversation still open, and still asked from where paging is.
                guard p.conversation == abierta, vista?.id == abierta, desde?.antes == antes else { return }
                let arriba = -anteriores.count
                guardarAnteriores(p.entries + anteriores)
                cursor = CursorAntiguos(antes: p.next, mas: p.has_more)
                if !p.entries.isEmpty { anclaPagina = arriba }
            // Nothing to page from (history without ids): stop quietly, the load was automatic.
            case .actionRefused(let r) where r.reason == .noHistoryId:
                if vista?.id == abierta, desde?.antes == antes { cursor = CursorAntiguos(antes: nil, mas: false) }
            case .actionRefused(let r) where r.reason == .busy || r.reason == .notReady: break
            case .actionRefused(let r): aviso = Textos.rechazoAccion(r.reason)
            case .refused(let r): aviso = Textos.rechazo(r.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    // MARK: Withdraw

    /// «Quitar» a pending message (mine or another device's). It disappears with the next view;
    /// one that had already started stays, quietly (the agent answers `withdrawn` all the same).
    func quitar(_ id: String) async {
        guard vivo, !id.isEmpty, !quitando.contains(id) else { return }
        quitando.insert(id)
        aviso = nil
        defer { quitando.remove(id) }
        do {
            switch try await link.pedirAparte(.withdraw(WireWithdraw(message_id: id)), plazo: Self.plazoAccion) {
            case .withdrawn: break
            case .actionRefused(let r): aviso = Textos.rechazoAccion(r.reason)
            case .refused(let r): aviso = Textos.rechazo(r.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    // MARK: Pending messages

    /// The messages waiting for Fogar to finish, in order. They stay over the box, not in the
    /// thread (where the reply would push them out of sight), until delivered or withdrawn.
    static func pendientes(_ entradas: [WireEntry]) -> [WireMessage] {
        entradas.compactMap { e -> WireMessage? in
            guard case .message(let m) = e, m.state == .pending else { return nil }
            return m
        }
    }

    /// The entry waits over the box instead of in the thread.
    static func esPendiente(_ e: WireEntry) -> Bool {
        if case .message(let m) = e { m.state == .pending } else { false }
    }

    /// A pending message whose «Enviar ya» is on its way: withdrawn, it is sent again cutting the
    /// reply once the view shows it gone. Its text never depends on the view (memory only).
    struct Reenvio: Equatable {
        let texto: String
        let conversacion: String
    }

    /// By message id.
    private(set) var reenvios: [String: Reenvio] = [:]

    /// What a view says of a withdrawn «Enviar ya».
    enum DestinoReenvio: Equatable {
        /// Still pending (the withdraw has not shown yet): wait for the next view.
        case esperar
        /// Gone: send it again, cutting the reply.
        case enviar
        /// It had already started (`withdraw` changes nothing then): nothing to send.
        case nada
        /// Another conversation is open now: the text goes to its own box, never to this one.
        case caja
    }

    static func destinoReenvio(_ id: String, de conversacion: String, en v: WireConversation) -> DestinoReenvio {
        guard v.id == conversacion else { return .caja }
        for case .message(let m) in v.entries where m.id == id {
            return m.state == .pending ? .esperar : .nada
        }
        return .enviar
    }

    /// «Enviar ya» on a pending message: only mine (sent again it is mine), with an id, in the open
    /// conversation, one way out at a time.
    func puedeEnviarYa(pendiente m: WireMessage) -> Bool {
        // Not while it loads: what is on screen may be from before, and the message already gone.
        // Withdrawn, its files would be gone: they are not in the view.
        vivo && m.attachments.isEmpty && m.mine && m.state == .pending && !m.id.isEmpty && cabecera?.id != nil && cabecera?.read_only == false
            && cabecera?.state == .ready
            && reenvios.isEmpty && !enviando && !quitando.contains(m.id) // one at a time: a second would cut the first
    }

    /// «Enviar ya» on a pending message of mine. The protocol has no «this one now»: the message is
    /// withdrawn and, once the view shows it gone, sent again with `interrupt` (the reply is cut).
    /// If it had already started it is not sent twice; if sending fails it goes back to the box.
    func enviarYa(pendiente m: WireMessage) async {
        guard puedeEnviarYa(pendiente: m), let c = vista?.id else { return }
        reenvios[m.id] = Reenvio(texto: m.text, conversacion: c)
        aviso = nil
        do {
            let r = try await link.pedirAparte(.withdraw(WireWithdraw(message_id: m.id)), plazo: Self.plazoAccion)
            if case .withdrawn = r {
                // The view may already say it (pushed before the answer).
                if let v = vista { resolverReenvios(v) }
                return
            }
            // Already sent to the box meanwhile (a drop or a resync): keep that notice, it says
            // where the text is.
            guard reenvios[m.id] != nil else { return }
            switch r {
            case .actionRefused(let x): aviso = Textos.rechazoAccion(x.reason)
            case .refused(let x): aviso = Textos.rechazo(x.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
            // Refused: it stays pending, nothing to send.
            reenvios[m.id] = nil
        } catch {
            // Unknown whether it went: the next views decide (gone: sent; delivered: nothing).
            aviso = Textos.fallo(error)
        }
    }

    /// Each new view settles the «Enviar ya» on their way.
    private func resolverReenvios(_ v: WireConversation) {
        for (id, r) in reenvios {
            switch Self.destinoReenvio(id, de: r.conversacion, en: v) {
            case .esperar: break
            case .nada: reenvios[id] = nil
            case .enviar:
                reenvios[id] = nil
                lanzar { [weak self, cuenta] in await self?.reenviar(r, de: cuenta) }
            case .caja:
                reenvios[id] = nil
                aCaja(r.texto, de: r.conversacion)
                aviso = Textos.reenvioEnLaCaja
            }
        }
    }

    /// Sent again only while its conversation is the open one and the connection is up.
    static func reenviable(_ r: Reenvio, vivo: Bool, abierta: String?) -> Bool {
        vivo && abierta == r.conversacion
    }

    /// Every «Enviar ya» on its way goes back to the box, never sent: what comes next cannot say
    /// whether the withdraw took it away or it had already been delivered.
    private func reenviosACaja(otra: Bool = false) {
        guard !reenvios.isEmpty else { return }
        for r in reenvios.values { aCaja(r.texto, de: r.conversacion) }
        reenvios = [:]
        aviso = otra ? Textos.reenvioEnLaCaja : Textos.reenvioEnLaCajaSinSaber
    }

    /// `send_text` names no conversation and this runs in its own task: only while the one it
    /// came from is still open, else it goes to the box. Never to the box of the next account.
    private func reenviar(_ r: Reenvio, de quien: Int) async {
        guard cuenta == quien else { return }
        let t = r.texto
        let suya = r.conversacion
        guard !cambiando, Self.reenviable(r, vivo: vivo, abierta: vista?.id) else {
            aCaja(t, de: suya)
            aviso = Textos.reenvioEnLaCaja
            return
        }
        envios += 1
        defer { envios -= 1 }
        do {
            let r = try await link.pedir(.sendText(WireSendText(text: t, interrupt: true)))
            guard cuenta == quien else { return }
            switch r {
            case .textAccepted: return
            case .textRefused(let x): aviso = Textos.rechazoTexto(x.reason)
            case .refused(let x): aviso = Textos.rechazo(x.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            guard cuenta == quien else { return }
            aviso = Textos.fallo(error)
        }
        // Withdrawn and not sent: never lost, it waits in the box.
        aCaja(t, de: suya)
    }

    /// Puts `t` in the box of conversation `id` after what is there (on screen, the view focuses
    /// the field).
    private func aCaja(_ t: String, de id: String?) {
        let enPantalla = id == chatDeLaCaja
        let actual = Self.limpio(enPantalla ? texto : borradores[id] ?? "")
        let junto = actual.isEmpty ? t : actual + "\n" + t
        if enPantalla {
            texto = junto
            borradorNuevo += 1
        } else {
            borradores[id] = junto
        }
    }

    // MARK: Listen (v8)

    /// «Escuchar» or «Parar» is on its way (one at a time).
    private(set) var pidiendoEscucha = false

    /// A finished reply with text, and an id to name it by.
    static func escuchable(_ t: WireTurn) -> Bool {
        t.outcome != nil && t.conTexto && (t.history_id?.isEmpty == false || !t.turn_id.isEmpty)
    }

    /// The turn at `i` goes on in a later row (a message `steer` folded into it splits it): only
    /// that last part offers «Escuchar» by the live id, which names the last part's reply.
    static func sigueMasAbajo(_ entradas: [WireEntry], en i: Int) -> Bool {
        guard entradas.indices.contains(i), case .turn(let t) = entradas[i], !t.turn_id.isEmpty else { return false }
        return entradas[(i + 1)...].contains { if case .turn(let u) = $0 { u.turn_id == t.turn_id } else { false } }
    }

    /// The request for reply `t`: history by its history id, a live reply by its run id.
    static func peticionEscucha(_ t: WireTurn, en conversacion: String) -> WireListen {
        if let h = t.history_id, !h.isEmpty { return WireListen(conversation: conversacion, turn_id: nil, history_id: h) }
        return WireListen(conversation: conversacion, turn_id: t.turn_id, history_id: nil)
    }

    /// What the view's `listen` says of reply `t` shown in `conversacion`. The listen names its
    /// conversation (it plays on when another is opened), then the live run id (if any) and the
    /// history id it plays (once known): either one names the row.
    static func escucha(de t: WireTurn, en l: WireListenView?, conversacion: String?) -> WireListenState? {
        guard let l, l.conversation == conversacion else { return nil }
        let porTurno = !t.turn_id.isEmpty && t.turn_id == l.turn_id
        let porHistoria = t.history_id.map { !$0.isEmpty && $0 == l.history_id } ?? false
        return porTurno || porHistoria ? l.state : nil
    }

    func escucha(de t: WireTurn) -> WireListenState? {
        vivo ? Self.escucha(de: t, en: cabecera?.listen, conversacion: cabecera?.id) : nil
    }

    /// A reply the person asked to hear loads or plays, in any conversation: «Parar» is offered
    /// wherever they are (top band, menu bar). Only their Parar, a take, another reply, sign-out or
    /// quitting stop it; hiding or switching never does.
    var sonando: Bool {
        guard vivo, let e = cabecera?.listen?.state else { return false }
        return e == .loading || e == .playing
    }

    /// The reply offers «Escuchar»: finished, with text, in an open conversation the account may use.
    func puedeEscuchar(_ t: WireTurn) -> Bool {
        vivo && cabecera?.id != nil && cabecera?.read_only == false && Self.escuchable(t)
    }

    /// Ask the agent to play reply `t` (the one playing before stops). On the subscribed
    /// connection: the listen belongs to the connection that asked.
    func escuchar(_ t: WireTurn) async {
        guard puedeEscuchar(t), let c = vista?.id else { return }
        await pedirEscucha(.listen(Self.peticionEscucha(t, en: c)))
    }

    /// A stop is on its way (at most one; never held up by a listen in flight: it queues
    /// behind it on the connection).
    @ObservationIgnored private var parando = false

    func pararEscucha() async {
        guard vivo, !parando else { return }
        parando = true
        await responderEscucha(.stopListening)
        parando = false
    }

    private func pedirEscucha(_ r: WireRequest) async {
        guard !pidiendoEscucha else { return }
        pidiendoEscucha = true
        await responderEscucha(r)
        pidiendoEscucha = false
    }

    private func responderEscucha(_ r: WireRequest) async {
        aviso = nil
        do {
            switch try await link.pedir(r) {
            case .listenStarted, .listenStopped: break
            case .actionRefused(let x): aviso = Textos.rechazoAccion(x.reason)
            case .refused(let x): aviso = Textos.rechazo(x.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    // MARK: Steps

    /// A step's texts, asked when it is unfolded (the view carries only its header).
    func entradaSalida(_ t: WireTurn, paso: UInt32) async -> TextosPaso {
        let turno = Pasos.turno(t)
        guard vivo, !turno.isEmpty else { return .fallo }
        do {
            guard case .stepIo(let io) = try await link.pedir(.stepIo(WireStepIoRequest(turn: turno, step: paso)))
            else { return .fallo }
            return io.found ? .textos(io) : .sinTextos
        } catch {
            return .fallo
        }
    }

    // MARK: Notices

    /// «Recibir avisos en este Mac». The switch shows the view's `notify_device`, never a guess.
    func avisos(_ on: Bool) async {
        guard vivo, vista?.notify_device != nil, !cambiandoAvisos else { return }
        cambiandoAvisos = true
        errorAvisos = nil
        defer { cambiandoAvisos = false }
        do {
            switch try await link.pedirAparte(.setNotifyDevice(WireSetNotifyDevice(on: on)), plazo: Self.plazoAccion) {
            case .notifyDeviceSet: break
            case .actionRefused(let r): errorAvisos = Textos.rechazoAccion(r.reason)
            case .refused(let r): errorAvisos = Textos.rechazo(r.reason)
            default: errorAvisos = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            errorAvisos = Textos.fallo(error)
        }
    }

    // MARK: The list

    /// Show conversation `id` (from the list); its history arrives in the next views.
    func abrir(_ id: String) async {
        // On the open one already, unless another was asked for: the agent would move to it.
        guard vivo, cambiando || vista?.id != id else { return }
        aviso = nil
        abriendo = id
        abriendoNueva = false
        await cambiar(.openConversation(WireOpen(id: id)), a: id)
    }

    /// «Nueva»: nothing open; the next text starts a conversation, with `agente` (one of
    /// `agentes`; `nil` = the gateway's default).
    func nueva(agente: String? = nil) async {
        guard vivo else { return }
        aviso = nil
        abriendo = nil
        abriendoNueva = true
        await cambiar(.newConversation(WireNewConversation(agent: agente)), a: nil, agente: agente)
    }

    /// Asks the agent to move to `id`; settled here when it says no or no new view is due.
    /// `sigue`: what is in the box goes on with it.
    @discardableResult
    private func cambiar(_ r: WireRequest, a id: String?, agente: String? = nil, sigue: Bool = false) async -> Bool {
        peticion += 1
        let esta = peticion
        confirmada = false
        creando = sigue
        let ok = await pedirSimple(r)
        guard esta == peticion else { return ok }
        if ok { agenteNuevo = agente }
        if !ok || vista?.id == id {
            abriendo = nil
            abriendoNueva = false
        } else {
            confirmada = true
        }
        return ok
    }

    /// A request answered `conversation_opened`; anything else is said in the line.
    private func pedirSimple(_ r: WireRequest) async -> Bool {
        do {
            switch try await link.pedir(r) {
            case .conversationOpened: return true
            case .actionRefused(let x): aviso = Textos.rechazoAccion(x.reason)
            case .refused(let x): aviso = Textos.rechazo(x.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
        return false
    }

    // MARK: Text

    /// `ya` («Enviar ya»): Fogar's answer in progress is cut (`interrupted`) and this goes next;
    /// otherwise it waits its turn.
    func enviar(ya: Bool = false) async {
        guard ya ? puedeEnviarYa : puedeEnviar else { return }
        let t = Self.limpio(texto)
        let suya = chatDeLaCaja
        let mia = caja
        guard t.utf8.count <= Self.textoMaxBytes else { aviso = Textos.rechazoTexto(.tooLong); return }
        aviso = nil
        if !adjuntos.isEmpty { return await enviarConArchivos(t, ya: ya, de: suya, caja: mia) }
        envios += 1
        defer { envios -= 1 }
        if suya == nil { creando = true }
        do {
            switch try await link.pedir(.sendText(WireSendText(text: t, interrupt: ya))) {
            case .textAccepted:
                vaciar(t, de: suya, caja: mia)
            case .textRefused(let r): aviso = Textos.rechazoTexto(r.reason)
            case .refused(let r): aviso = Textos.rechazo(r.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    /// Sent: only now, a refused text stays in the box to try again. Another chat may have opened
    /// meanwhile (then it waits among the drafts), or the box gone on with it.
    private func vaciar(_ t: String, de suya: String?, caja mia: Int) {
        if suya != chatDeLaCaja, let b = borradores[suya], let queda = Self.resto(b, tras: t) {
            borradores[suya] = queda.isEmpty ? nil : queda
        } else if suya == chatDeLaCaja || mia == caja, let queda = Self.resto(texto, tras: t) {
            texto = queda
        }
    }

    /// What was written or said after `t` while it went; nil, the box holds something else.
    private static func resto(_ s: String, tras t: String) -> String? {
        let s = limpio(s)
        if s == t { return "" }
        guard !t.isEmpty, s.hasPrefix(t), s.dropFirst(t.count).first?.isWhitespace == true else { return nil }
        return limpio(String(s.dropFirst(t.count)))
    }

    // MARK: Files

    func adjuntar(_ origenes: [OrigenAdjunto]) {
        guard puedeAdjuntar, let l = archivados.adjuntos else { return }
        aviso = nil
        // One too many is seen, and any of them can go; the rest would fill the window.
        let caben = origenes.prefix(max(0, l.count + 1 - adjuntos.count))
        if caben.count < origenes.count { aviso = "Son demasiados archivos: como mucho van \(l.count) por mensaje." }
        let nuevos = caben.map { (Adjunto(nombre: $0.nombre), $0) }
        adjuntos += nuevos.map(\.0)
        lanzar { [weak self] in
            for (a, o) in nuevos { // one at a time: each photo takes its memory
                let e = await Adjuntar.preparar(o, l)
                self?.cambiarAdjunto(a.id) { $0.estado = e }
            }
        }
    }

    /// Text is the field's to paste, also when it comes with a picture of itself (a spreadsheet).
    func pegar(_ p: NSPasteboard) -> Bool {
        guard puedeAdjuntar else { return false }
        let o = OrigenAdjunto.de(p)
        if case .imagen? = o.first, p.string(forType: .string) != nil { return false }
        adjuntar(o)
        return !o.isEmpty
    }

    /// One on its way stays: it may be there already.
    func quitarAdjunto(_ id: UUID) {
        adjuntos.removeAll { $0.id == id && !subiendo.contains(id) }
        if !adjuntos.contains(where: { $0.id == id }) { visor.olvidar(id.uuidString) }
    }

    /// Its box may be another by now.
    private func cambiarAdjunto(_ id: UUID, _ f: (inout Adjunto) -> Void) {
        if let i = adjuntos.firstIndex(where: { $0.id == id }) { return f(&adjuntos[i]) }
        for k in adjuntosDe.keys {
            if let i = adjuntosDe[k]?.firstIndex(where: { $0.id == id }) { return f(&adjuntosDe[k]![i]) }
        }
    }

    /// Files go straight to the gateway, which wants a chat that exists: a new one is created and
    /// opened first. Whatever fails, text and files stay in the box; never sent twice alone.
    private func enviarConArchivos(_ t: String, ya: Bool, de suya: String?, caja mia: Int) async {
        let van = adjuntos
        let listos = van.compactMap(\.listo)
        let quien = cuenta
        let ids = Set(van.map(\.id))
        subiendo.formUnion(ids)
        defer { subiendo.subtract(ids) }
        do throws(FalloPasarela) {
            var chat = suya
            if chat == nil {
                do throws(FalloPasarela) { chat = try await crearChat() } catch {
                    if cuenta == quien { aviso = "No se envió. " + error.texto }
                    return
                }
                guard cuenta == quien, let chat else { return }
                // Asked for another meanwhile: they stay in the box of a new one.
                guard chatDeLaCaja == nil, !cambiando else {
                    aviso = "No se envió: abriste otro chat. Tu mensaje sigue en «Nuevo»."
                    return
                }
                abriendo = chat
                guard await cambiar(.openConversation(WireOpen(id: chat)), a: chat, sigue: true) else { return }
                creado = nil
            }
            guard let chat, let cuerpo = await Adjuntar.cuerpo(t, listos, ya: ya), cuenta == quien else { return }
            let (estado, datos) = try await pasarela.enviar(cuerpo, a: chat) { [weak self] in self?.cuenta == quien }
            guard cuenta == quien else { return }
            guard (200..<300).contains(estado) else {
                let d = RechazoAdjuntos(datos)
                let frase = Textos.falloAdjuntos(.rechazado(estado, codigo: d.code), d)
                if let i = d.index, van.indices.contains(i) {
                    cambiarAdjunto(van[i].id) { $0.estado = .no(frase) }
                } else {
                    aviso = frase
                }
                return
            }
            adjuntos.removeAll { ids.contains($0.id) }
            for k in adjuntosDe.keys { adjuntosDe[k]?.removeAll { ids.contains($0.id) } }
            // A new one has its own box by now, on screen or among the drafts, unless another chat
            // was opened before this one was seen.
            vaciar(t, de: chatDeLaCaja == chat || borradores[chat] != nil ? chat : suya, caja: mia)
        } catch {
            guard cuenta == quien else { return }
            aviso = Textos.falloAdjuntos(error, nil)
        }
    }

    /// The files of a message, as the chat shows them. Which file each one is does not change when
    /// its row shows another message (rows go by position).
    func archivos(de m: WireMessage) -> [ArchivoHilo] {
        let suyo = clave(m.id.isEmpty ? m.history_id ?? "" : m.id)
        // The gateway knows a message by its history id and, until then, by the one it gave.
        let mensaje = m.history_id ?? m.id
        return m.attachments.map { a in
            ArchivoHilo(id: "\(suyo)/\(a.index)", sitio: sitio(mensaje, a.index), nombre: a.name, mime: a.mime, bytes: Int(a.size),
                        ancho: a.width, alto: a.height)
        }
    }

    /// The files Fogar left in a reply, in its order. Each names its own message (`WireReplyFile`);
    /// one still on its way has no index, and goes by its place in the turn.
    func archivos(de t: WireTurn) -> [ArchivoHilo] {
        var vistos = Set<String>()
        return t.files.enumerated().compactMap { n, a in
            let suyo = sitio(a.message_id ?? "", a.index)
            let id = if let suyo { "\(clave(suyo.mensaje))/\(suyo.indice)" } else { "\(clave(t.turn_id.isEmpty ? t.history_id ?? "" : t.turn_id))/-\(n)" }
            guard vistos.insert(id).inserted else { return nil }
            return ArchivoHilo(id: id, sitio: suyo, nombre: Adjuntar.nombreArchivo(a.name, mime: a.mime), mime: a.mime, bytes: Int(a.size),
                               ancho: a.width, alto: a.height, deFogar: true,
                               // Without what to ask with, it did not come.
                               fallo: a.error.map(FalloVisor.init(codigo:)) ?? (suyo == nil ? .noEntregado : nil))
        }
    }

    private func clave(_ mensaje: String) -> String { "\(cuenta)/\(cabecera?.id ?? "")/\(mensaje)" }

    private func sitio(_ mensaje: String, _ indice: UInt32?) -> ArchivoHilo.Sitio? {
        guard let chat = cabecera?.id, !mensaje.isEmpty, let indice else { return nil }
        return .init(chat: chat, mensaje: mensaje, indice: indice)
    }

    /// An image, as small as it is shown.
    func miniatura(_ a: ArchivoHilo) async throws(FalloPasarela) -> CGImage {
        guard let s = a.sitio, a.fallo == nil else { throw .ilegible }
        let clave = a.id as NSString
        if let ya = miniaturas.object(forKey: clave) { return ya }
        let quien = cuenta
        let d = try await pasarela.archivo(s.indice, de: s.mensaje, en: s.chat) { [weak self] in self?.cuenta == quien }
        guard let i = await Adjuntar.pequena(d, lado: a.deFogar ? 640 : 440), cuenta == quien else { throw .ilegible }
        miniaturas.setObject(i, forKey: clave)
        return i
    }

    /// A file of the chat for the viewer. It goes on being that one, of this account, whatever
    /// is on screen later. nil: it cannot be asked for.
    func archivo(_ a: ArchivoHilo) -> ArchivoVisible? {
        guard let s = a.sitio, a.fallo == nil else { return nil }
        let quien = cuenta
        return ArchivoVisible(id: a.id, nombre: a.nombre, mime: a.mime, bytes: a.bytes) { [weak self, pasarela] sigue throws(FalloPasarela) in
            let d = try await pasarela.archivo(s.indice, de: s.mensaje, en: s.chat) { self?.cuenta == quien && sigue() }
            guard self?.cuenta == quien else { throw .sinConexion }
            return d
        }
    }

    /// Seen large, with the other files of its message or reply at hand.
    func ver(_ a: ArchivoHilo, entre todos: [ArchivoHilo]) {
        let todos = todos.compactMap(archivo)
        guard let i = todos.firstIndex(where: { $0.id == a.id }) else { aviso = "Este archivo todavía no se puede abrir. Prueba dentro de un momento."; return }
        visor.abrir(todos, en: i)
    }

    /// Before the view moves on to `v`: a file on its way that came, or one that went, changes the
    /// height of its reply, and the viewer may have that reply open.
    private func seguirArchivos(_ v: WireConversation) {
        guard let antes = vista, antes.id == v.id, v.id != nil else { return }
        func turnos(_ e: [WireEntry]) -> [WireTurn] { e.compactMap { if case .turn(let t) = $0 { t } else { nil } } }
        func conArchivos(_ e: [WireEntry]) -> [[WireReplyFile]] { e.compactMap { if case .turn(let t) = $0, !t.files.isEmpty { t.files } else { nil } } }
        guard conArchivos(antes.entries) != conArchivos(v.entries) else { return } // each token goes by here
        let ya = turnos(antes.entries), van = turnos(v.entries)
        func mismo(_ a: WireTurn, _ b: WireTurn) -> Bool {
            !a.turn_id.isEmpty && a.turn_id == b.turn_id || a.history_id?.isEmpty == false && a.history_id == b.history_id
        }
        // One on its way that did not say its message comes with the whole chat read again: its reply
        // is history then, with another id and none to go by.
        if ya.contains(where: { t in !t.files.isEmpty && !van.contains { mismo($0, t) } })
            || van.contains(where: { t in ya.contains { mismo($0, t) && $0.files != t.files } }) { visor.alMover?(nil) }

        for a in [visor.debajo, visor.abierto].compactMap({ $0?.actual }) {
            if let suyos = van.lazy.map({ self.archivos(de: $0) }).first(where: { $0.contains { $0.id == a.id } }) {
                guard let f = suyos.first(where: { $0.id == a.id })?.fallo else { visor.renovar(suyos.compactMap(archivo)); continue }
                visor.olvidar(a.id)
                aviso = "\(Textos.medio(a.nombre)): \(f.enFila)"
            } else if let era = ya.first(where: { archivos(de: $0).contains { $0.id == a.id } }),
                      let mensaje = archivos(de: era).first(where: { $0.id == a.id })?.sitio?.mensaje,
                      // A reply that left the view (it holds so many) took nothing away, nor did one
                      // whose files do not all fit.
                      let sigue = van.last(where: { mismo($0, era) || $0.history_id == mensaje }), sigue.files_left_out == 0 {
                visor.olvidar(a.id)
                aviso = "\(Textos.medio(a.nombre)) ya no está en la respuesta. Si lo necesitas, pídeselo otra vez a Fogar."
            }
        }
    }

    /// One in the box, before it is sent: as it will go, from memory. What cannot go was never read.
    func ver(_ a: Adjunto) {
        let todos = adjuntos.compactMap { x in
            x.listo.map { l in
                ArchivoVisible(id: x.id.uuidString, nombre: l.nombre, mime: l.mime, bytes: l.datos.count, local: true) { _ in l.datos }
            }
        }
        if let i = todos.firstIndex(where: { $0.id == a.id.uuidString }) { visor.abrir(todos, en: i) }
    }

    /// Where the person wants a file, under this name; nil, nowhere.
    @ObservationIgnored lazy var donde: (String) async -> URL? = { [weak self] nombre in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = nombre
        self?.panelGuardar = panel
        return await panel.begin() == .OK ? panel.url : nil
    }
    @ObservationIgnored private weak var panelGuardar: NSSavePanel?
    @ObservationIgnored private var preguntaDonde = false

    func guardarAhora(_ a: ArchivoHilo) {
        if let a = archivo(a) { guardarAhora(a) }
    }

    /// Asks where, and then brings it.
    func guardarAhora(_ a: ArchivoVisible) {
        guard !preguntaDonde else { panelGuardar?.makeKeyAndOrderFront(nil); return }
        preguntaDonde = true
        lanzar { [weak self] in
            guard let self else { return }
            let quien = cuenta
            callarAviso()
            let u = await donde(Adjuntar.nombreArchivo(a.nombre, mime: a.mime))
            preguntaDonde = false
            guard let u, cuenta == quien else { return }
            guard let fallo = await guardar(a, en: u), cuenta == quien else { return }
            // Said on the file itself or, if another is open by now, with its name where the person looks.
            if visor.actual?.id == a.id { visor.aviso = fallo; return }
            decirGuardado("\(Textos.medio(a.nombre)): \(fallo)")
        }
    }

    private func decirGuardado(_ dicho: String) {
        if visor.imagen == nil { aviso = dicho } else { visor.aviso = dicho }
    }

    /// Before asking where, not after: what is said meanwhile is of something else.
    private func callarAviso() {
        visor.aviso = nil
        if visor.imagen == nil { aviso = nil }
    }

    func guardar(_ a: ArchivoVisible, en u: URL) async -> String? {
        visor.guardando = a.id
        defer { if visor.guardando == a.id { visor.guardando = nil } }
        do {
            try await Adjuntar.guardar(try await datos(a) { true }, en: u)
            return nil
        } catch {
            return "No se ha guardado. " + Textos.noGuardado(error)
        }
    }

    /// The one open in the viewer is here already.
    private func datos(_ a: ArchivoVisible, sigue: @escaping @MainActor () -> Bool) async throws(FalloPasarela) -> Data {
        if visor.actual?.id == a.id, let d = visor.datos { return d }
        return try await a.traer(sigue)
    }

    // MARK: «Guardar todos»

    /// The files of a reply on their way to a folder.
    struct Tanda: Equatable {
        let cuenta: Int
        /// The first one: which reply they are of.
        let de: String
        let total: Int
        var va = 1
    }
    private var tanda: Tanda?
    /// One at a time in the whole app. Another account's is not of this one's concern.
    var guardandoTodos: Tanda? { tanda?.cuenta == cuenta ? tanda : nil }

    /// The folder for so many files; nil, none.
    @ObservationIgnored lazy var carpeta: (Int) async -> URL? = { [weak self] n in
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Elige la carpeta donde guardar los \(n) archivos"
        panel.prompt = "Guardar"
        self?.panelGuardar = panel
        return await panel.begin() == .OK ? panel.url : nil
    }

    /// Those that can be saved.
    func guardables(_ a: [ArchivoHilo]) -> [ArchivoVisible] { a.compactMap(archivo).filter { !$0.noCabe } }

    /// Asks for a folder and takes them there one after another: the gateway only brings a few at
    /// once. One that fails is said at the end, and the rest are saved.
    func guardarTodosAhora(_ archivos: [ArchivoHilo]) {
        guard !preguntaDonde else { panelGuardar?.makeKeyAndOrderFront(nil); return }
        let van = guardables(archivos)
        guard guardandoTodos == nil, let primero = van.first else { return }
        preguntaDonde = true
        lanzar { [weak self] in
            guard let self else { return }
            let quien = cuenta
            callarAviso()
            let dir = await carpeta(van.count)
            preguntaDonde = false
            guard let dir, cuenta == quien else { return }
            tanda = Tanda(cuenta: quien, de: primero.id, total: van.count)
            var fallos: [(por: String, quienes: [String])] = []
            for (n, a) in van.enumerated() {
                tanda?.va = n + 1
                var por: String?
                do {
                    let d = try await datos(a) { [weak self] in self?.cuenta == quien }
                    guard cuenta == quien else { return }
                    try await Adjuntar.guardar(d, como: Adjuntar.nombreArchivo(a.nombre, mime: a.mime), enCarpeta: dir)
                } catch {
                    por = Textos.noGuardado(error)
                }
                guard cuenta == quien else { return }
                guard let por else { continue }
                if let i = fallos.firstIndex(where: { $0.por == por }) { fallos[i].quienes.append(a.nombre) } else { fallos.append((por, [a.nombre])) }
            }
            tanda = nil
            if let dicho = Textos.noGuardados(fallos, de: van.count) { decirGuardado(dicho); return }
            // Seen, it is the pill back to what it was.
            AccessibilityNotification.Announcement("Guardados los \(van.count) archivos").post()
        }
    }

    private func crearChat() async throws(FalloPasarela) -> String {
        struct Creado: Decodable { let id: String }
        var cuerpo: [String: Any] = [:]
        let agente = agenteNuevo
        if let creado, creado.agente == agente { return creado.id }
        if let agente, !agente.isEmpty { cuerpo["agent"] = agente }
        let quien = cuenta
        let id = try await pasarela.leer(Creado.self, .conversationCreate, cuerpo: cuerpo).id
        if cuenta == quien { creado = (id, agente) }
        return id
    }

    /// Any «Enviar ya» on its way goes back to the box first: with no turn running, the cancel
    /// takes the pending message away and the next view would send it again.
    func cancelar() async {
        aviso = nil
        reenviosACaja()
        do {
            switch try await link.pedir(.cancelTurn) {
            case .turnCancelSent: break
            case .turnCancelNotReady: aviso = Textos.cancelarSinConexion
            case .refused(let r): aviso = Textos.rechazo(r.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    // MARK: The take

    /// The microphone button (click, Space or VoiceOver): start a take. Like Claude's box, the take
    /// then ends with one of its two buttons: send, or stop and leave the text in the box.
    func grabar() {
        guard !enToma else { return }
        aviso = nil
        toma = .abriendo(fin: nil)
        let pedida = cambiando
        let chat = pedida ? abriendo : chatDeLaCaja
        let mia = caja
        lanzar { [weak self] in
            guard let self else { return }
            do {
                let r = try await self.link.pedir(.captureStart(WireCaptureStart(gesture: .toggle, mode: .hold, then: .review)))
                // Only once it starts: refused, the words of the one before may still be coming.
                // Its chat may have just been created (`caja` is then the same).
                if case .captureStarted = r {
                    self.tomaDe = .some(!pedida && mia == self.caja ? self.chatDeLaCaja : chat)
                }
                self.alAbrir(r)
            } catch {
                self.toma = .ninguna
                self.aviso = Textos.fallo(error)
            }
        }
    }

    /// Stop: the transcript stays in the box to edit or send (`review`).
    func parar() { terminar(.review) }
    /// Send the take as it is (`send`).
    /// With files in the box its words wait there, to go with them: a take sends only text.
    func enviarToma() {
        terminar(adjuntos.isEmpty ? .send : .review)
        if !adjuntos.isEmpty { aviso = "Tus palabras quedan en la caja: envíalas con los archivos." }
    }
    /// Esc: throw the take away (`discard`).
    func descartar() { terminar(.discard) }

    /// The person's hands are in this chat's take (opening, open or closing). A dictation from any
    /// app is not: the box stays, as its words may be coming to it.
    var enToma: Bool { toma != .ninguna || (grabando && tomaPropia) }

    /// The conversation left the screen with a take open: never keep listening unseen, and never
    /// send what nobody reviewed. The transcript goes to the box.
    func vistaDesaparece() {
        switch toma {
        case .abriendo, .abierta: terminar(.review)
        default: break
        }
    }

    /// The answer to `capture_start`.
    private func alAbrir(_ r: WireResponse) {
        switch r {
        case .captureStarted:
            // Not opening any more: the link dropped meanwhile (the agent discarded it with it).
            guard case .abriendo(let fin) = toma else { return }
            tomaPropia = true
            if let fin {
                toma = .cerrando
                enviarFin(fin)
            } else {
                toma = .abierta
            }
        case .captureRefused(let c):
            toma = .ninguna
            aviso = Textos.rechazoToma(c.reason)
        case .refused(let c):
            toma = .ninguna
            aviso = Textos.rechazo(c.reason)
        default:
            toma = .ninguna
            aviso = Textos.fallo(CommandError.unexpected)
        }
    }

    private func terminar(_ then: WireThen) {
        switch toma {
        case .abierta:
            toma = .cerrando
            enviarFin(then)
        case .abriendo(fin: .none):
            toma = .abriendo(fin: then)
        case .abriendo:
            break // the first way out wins, as with an open take
        default:
            break
        }
    }

    // MARK: Keys

    /// A key the app saw before any view: `true` if it was used (the event then goes no further).
    /// ⌘. cancels wherever the app has focus (window, menu bar panel, any field) when there is
    /// something to cancel. Esc and Return only end a take while the conversation is on screen.
    /// `enLaConversacion`: the event belongs to the conversation's window, which is key, with no
    /// sheet and no text being composed (IME) (`admiteTeclasDeToma`).
    func tecla(_ t: Tecla, enLaConversacion: Bool = true) -> Bool {
        let tomaViva = aLaVista && enLaConversacion && enToma && toma != .cerrando
        switch t {
        case .cancelar:
            guard cancelable else { return false }
            cancelarAhora()
            return true
        case .pegar where aLaVista && enLaConversacion:
            return pegar(.general)
        case .escape where tomaViva:
            descartar()
            return true
        // One thing each time: the search, the list over the document, the image, the document.
        case .escape where aLaVista && enLaConversacion && visor.abierto != nil:
            if visor.mando.busqueda != nil { visor.mando.dejarDeBuscar() } else if alEscape?() != true { visor.quitar() }
            return true
        case .izquierda where aLaVista && enLaConversacion && pasaArchivos:
            visor.anterior()
            return true
        case .derecha where aLaVista && enLaConversacion && pasaArchivos:
            visor.siguiente()
            return true
        case .intro where tomaViva:
            enviarToma()
            return true
        default:
            return false
        }
    }

    /// The arrows go from file to file: not over a larger view, which they move, nor in a text
    /// being written, nor in the chat beside a document.
    private var pasaArchivos: Bool {
        guard visor.archivos.count > 1, !visor.mando.ampliado else { return false }
        let foco = ventana?.firstResponder
        if let t = foco as? NSTextView, t.isEditable { return false }
        return visor.imagen != nil || (foco as? NSView)?.enElVisor == true
    }

    private func enviarFin(_ then: WireThen) {
        if then == .send, chatDeLaCaja == nil { creando = true }
        lanzar { [weak self] in
            guard let self else { return }
            do {
                switch try await self.link.pedir(.captureEnd(WireCaptureEnd(then: then))) {
                case .captureEnded: break
                case .refused(let r):
                    self.aviso = Textos.rechazo(r.reason)
                    // Still listening: the way out stays on screen.
                    if self.grabando { self.toma = .abierta }
                default: self.aviso = Textos.fallo(CommandError.unexpected)
                }
            } catch {
                // The connection dropped: the agent already discarded the take with it. Only say
                // so when the person wanted to keep it.
                if then != .discard { self.aviso = Textos.tomaPerdida }
            }
            if self.toma == .cerrando { self.toma = .ninguna }
        }
    }

    // MARK: Permission

    func pedirPermiso() async {
        guard !pidiendoPermiso else { return }
        pidiendoPermiso = true
        aviso = nil
        defer { pidiendoPermiso = false }
        do {
            // Its own connection: the system prompt can take as long as the person needs, and a
            // Cancel on the conversation never waits behind it.
            switch try await link.pedirAparte(.requestMicPermission, plazo: .seconds(120), enFila: false) {
            case .micPermission(let p) where p.state == .denied || p.state == .restricted:
                aviso = Textos.microDenegado
            case .micPermission: break
            case .refused(let r): aviso = Textos.rechazo(r.reason)
            default: aviso = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            aviso = Textos.fallo(error)
        }
    }

    /// System Settings → Privacy & Security → Microphone.
    static let ajustesMicro = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")

    func abrirAjustesMicro() {
        if let url = Self.ajustesMicro { NSWorkspace.shared.open(url) }
    }

    // MARK: From the views (the task belongs to this model, not to a view that may go away)

    func enviarAhora() { lanzar { [weak self] in await self?.enviar() } }
    func enviarYaAhora() { lanzar { [weak self] in await self?.enviar(ya: true) } }
    func cancelarAhora() { lanzar { [weak self] in await self?.cancelar() } }
    func pedirPermisoAhora() { lanzar { [weak self] in await self?.pedirPermiso() } }
    func abrirAhora(_ id: String) { lanzar { [weak self] in await self?.abrir(id) } }
    func nuevaAhora(agente: String? = nil) { lanzar { [weak self] in await self?.nueva(agente: agente) } }
    func quitarAhora(_ id: String) { lanzar { [weak self] in await self?.quitar(id) } }
    func enviarYaAhora(pendiente m: WireMessage) { lanzar { [weak self] in await self?.enviarYa(pendiente: m) } }
    func verMasAntiguosAhora() { lanzar { [weak self] in await self?.verMasAntiguos() } }
    func avisosAhora(_ on: Bool) { lanzar { [weak self] in await self?.avisos(on) } }
    func escucharAhora(_ t: WireTurn) { lanzar { [weak self] in await self?.escuchar(t) } }
    func pararEscuchaAhora() { lanzar { [weak self] in await self?.pararEscucha() } }

    // MARK: The keyboard

    /// Installed once (idempotent), removed with the model: every key-down of every window of
    /// the app (main window, menu bar panel, Settings) passes here first, whatever has focus.
    /// Written only on the main actor; read in `deinit`, when nothing else holds the model.
    @ObservationIgnored nonisolated(unsafe) private(set) var monitor: Any?
    /// The conversation's window, set by the view (Esc and Return only count there).
    @ObservationIgnored weak var ventana: NSWindow?
    /// Something of the screen's own that Esc takes away before the viewer (true: it did).
    @ObservationIgnored var alEscape: (() -> Bool)?

    func escucharTeclado() {
        guard monitor == nil else { return }
        // AppKit calls this on the main thread, as it dispatches the event.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let t = Tecla.de(e) else { return e }
            let n = e.windowNumber
            let usada = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.tecla(t, enLaConversacion: self.admiteTeclasDeToma(ventanaDelEvento: n))
            }
            return usada ? nil : e
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    /// Esc and Return end a take only from the conversation's window, while it is the key window,
    /// has no sheet open and no field is composing text (IME): never from the menu bar panel,
    /// Settings or a dialog.
    func admiteTeclasDeToma(ventanaDelEvento n: Int) -> Bool {
        guard let w = ventana, w.windowNumber == n, w.isKeyWindow, w.attachedSheet == nil else { return false }
        if let campo = w.firstResponder as? NSTextView, campo.hasMarkedText() { return false }
        return true
    }

    // MARK: Tasks

    /// Starts `op` as a task this model keeps until it is done.
    private func lanzar(_ op: @escaping @MainActor () async -> Void) {
        siguienteTarea += 1
        let id = siguienteTarea
        tareas[id] = Task { [weak self] in
            await op()
            self?.tareas[id] = nil
        }
    }
}
