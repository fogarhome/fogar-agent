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

    init(preguntar: @escaping (RefGithub) async -> WireGithubState?) {
        self.preguntar = preguntar
    }

    convenience init(link: ConversationLink) {
        self.init { g in
            let pide = WireRequest.askGithubState(WireGithubLink(owner: g.owner, repo: g.repo, pull: g.tipo == .pr,
                                                                 number: UInt32(g.numero ?? 0)))
            guard case .githubState(let r)? = try? await link.pedirAparte(pide, plazo: .seconds(15), enFila: false)
            else { return nil }
            return r.state
        }
    }

    /// Asks for the pull requests not asked yet (issues and repos stay neutral).
    func pedir(_ refs: some Sequence<RefGithub>) {
        for g in refs where g.tipo == .pr && g.numero != nil && pedidos.insert(g).inserted {
            cola.append(g)
        }
        guard tarea == nil, !cola.isEmpty else { return }
        tarea = Task { [weak self] in await self?.vaciar() }
    }

    /// The person may have merged or closed one meanwhile (the conversation opened again, the
    /// window came back): the open and draft ones are asked again. What is shown stays until then.
    func refrescar() {
        let vivas = estados.filter { $0.value == .open || $0.value == .draft }.map(\.key)
        pedidos.subtract(vivas)
        pedir(vivas)
    }

    func olvidar() {
        cuenta += 1
        estados = [:]
        pedidos = []
        cola = []
    }

    private func vaciar() async {
        while !cola.isEmpty {
            let g = cola.removeFirst()
            let quien = cuenta
            let e = await preguntar(g)
            guard quien == cuenta else { continue }
            estados[g] = e
        }
        tarea = nil
    }
}
