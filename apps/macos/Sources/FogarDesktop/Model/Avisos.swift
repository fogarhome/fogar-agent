import AppKit
import FogarWire
import Foundation
import Observation

/// Timers, reminders and the alerts they leave when their time comes (IPC v20): what the menu bar
/// and the window list, and which alert is brought forward in the floating panel (`PanelAviso`).
///
/// An order's (IPC v22) comes forward in silence too, on the Mac that gets the person's notices; one
/// that stays (`sticky`) waits there for the person, but gives way to any that does not.
///
/// One alert on the panel at a time. Its voice is the agent's: it only starts once this model says
/// the alert is on screen (`alert_shown`). Nothing runs at rest: the one timer here is the wait
/// before an alert in view closes by itself.
@Observable
final class Avisos {
    /// An alert closes by itself this long after its voice and its text end.
    static let espera = Duration.seconds(8)
    /// The orders' alerts already put away, so that opening the app again does not repeat them.
    static let claveRecogidos = "avisosRecogidos"

    @ObservationIgnored let link: ConversationLink
    /// The alert the panel draws; it outlives `abierto` while the panel fades.
    private(set) var dibujado: WireAlert?
    private(set) var abierto = false
    /// Requests on their way, and the last one that failed, by alert, timer or reminder.
    private(set) var ocupados: Set<String> = []
    private(set) var fallos: [String: String] = [:]
    /// The window's popover (the top band's pill, ⌘⇧A).
    var mostrar = false
    /// Brings the window to the conversation of a clicked alert.
    @ObservationIgnored var alAbrir: (String) -> Void = { _ in }
    /// Brings the window forward, for an alert without a conversation.
    @ObservationIgnored var alMostrar: () -> Void = {}
    /// Where an alert waits once closed or ignored.
    @ObservationIgnored private let centro: (any CentroAvisos)?
    /// Answered in Notification Center before the agent had said which alerts there are.
    @ObservationIgnored private var porAtender: [(id: String, que: RespuestaAviso, cuando: Date)] = []
    /// Rang on this Mac: if it stops before it is seen, Notification Center keeps it.
    @ObservationIgnored private var sonaron: Set<String> = []
    /// The account is gone and its alerts may still be here: none is kept until the next push.
    @ObservationIgnored private var olvidada = false
    /// The panel has the keyboard, because the person asked for it.
    private(set) var conTeclado = false

    /// Never brought forward again, also after a reconnection: already seen on the panel or, if it
    /// stays, dismissed.
    @ObservationIgnored private var mostrados: Set<String>
    /// Said to VoiceOver and to the agent: one that stays may come back to the panel.
    @ObservationIgnored private var anunciados: Set<String> = []
    /// The panel is really on screen (not covered, locked or asleep).
    @ObservationIgnored private var visible = false
    /// Locked, asleep or another user's.
    @ObservationIgnored private var apagada = false
    @ObservationIgnored private var encima = false
    @ObservationIgnored private var leyendo = false
    /// The open alert's voice has played: its text needs no reading time.
    @ObservationIgnored private var sonado = false
    /// The alert whose voice the person asked for: that one plays on with the screen locked.
    @ObservationIgnored private var pedida: String?
    /// That voice has started (`pedida` ends when it does, not before).
    @ObservationIgnored private var pedidaSuena = false
    /// «Escuchar» was pressed and no push has come since its answer: what the last one says is
    /// speaking may be the voice being replaced.
    @ObservationIgnored private var cambiando = false
    /// The open alert was announced to the agent and its automatic voice has not played yet.
    @ObservationIgnored private var porOir = false
    /// The connection was lost since the last push of alerts.
    @ObservationIgnored private var caida = false
    @ObservationIgnored private var cierre: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let ahora: () -> Date
    @ObservationIgnored private let dormir: (Duration) async -> Void
    /// Off in the tests: they must not draw over whoever is using the Mac.
    @ObservationIgnored private let enPantalla: Bool
    @ObservationIgnored private lazy var panel = enPantalla ? PanelAviso(modelo: self) : nil

