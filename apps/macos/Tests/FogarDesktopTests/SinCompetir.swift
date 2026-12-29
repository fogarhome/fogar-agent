import Testing

/// Takes turns with the other tests that carry it: one of them runs at a time. On the timed test
/// (`veinteKBEnQuinientosTrozos`) and the heavy counting suites (`Repintado*`), so the wall-clock
/// budget of the first never pays for the others running beside it. Waiting holds no thread.
struct SinCompetir: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    /// Each test case, never a whole suite: a suite holding the turn would wait for its own tests.
    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        testCase == nil ? nil : self
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await Turno.compartido.entrar()
        do {
            try await function()
        } catch {
            await Turno.compartido.salir()
            throw error
        }
        await Turno.compartido.salir()
    }
}

extension Trait where Self == SinCompetir {
    static var sinCompetir: Self { Self() }
}

/// One holder at a time, in arrival order.
private actor Turno {
    static let compartido = Turno()
    private var ocupado = false
    private var esperan: [CheckedContinuation<Void, Never>] = []

    func entrar() async {
        if ocupado {
            await withCheckedContinuation { esperan.append($0) } // `salir` hands the turn over
        }
        ocupado = true
    }

    func salir() {
        if esperan.isEmpty { ocupado = false } else { esperan.removeFirst().resume() }
    }
}
