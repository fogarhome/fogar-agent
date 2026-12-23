import FogarWire
import Observation

/// Where the GitHub pull requests a finished reply links to are (IPC v17): open, draft, merged or
/// closed, asked of the agent, which asks the gateway (it checks the link and caches GitHub's
/// answer for 5 min). One at a time, on a connection of their own, so the chat's connection never
/// waits on GitHub. Memory only; forgotten with the account.
///
/// GitHub gives the home 60 answers an hour, so asking again is rationed: only the open
/// conversation's, never sooner than the gateway's cache can change, at most `porHora`.
@Observable
final class EstadosGithub {
    typealias Hora = ContinuousClock.Instant

    private(set) var estados: [RefGithub: WireGithubState] = [:]
    /// The pull requests seen in each conversation (`nil`: one with no id yet).
    @ObservationIgnored private var vistas: [String?: Set<RefGithub>] = [:]
    /// When each was last asked, answered or not.
    @ObservationIgnored private var pedida: [RefGithub: Hora] = [:]
    /// When each ask of the last hour's refreshes was made.
    @ObservationIgnored private var repreguntas: [Hora] = []
    @ObservationIgnored private var cola: [RefGithub] = []
    @ObservationIgnored private var tarea: Task<Void, Never>?
    @ObservationIgnored private var vuelta: Task<Void, Never>?
    @ObservationIgnored private var cuenta = 0
    @ObservationIgnored private let preguntar: (RefGithub) async -> WireGithubState?
    @ObservationIgnored private let ahora: () -> Hora
    @ObservationIgnored private let dormir: (Duration) async throws -> Void

    /// Most pull requests asked per conversation: a reply full of links (a summarised page) must
    /// not spend the gateway's GitHub quota, shared by the home.
    static let tope = 64
    /// Asked sooner, the gateway repeats its cached answer (5 min, `link_preview.TTL_S`).
    static let vigencia = Duration.seconds(305)
    /// The one look back after an ask: past `vigencia` also for the last of a long queue.
    static let espera = Duration.seconds(360)
    /// Of GitHub's 60 an hour, what refreshes may take; the rest is for links seen the first time.
    static let porHora = 30

    init(ahora: @escaping () -> Hora = { ContinuousClock.now },
         dormir: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0, tolerance: .seconds(30)) },
         preguntar: @escaping (RefGithub) async -> WireGithubState?) {
        self.ahora = ahora
        self.dormir = dormir
        self.preguntar = preguntar
    }

    convenience init(link: ConversationLink) {
        self.init(preguntar: { g in
            let pide = WireRequest.askGithubState(WireGithubLink(owner: g.owner, repo: g.repo, pull: g.tipo == .pr,
                                                                 number: UInt32(g.numero ?? 0)))
            // A little past the agent's own wait (`rest_wait`, 15 s): its answer comes first.
            guard case .githubState(let r)? = try? await link.pedirAparte(pide, plazo: .seconds(17), enFila: false)
            else { return nil }
            return r.state
        })
    }

    /// Asks for the pull requests first seen in this conversation (issues and repos stay neutral).
    func pedir(_ refs: some Sequence<RefGithub>, en conversacion: String?) {
        var nuevas = false
        for g in refs where g.tipo == .pr && g.numero != nil
            && vistas[conversacion, default: []].count < Self.tope
            && vistas[conversacion, default: []].insert(g).inserted && toca(g) {
            cola.append(g)
            nuevas = true
        }
        guard nuevas else { return }
        arrancar()
        mirarLuego(conversacion)
    }

    /// The person may have merged, closed or reopened one meanwhile (the conversation opened
    /// again, the window or the app came back), or an earlier ask got no answer: this
    /// conversation's are asked again, except the merged ones (final) and those whose answer the
    /// gateway still keeps; for these, one look later. What is shown stays until its new answer.
    func refrescar(_ conversacion: String?) {
        repreguntar(conversacion)
        mirarLuego(conversacion)
    }

    /// Out of sight: no look later.
    func ocultar() { vuelta?.cancel() }

    func olvidar() {
        cuenta += 1
        vuelta?.cancel()
        estados = [:]
        vistas = [:]
        pedida = [:]
        cola = []
    }

    private func toca(_ g: RefGithub) -> Bool {
        estados[g] != .merged && !cola.contains(g) && pedida[g].map { ahora() - $0 >= Self.vigencia } ?? true
    }

    private func repreguntar(_ conversacion: String?) {
        let t = ahora()
        repreguntas.removeAll { t - $0 >= .seconds(3600) }
        let tocan = (vistas[conversacion] ?? []).filter(toca)
        // The closed ones last: they seldom change.
        let orden = tocan.filter { estados[$0] != .closed } + tocan.filter { estados[$0] == .closed }
        for g in orden.prefix(Self.porHora - repreguntas.count) {
            cola.append(g)
            repreguntas.append(t)
        }
        arrancar()
    }

    /// Once, not a cycle: idle costs nothing. Merged right after the reply, it still turns purple
    /// with the window in sight.
    private func mirarLuego(_ conversacion: String?) {
        vuelta?.cancel()
        guard vistas[conversacion]?.contains(where: { estados[$0] != .merged && estados[$0] != .closed }) == true
        else { return }
        vuelta = Task { [weak self, dormir] in
            guard (try? await dormir(Self.espera)) != nil, !Task.isCancelled else { return }
            self?.repreguntar(conversacion)
        }
    }

    private func arrancar() {
        guard tarea == nil, !cola.isEmpty else { return }
        tarea = Task { [weak self] in await self?.vaciar() }
    }

    private func vaciar() async {
        while !cola.isEmpty {
            let g = cola.removeFirst()
            let quien = cuenta
            pedida[g] = ahora()
            let e = await preguntar(g)
            // Another account meanwhile; or no state (busy, offline, no preview): what was shown
            // stays, and a later `refrescar` asks again.
            guard quien == cuenta, let e else { continue }
            estados[g] = e
        }
        tarea = nil
    }
}