    init(link: ConversationLink, enPantalla: Bool = true, centro: (any CentroAvisos)? = nil, defaults: UserDefaults = .standard, ahora: @escaping () -> Date = Date.init,
         dormir: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.link = link
        self.enPantalla = enPantalla
        self.centro = centro
        self.defaults = defaults
        mostrados = Set(defaults.stringArray(forKey: Self.claveRecogidos) ?? [])
        self.ahora = ahora
        self.dormir = dormir
        link.alCambiarAlertas = { [weak self] in self?.alLlegar() }
        centro?.alResponder = { [weak self] id, que in Task { await self?.responder(id, que) } }
    }

    // MARK: What there is

    /// This gateway has timers; if not, nothing of this shows.
    var disponible: Bool { link.alertas != nil || link.automatizaciones != nil }
    /// Latest first, in an order of its own: the agent puts the one being heard first, and the row
    /// just pressed must not move away from under the pointer.
    var alertas: [WireAlert] { (link.alertas ?? []).sorted { ($0.due_ms, $0.id) > ($1.due_ms, $1.id) } }
    var temporizadores: [WireAutomation] { (link.automatizaciones ?? []).filter { $0.kind == .timer } }
    var recordatorios: [WireAutomation] { (link.automatizaciones ?? []).filter { $0.kind == .reminder } }
    var vacio: Bool { alertas.isEmpty && (link.automatizaciones ?? []).isEmpty }
    var flotante: WireAlert? { abierto ? dibujado : nil }
    /// How many more wait for the panel.
    var enCola: Int { porMostrar.count { $0.id != dibujado?.id } }

    /// Its voice loads or plays (it ended with the connection, whatever the last view said).
    func hablando(_ a: WireAlert) -> Bool {
        link.enlace == .viva && (a.voice == .loading || a.voice == .playing)
    }

    /// It is brought forward: it rings on this Mac, and still does, or it is an order's and this is
    /// the Mac that gets the person's notices («Recibir avisos en este Mac»). From `cabecera`, not
    /// `vista`: the panel's queue (`enCola`) must not follow every token of a reply.
    private func llama(_ a: WireAlert) -> Bool {
        suena(a) || a.kind == .order && link.cabecera?.notify_device == true
    }

    private func suena(_ a: WireAlert) -> Bool {
        a.ring && (a.ring_until_ms.map { Date(ms: $0) > ahora() } ?? true)
    }

    /// It rings and was never on the panel: its voice waits for that.
    private func porSonar(_ a: WireAlert) -> Bool { suena(a) && !anunciados.contains(a.id) }

    private var porMostrar: [WireAlert] {
        alertas.filter { !mostrados.contains($0.id) && llama($0) }
    }

    // MARK: The panel

    private func alLlegar() {
        let viva = link.enlace == .viva
        olvidada = false
        // `nil` is also an agent that has just restarted: what is kept stays until it says.
        if link.alertas != nil {
            let ids = Set(alertas.map(\.id))
            centro?.conservar(ids)
            sonaron.formIntersection(ids)
        }
        seguirPedida()
        if pedida.map(ocupados.contains) != true { cambiando = false }
        if let a = flotante {
            // `notify_device` not known yet does not take it away; turned off here, it does.
            if let nuevo = alertas.first(where: { $0.id == a.id }),
               nuevo.kind != .order || link.cabecera?.notify_device != false || llama(nuevo) {
                dibujado = nuevo
                if nuevo.voice == .playing { sonado = true; porOir = false }
                // Only a voice that starts or ends moves the wait; any other push leaves it running.
                // One that stays, or that is held, looks whether it must give way.
                if nuevo.voice != a.voice || !viva || nuevo.sticky || encima || leyendo { recontar() }
                // Said to a connection that went away, it may never have been heard.
                if viva, caida, visible, porOir { avisarALaVista(a.id) }
            } else {
                cerrar() // Seen on another device, or not known now: then it comes back with the list.
                if link.alertas == nil { mostrados.remove(a.id); anunciados.remove(a.id) }
            }
        }
        caida = !viva
        callarSiNadieMira()
        siguiente()
        if viva, link.alertas != nil, !porAtender.isEmpty {
            let respuestas = porAtender
            porAtender = []
            // What was asked a while ago must not take the focus now: «Continuar» waits again.
            func tarde(_ r: (id: String, que: RespuestaAviso, cuando: Date)) -> Bool {
                (r.que == .abrir || r.que == .continuar) && ahora().timeIntervalSince(r.cuando) >= 30
            }
            for r in respuestas where r.que == .continuar && tarde(r) {
                if let a = alertas.first(where: { $0.id == r.id }) { guardar(a) }
            }
            let vivas = respuestas.filter { !tarde($0) }
            Task { for r in vivas { await responder(r.id, r.que) } }
        }
    }

