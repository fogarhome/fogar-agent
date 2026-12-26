import ServiceManagement
import SwiftUI

/// General: how it looks, whether it opens at login, this Mac's notices, and the version.
struct AjustesGeneral: View {
    @AppStorage("apariencia") private var apariencia = Apariencia.sistema

    var body: some View {
        Grupo(titulo: "Apariencia") {
            HStack(spacing: 18) {
                ForEach([Apariencia.sistema, .clara, .oscura]) { a in
                    MiniaturaTema(apariencia: a, elegida: a == apariencia) { apariencia = a }
                }
            }
            .padding(.vertical, 5)
            .modifier(EnFila())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Apariencia")
        }
        Grupo(titulo: "En este Mac") {
            FilaInicioSesion()
            Separador()
            FilaAvisos()
        }
        Text("Fogar Desktop \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "en desarrollo")")
            .meta().textSelection(.enabled).padding(.leading, 16)
    }
}

/// A small window in that appearance; «Automática» is half and half.
private struct MiniaturaTema: View {
    let apariencia: Apariencia
    let elegida: Bool
    let elegir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: elegir) {
            VStack(spacing: 7) {
                ZStack {
                    ventana.environment(\.colorScheme, apariencia == .clara ? .light : .dark)
                    if apariencia == .sistema {
                        ventana.environment(\.colorScheme, .light)
                            .mask(alignment: .trailing) { Rectangle().frame(width: 54) }
                    }
                }
                .frame(width: 108, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.veta, lineWidth: 1))
                .padding(4)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(elegida ? Color.hueso : hover ? Color.bordeControl : .clear, lineWidth: elegida ? 2 : 1)
                }
                Text(apariencia.titulo).font(Tipo.texto(13, peso: elegida ? 600 : 450))
                    .foregroundStyle(elegida || hover ? Color.hueso : .huesoSuave)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(apariencia == .sistema ? "Sigue el modo claro u oscuro de tu Mac" : "")
        .accessibilityLabel(apariencia.titulo)
        .accessibilityHint(apariencia == .sistema ? "Sigue el modo claro u oscuro de tu Mac" : "")
        .accessibilityAddTraits(elegida ? .isSelected : [])
    }

    private var ventana: some View {
        HStack(spacing: 0) {
            Color.piedraAlta.frame(width: 26)
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(Color.hueso).frame(width: 30, height: 5)
                Capsule().fill(Color.hueso.opacity(0.35)).frame(width: 52, height: 4)
                Capsule().fill(Color.hueso.opacity(0.35)).frame(width: 42, height: 4)
            }
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.noche)
        }
    }
}

/// The system's own login item (`SMAppService.mainApp`); the agent starts apart.
private struct FilaInicioSesion: View {
    @State private var estado = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            FilaInterruptor(titulo: "Abrir Fogar al iniciar sesión", detalle: "Solo esta ventana: el agente arranca aparte.", fallo: error,
                            encendido: Binding(get: { estado == .enabled }, set: { cambiar($0) }))
            if estado == .requiresApproval {
                Separador()
                FilaAjuste(titulo: "Falta tu permiso en Ajustes del Sistema") {
                    Button("Abrir Ítems de inicio…") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(Pildora(pequena: true))
                }
            }
        }
        .onAppear { estado = SMAppService.mainApp.status }
        // Back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            estado = SMAppService.mainApp.status
        }
    }

    private func cambiar(_ on: Bool) {
        error = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "macOS no ha dejado cambiarlo: \(error.localizedDescription)"
        }
        estado = SMAppService.mainApp.status
    }
}

/// This Mac as the person's notification device. The switch shows what the agent says; while that
/// is unknown (offline, no session) it is off and disabled.
private struct FilaAvisos: View {
    @Environment(Conversacion.self) private var conv
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let estado = conv.vivo ? conv.cabecera?.notify_device : nil
        FilaInterruptor(titulo: Textos.avisosEnEsteMac,
                        detalle: estado == nil ? Textos.avisosSinSaber : Textos.avisosDetalle(suenan: avisos.disponible),
                        fallo: conv.errorAvisos,
                        encendido: Binding(get: { estado == true }, set: { conv.avisosAhora($0) }))
            .disabled(estado == nil || conv.cambiandoAvisos)
    }
}
