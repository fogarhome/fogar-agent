import FogarWire
import SwiftUI

/// The conversations, newest first, as the agent pushes them: «Nueva» on top, the open one on piedra
/// alta (like the sidebar's sections), and «en marcha» on any where Fogar is answering now, on this
/// Mac or another device (it also moves to the top). Nothing is kept by the app.
struct ListaConversaciones: View {
    @Environment(Conversacion.self) private var conv
    @Environment(AgentLink.self) private var link

    var body: some View {
        let abierta = conv.vista?.id
        let agentes = conv.agentes
        let predeterminado = conv.vista?.default_agent
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                // The title never wraps nor gives way: «Nueva» is an icon (named for VoiceOver and
                // in its tooltip), so both fit the list's fixed width (260).
                Text("Conversaciones").font(Tipo.etiqueta).suave()
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button { conv.nuevaAhora() } label: {
                    Label("Nueva conversación", systemImage: "square.and.pencil")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(Pildora(pequena: true))
                // Already new: nothing open and nothing shown (a failed create still can be cleared).
                // With agents but no default this device may use, one has to be chosen (the menu).
                .disabled(!conv.vivo || abierta == nil && (conv.vista?.entries.isEmpty ?? true)
                          || !agentes.isEmpty && predeterminado == nil)
                .help("Empezar una conversación nueva")
                if !agentes.isEmpty {
                    // Also while already new: choosing another agent is the point.
                    Menu {
                        ForEach(agentes, id: \.self) { a in
                            Button { conv.nuevaAhora(agente: a) } label: {
                                if a == predeterminado {
                                    Label("\(a) (predeterminado)", systemImage: "checkmark")
                                } else {
                                    Text(a)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!conv.vivo)
                    .help("Empezar una conversación nueva con otro agente")
                    .accessibilityLabel("Nueva con un agente")
                }
            }
            .padding(.horizontal, 6)
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let aviso = conv.avisoLista(listo: link.state.status?.phase == .ready) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if aviso == .cargando {
                                Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
                            } else if aviso == .fallida {
                                EstadoIcono(tono: .bad, tam: 12)
                            }
                            Text(Textos.avisoLista(aviso)).meta()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                    }
                    ForEach(conv.lista, id: \.id) { c in
                        FilaConversacion(conversacion: c, abierta: c.id == abierta,
                                         primerMensaje: c.id == abierta ? conv.primerMensaje : nil) { conv.abrirAhora(c.id) }
                            .disabled(!conv.vivo)
                    }
                }
                .animation(.easeOut(duration: Medida.base), value: conv.lista.map(\.id))
            }
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversaciones")
    }
}

private struct FilaConversacion: View {
    let conversacion: WireSummary
    let abierta: Bool
    /// Names it while the gateway has no title (the open one only).
    let primerMensaje: String?
    let elegir: () -> Void
    @State private var hover = false

    var body: some View {
        let titulo = Textos.tituloConversacion(conversacion, primerMensaje: primerMensaje)
        Button(action: elegir) {
            VStack(alignment: .leading, spacing: 4) {
                Text(titulo)
                    .font(Tipo.texto(14, peso: 550))
                    .lineLimit(1)
                    .foregroundStyle(abierta || hover ? Color.hueso : Color.huesoSuave)
                if conversacion.running {
                    HStack(spacing: 6) {
                        Brasa(tam: 6)
                        Text("en marcha").meta()
                    }
                } else if !conversacion.private {
                    Text("De toda la casa").meta()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(abierta ? Color.piedraAlta : hover ? Color.velo.opacity(0.5) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: Medida.rapido), value: hover)
        .accessibilityLabel(titulo + (conversacion.running ? ", en marcha" : ""))
        .accessibilityAddTraits(abierta ? .isSelected : [])
    }
}