    /// Signed out, or another account: nothing of it stays in Notification Center.
    func olvidarCuenta() {
        porAtender = []
        sonaron = []
        olvidada = true
        centro?.conservar([])
    }

    /// The voice asked for ends when it stops sounding, or with the connection.
    private func seguirPedida() {
        let suena = alertas.contains { $0.id == pedida && hablando($0) }
        if link.enlace != .viva || (pedidaSuena && !suena) { pedida = nil }
        pedidaSuena = pedida != nil && suena
    }

    private func avisarALaVista(_ id: String) {
        // No answer: it is on screen all the same, silent, with Escuchar.
        Task { _ = try? await link.pedir(.alertShown(WireAlertId(id: id))) }
    }

    /// If none is on the panel: first what rings, then the silent ones, the ones that stay last; of
    /// each, the one due first.
    private func siguiente() {
        guardarLosPerdidos()
        func turno(_ a: WireAlert) -> (Int, Int, String) { (porSonar(a) ? 0 : a.sticky ? 2 : 1, a.due_ms, a.id) }
        guard !abierto, let a = porMostrar.min(by: { turno($0) < turno($1) }) else { return }
        dibujado = a
        abierto = true
        sonado = a.voice == .playing
        porOir = false
        panel?.mostrar()
    }

    /// It rang here and stopped unseen, behind a locked screen or another alert.
    private func guardarLosPerdidos() {
        sonaron.formUnion(alertas.filter(suena).map(\.id))
        for x in alertas where sonaron.contains(x.id) && !llama(x) && !mostrados.contains(x.id) && x.id != flotante?.id {
            // Not known yet whether this Mac gets the orders': it may still come forward.
            if x.kind == .order, link.vista?.notify_device == nil { continue }
            recoger(x.id)
            guardar(x)
        }
    }

    /// The panel says whether it can be seen now. The first time it can, the agent is told, and
    /// the voice may start.
    func enVista(_ v: Bool) {
        guard let a = flotante else { return }
        visible = v
        if v { apagada = false }
        if v, !anunciados.contains(a.id) {
            guard llama(a) else {
                cerrar() // It stopped ringing behind a locked screen.
                siguiente()
                return
            }
            anunciados.insert(a.id)
            if !a.sticky { recoger(a.id) }
            AccessibilityNotification.Announcement(Textos.anuncio(a, ahora: ahora())).post()
            porOir = !sonado
            avisarALaVista(a.id)
        }
        recontar()
    }

    /// The screen was locked or went to sleep.
    func pantallaApagada() {
        apagada = true
        enVista(false)
        callarSiNadieMira()
    }

    /// A voice nobody asked for does not go on unseen: the screen is off, or its alert is not on the panel.
    private func callarSiNadieMira() {
        guard !cambiando, alertas.contains(where: { hablando($0) && $0.id != pedida && (apagada || $0.id != flotante?.id) }) else { return }
        Task { _ = try? await link.pedir(.stopListening) }
    }

    func puntero(encima v: Bool) {
        guard v != encima else { return }
        encima = v
        recontar()
    }

