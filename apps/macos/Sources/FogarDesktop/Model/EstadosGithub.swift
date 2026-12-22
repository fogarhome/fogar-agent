import FogarWire
import Observation

/// Where the GitHub pull requests a finished reply links to are (IPC v17): open, draft, merged or
/// closed, asked of the agent, which asks the gateway (it checks the link and caches GitHub's
/// answer for 5 min). One at a time, on a connection of their own, so the chat's connection never
/// waits on GitHub. Memory only; forgotten with the account.
@Observable
final class EstadosGithub {
    private(set) var estados: [RefGithub: WireGithubState] = [:]
    /// Asked already (answered or not): asked once until `refrescar`.
    @ObservationIgnored private var pedidos: Set<RefGithub> = []
    @ObservationIgnored private var cola: [RefGithub] = []
    @ObservationIgnored private var tarea: Task<Void, Never>?
    @ObservationIgnored private var cuenta = 0
    @ObservationIgnored private let preguntar: (RefGithub) async -> WireGithubState?

    /// Most pull requests asked per account: a reply full of links (a summarised page) must not
    /// spend the gateway's GitHub quota, shared by the home.
    static let tope = 64

    init(preguntar: @escaping (RefGithub) async -> WireGithubState?) {
        self.preguntar = preguntar
    }

    convenience init(link: ConversationLink) {
        self.init { g in
            let pide = WireRequest.askGithubState(WireGithubLink(owner: g.owner, repo: g.repo, pull: g.tipo == .pr,
                                                                 number: UInt32(g.numero ?? 0)))
            // A little past the agent's own wait (`rest_wait`, 15 s): its answer comes first.
            guard case .githubState(let r)? = try? await link.pedirAparte(pide, plazo: .seconds(17), enFila: false)
            else { return nil }
            return r.state
        }
    }

    /// Asks for the pull requests not asked yet (issues and repos stay neutral).
    func pedir(_ refs: some Sequence<RefGithub>) {
        for g in refs where g.tipo == .pr && g.numero != nil && pedidos.count < Self.tope
            && pedidos.insert(g).inserted {
            encolar(g)
        }
        arrancar()
    }

    /// The person may have merged, closed or reopened one meanwhile (the conversation opened
    /// again, the window came back), or an earlier ask got no answer: every one asked that is not
    /// merged (final) is asked again. What is shown stays until its new answer.
    func refrescar() {
        for g in pedidos where estados[g] != .merged { encolar(g) }
        arrancar()
    }

    func olvidar() {
        cuenta += 1
        estados = [:]
        pedidos = []
        cola = []
    }

    private func encolar(_ g: RefGithub) {
        if !cola.contains(g) { cola.append(g) }
    }

    private func arrancar() {
        guard tarea == nil, !cola.isEmpty else { return }
        tarea = Task { [weak self] in await self?.vaciar() }
    }

    private func vaciar() async {
        while !cola.isEmpty {
            let g = cola.removeFirst()
            let quien = cuenta
            let e = await preguntar(g)
            // Another account meanwhile; or no state (busy, offline, no preview): what was shown
            // stays, and the next `refrescar` asks again.
            guard quien == cuenta, let e else { continue }
            estados[g] = e
        }
        tarea = nil
    }
}
