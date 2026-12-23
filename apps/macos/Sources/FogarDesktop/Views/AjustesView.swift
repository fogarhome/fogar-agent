import SwiftUI

/// The parts of Ajustes, in the order of the selector.
enum ApartadoAjustes: String, CaseIterable, Identifiable {
    case general, voz, cuenta, agente
    var id: Self { self }

    var titulo: String {
        switch self {
        case .general: "General"
        case .voz: "Voz"
        case .cuenta: "Cuenta"
        case .agente: "Agente"
        }
    }
}

/// Ajustes: four parts with their selector always in sight (HIG Settings), in the main window only
/// (account menu or ⌘,). It opens where the person left it. «Mi vocabulario» is a page inside Voz.
struct AjustesView: View {
    @Environment(Navegacion.self) private var nav
    @Environment(ServicioAgente.self) private var servicio
    @Environment(Vocabulario.self) private var voc
    @Environment(AgentLink.self) private var link
    @AppStorage("apartadoAjustes") private var apartado = ApartadoAjustes.general
    @State private var enVocabulario = false
    /// «Cerrar sesión» on its way, and how the last one went: here, so a look at another part
    /// neither hides it nor lets a second one start.
    @State private var cerrando = false
    @State private var cierre: AvisoCierre?

    private var vocabulario: Bool { apartado == .voz && enVocabulario }

    var body: some View {
        VStack(spacing: 0) {
            // Outside the scroll: always in sight, and changing part does not take its focus.
            VStack(alignment: .leading, spacing: 16) {
                cabecera
                if apartado != .agente, let texto = servicio.estado.flatMap(Textos.agenteNoArranca) { avisoAgente(texto) }
            }
            .modifier(Columna())
            .padding(.top, 12)
            .padding(.bottom, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) { contenido }
                    .modifier(Columna())
                    .padding(.top, 4)
                    .padding(.bottom, 32)
            }
            // Each part starts at its top.
            .id(vocabulario ? "vocabulario" : apartado.rawValue)
        }
        .background(Color.noche)
        .tint(.hueso)
        .navigationTitle("Ajustes")
        // Asked before this page existed, or while it is open.
        .onChange(of: nav.verVocabulario, initial: true) { _, pedido in
            guard pedido else { return }
            nav.verVocabulario = false
            apartado = .voz
            enVocabulario = true
        }
        // `AjustesCuenta` asks for the confirmation and clears the request.
        .onChange(of: nav.pedirCierre, initial: true) { _, pedido in if pedido { apartado = .cuenta } }
        .onChange(of: nav.verCuenta, initial: true) { _, pedido in
            guard pedido else { return }
            nav.verCuenta = false
            apartado = .cuenta
        }
        .onChange(of: nav.verVoz, initial: true) { _, pedido in
            guard pedido else { return }
            nav.verVoz = false
            apartado = .voz
            enVocabulario = false
        }
        // The vocabulary, read on entering Voz and again when the connection comes back or the
        // account changes (what was shown may be another account's). Here, not in Voz: its page in
        // and out reads nothing.
        .task(id: apartado == .voz ? "\(voc.vivo)|\(voc.cuenta)" : nil) { if apartado == .voz { await voc.cargar() } }
        // And when the gateway can answer, if it could not before (signing in takes a moment).
        .onChange(of: link.state.status?.phase == .ready) { _, lista in
            if lista, apartado == .voz, voc.estado != .listo { Task { await voc.cargar() } }
        }
        // And, without clearing the lists or the fields, when the gateway learns something new.
        .onChange(of: voc.seqAprendido) { _, s in
            if s != nil, apartado == .voz { Task { await voc.cargar(limpiando: false) } }
        }
        // The selector always lands on the part itself, not on the page left open inside it.
        .onChange(of: apartado) { _, a in if a != .voz { enVocabulario = false } }
    }

    @ViewBuilder private var cabecera: some View {
        if vocabulario {
            VStack(alignment: .leading, spacing: 6) {
                Button { enVocabulario = false } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                        Text(ApartadoAjustes.voz.titulo)
                    }
                }
                .buttonStyle(AccionTexto(fondoEnReposo: false))
                .keyboardShortcut("[", modifiers: .command)
                .help("Volver a Voz")
                .accessibilityLabel("Volver a Voz")
                .padding(.leading, -8)
                Text(Textos.vocabularioTitulo).titularFogar(26)
            }
            .padding(.leading, 16)
        } else {
            HStack {
                Text("Ajustes").titularFogar(26)
                Spacer(minLength: 24)
                Picker("Apartado de Ajustes", selection: $apartado) {
                    ForEach(ApartadoAjustes.allCases) { Text($0.titulo).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.large)
                .fixedSize()
            }
            .padding(.leading, 16)
        }
    }

    @ViewBuilder private var contenido: some View {
        switch apartado {
        case .general: AjustesGeneral()
        case .voz: AjustesVoz(enVocabulario: $enVocabulario)
        case .cuenta: AjustesCuenta(trabajando: $cerrando, cierre: $cierre)
        case .agente: AjustesAgente()
        }
    }

    /// Without the agent nothing in Fogar works, so it is said in every part.
    private func avisoAgente(_ texto: String) -> some View {
        Grupo {
            FilaAjuste(titulo: texto) {
                Button("Ver Agente") { apartado = .agente }.buttonStyle(Pildora(pequena: true))
            }
        }
    }
}

/// The form's column: centred, so a wide window has no empty band on one side.
private struct Columna: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: 640, alignment: .leading).padding(.horizontal, 32).frame(maxWidth: .infinity)
    }
}