    func lector(encima v: Bool) {
        leyendo = v
        recontar()
    }

    /// «Ir al aviso»: the panel takes the keyboard only when the person asks.
    func enfocar() {
        guard abierto else { return }
        teclado(true)
        panel?.enfocar()
    }

    func teclado(_ v: Bool) {
        conTeclado = v
        recontar()
    }

    /// It is not brought forward again.
    private func recoger(_ id: String) {
        mostrados.insert(id)
        guard alertas.contains(where: { $0.id == id && $0.kind == .order }) else { return }
        // More than the gateway keeps unseen, also with another account in between.
        let otros = (defaults.stringArray(forKey: Self.claveRecogidos) ?? []).filter { $0 != id }
        defaults.set(Array((otros + [id]).suffix(200)), forKey: Self.claveRecogidos)
    }

    /// Closing is not «seen»: the alert stays in the list.
    func cerrar() {
        cierre?.cancel()
        abierto = false
        visible = false
        conTeclado = false
        panel?.ocultar()
    }

    /// Esc, the ✕ or a swipe: closed by the person, with the voice nobody asked for; then the next one.
    func descartar() { quitar(guardando: true) }

    private func quitar(guardando: Bool) {
        // Also before it was fully in view: it does not come back.
        if let a = flotante {
            recoger(a.id)
            if guardando { guardar(a) }
        }
        cerrar()
        callarSiNadieMira()
        siguiente()
    }

    /// Out of the way, still unseen: Notification Center keeps it too.
    private func guardar(_ a: WireAlert, fallo: String? = nil) {
        if !olvidada, alertas.contains(where: { $0.id == a.id }) { centro?.poner(a, fallo: fallo) }
    }

    /// The panel has faded: the words go with it.
    func borrado() {
        guard !abierto else { return }
        dibujado = nil
        // Not in `cerrar`: VoiceOver stays where it was when another alert follows.
        leyendo = false
    }

    /// How long the alert stays from now; `nil` while something holds it. Eight seconds once heard;
    /// in silence, as long as its text takes to read if that is longer. One that stays only leaves to
    /// give way to one that does not, or that has yet to ring. A pointer left there does not hold what is silent, or stays, when
    /// another rings: that one would go unheard.
    var plazo: Duration? {
        guard let a = flotante, visible, !conTeclado, !hablando(a), !ocupados.contains(a.id) else { return nil }
        let otraSuena = (a.sticky || !suena(a)) && porMostrar.contains { $0.id != a.id && porSonar($0) }
        guard otraSuena || (!encima && !leyendo) else { return nil }
        if a.sticky {
            guard otraSuena || porMostrar.contains(where: { !$0.sticky }) else { return nil }
            return suena(a) && !sonado ? Self.espera : .zero // Its voice may be about to start.
        }
        let letras = (a.text?.count ?? 0) + (Textos.estado(a)?.count ?? 0)
        return sonado ? Self.espera : max(Self.espera, .seconds(Double(letras) / 18))
    }

    private func recontar() {
        cierre?.cancel()
        guard let plazo else { return }
        cierre = Task { [weak self, dormir] in
            await dormir(plazo)
            guard !Task.isCancelled, let self else { return }
            // One that stays only gives way: it comes back.
            if let a = flotante, !a.sticky { guardar(a) }
            cerrar()
            siguiente()
        }
    }

    // MARK: What the person does

    /// A click on the alert: its conversation. The alert has done its job then: it is put away, still
    /// unseen.
    func abrir(_ a: WireAlert) {
        guard let c = a.conversation else { return }
        recoger(a.id)
        if flotante?.id == a.id { quitar(guardando: false) }
        centro?.quitar(a.id)
        mostrar = false
        alAbrir(c)
    }

