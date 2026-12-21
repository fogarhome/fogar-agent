import Testing
@testable import FogarDesktop

/// The dictation key's gestures (spec S10): hold, one tap (ends on silence), two taps (hands free).
@Suite struct GestoDictadoTests {
    private func corre(_ pasos: [(GestoDictado.Evento, Double)]) -> [GestoDictado.Accion?] {
        var g = GestoDictado()
        return pasos.map { g.on($0.0, at: $0.1) }
    }

    @Test func holdRecordsWhileDownAndReleaseEnds() {
        #expect(corre([(.pulsa, 0), (.suelta, 1.2)]) == [.empieza(.mantener), .termina])
    }

    @Test func oneTapTurnsAutoAndTheCoreEndsIt() {
        var g = GestoDictado()
        #expect(g.on(.pulsa, at: 0) == .empieza(.mantener))
        #expect(g.on(.suelta, at: 0.1) == .cambia(.auto))
        #expect(g.grabando)
        #expect(g.on(.tomaTerminada, at: 2) == nil)
        #expect(!g.grabando)
        #expect(g.on(.pulsa, at: 3) == .empieza(.mantener)) // ready for the next take
    }

    @Test func aLatePressInAutoEndsTheTake() {
        #expect(corre([(.pulsa, 0), (.suelta, 0.1), (.pulsa, 1), (.suelta, 1.1)])
            == [.empieza(.mantener), .cambia(.auto), .termina, nil])
    }

    @Test func twoTapsAreHandsFreeUntilTheNextPress() {
        #expect(corre([(.pulsa, 0), (.suelta, 0.1), (.pulsa, 0.3), (.suelta, 0.4),
                       (.pulsa, 20), (.suelta, 20.1), (.pulsa, 21)])
            == [.empieza(.mantener), .cambia(.auto), .cambia(.manosLibres), nil,
                .termina, nil, .empieza(.mantener)])
    }

    @Test func anotherKeyWhileHeldCancelsQuietly() {
        // ⌥2 = @ on a Spanish keyboard must not dictate.
        #expect(corre([(.pulsa, 0), (.otraTecla, 0.05), (.suelta, 0.1), (.pulsa, 1)])
            == [.empieza(.mantener), .cancela, nil, .empieza(.mantener)])
    }

    @Test func anotherKeyWhileHandsFreeIsTyping() {
        #expect(corre([(.pulsa, 0), (.suelta, 0.1), (.pulsa, 0.3), (.suelta, 0.4), (.otraTecla, 2)])
            == [.empieza(.mantener), .cambia(.auto), .cambia(.manosLibres), nil, nil])
    }

    @Test func escapeCancelsInAnyRecordingState() {
        #expect(corre([(.pulsa, 0), (.escape, 0.5), (.suelta, 0.6)]) == [.empieza(.mantener), .cancela, nil])
        #expect(corre([(.pulsa, 0), (.suelta, 0.1), (.escape, 1)]) == [.empieza(.mantener), .cambia(.auto), .cancela])
        #expect(corre([(.escape, 0)]) == [nil])
    }

    @Test func aTakeEndedWhileHeldSwallowsTheRelease() {
        // The core cut the take (115 s) while the key is still down: the release must not start anything.
        #expect(corre([(.pulsa, 0), (.tomaTerminada, 115), (.suelta, 116), (.pulsa, 117)])
            == [.empieza(.mantener), nil, nil, .empieza(.mantener)])
    }

    @Test func holdThresholdIsInclusiveAndDoubleTapUsesTheWindow() {
        #expect(corre([(.pulsa, 0), (.suelta, 0.3)]) == [.empieza(.mantener), .termina])
        #expect(corre([(.pulsa, 0), (.suelta, 0.1), (.pulsa, 0.4)])
            == [.empieza(.mantener), .cambia(.auto), .cambia(.manosLibres)])
    }
}