    /// What the person chose in Notification Center, which has already let go of it.
    private func responder(_ id: String, _ que: RespuestaAviso) async {
        guard link.enlace == .viva, link.alertas != nil else {
            porAtender.append((id, que, ahora()))
            if que == .abrir { alMostrar() }
            return
        }
        guard let a = alertas.first(where: { $0.id == id }) else {
            if que == .abrir { alMostrar() }
            return
        }
        switch que {
        case .abrir:
            if a.conversation == nil { alMostrar(); mostrar = true } else { abrir(a) }
            return // An error from before is not new.
        case .hecho: await hecho(id)
        case .posponer: await posponer(id)
        case .continuar: await continuar(a)
        }
        if let fallo = fallos[id] { guardar(a, fallo: fallo) }
    }

    /// «Hecho»: seen on every device.
    func hecho(_ id: String) async { await zanjar(id, .alertSeen(WireAlertId(id: id))) }

    /// «Posponer 10 minutos»: the agent makes the new one first; if it cannot, this one stays.
    func posponer(_ id: String) async { await zanjar(id, .snoozeAlert(WireAlertId(id: id))) }

    /// «Continuar» an order that waits for a permission. The agent asks for it again in its chat: it
    /// opens for the person to answer.
    func continuar(_ a: WireAlert) async {
        if await zanjar(a.id, .continueOrder(WireAlertId(id: a.id))) { abrir(a) }
    }

    /// Cancels an active timer or reminder.
    func cancelar(_ id: String) async { await zanjar(id, .cancelAutomation(WireAlertId(id: id))) }

    @discardableResult
    private func zanjar(_ id: String, _ r: WireRequest) async -> Bool {
        // Apart: the agent waits on the gateway for it, and a take must not wait behind.
        let bien = await pedir(id) { try await self.link.pedirAparte(r, plazo: Conversacion.plazoAccion) }
        guard bien else { return false }
        mostrados.insert(id) // The push that takes it away may still be coming.
        if flotante?.id == id {
            cerrar()
            siguiente()
        }
        return true
    }

    /// «Escuchar»: on the subscribed connection, which owns the voice.
    func escuchar(_ id: String) async {
        guard !ocupados.contains(id) else { return } // A second click is not a refusal.
        let antes = (pedida, pedidaSuena)
        pedida = id
        pedidaSuena = false
        cambiando = true
        porOir = false
        let bien = await pedir(id) { try await self.link.pedir(.listenAlert(WireAlertId(id: id))) }
        guard !bien, pedida == id else { return }
        // Refused: the one that was asked for before may still sound.
        (pedida, pedidaSuena) = antes
        seguirPedida()
        cambiando = false
        callarSiNadieMira()
    }

    func parar(_ id: String) async {
        porOir = false
        await pedir(id) { try await self.link.pedir(.stopListening) }
    }

    /// One request at a time for each row; what went wrong is said next to it. `true` = done.
    @discardableResult
    private func pedir(_ id: String, _ enviar: () async throws -> WireResponse) async -> Bool {
        guard !ocupados.contains(id) else { return false }
        ocupados.insert(id)
        fallos[id] = nil
        recontar()
        var fallo: String?
        do {
            switch try await enviar() {
            case .alertDone, .listenStarted, .listenStopped: break
            case .actionRefused(let x): fallo = Textos.rechazoAccion(x.reason)
            case .refused(let x): fallo = Textos.rechazo(x.reason)
            default: fallo = Textos.fallo(CommandError.unexpected)
            }
        } catch {
            fallo = Textos.fallo(error)
        }
        ocupados.remove(id)
        // Only of what is still there.
        let ids = Set(alertas.map(\.id) + (link.automatizaciones ?? []).map(\.id))
        fallos = fallos.filter { ids.contains($0.key) }
        if let fallo, ids.contains(id) {
            fallos[id] = fallo
            AccessibilityNotification.Announcement(fallo).post()
        }
        recontar()
        return fallo == nil
    }
}

extension Date {
    /// The agent's times: ms since 1970 on this Mac's clock.
    init(ms: Int) { self.init(timeIntervalSince1970: Double(ms) / 1000) }
}
