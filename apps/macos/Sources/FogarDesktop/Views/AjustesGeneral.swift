import ServiceManagement
import SwiftUI

/// General: how it looks, whether it opens at login, this Mac's notices, and the version.
struct AjustesGeneral: View {
    @AppStorage("apariencia") private var apariencia = Apariencia.sistema

    var body: some View {
        let _ = cuerpo("AjustesGeneral")
        VStack(alignment: .leading, spacing: 8) {
            Text("Apariencia").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).padding(.leading, 16)
                .accessibilityAddTraits(.isHeader)
            Renglon {
                CeldaTema(apariencia: .sistema, elegida: $apariencia)
                EntreCeldas()
                CeldaTema(apariencia: .clara, elegida: $apariencia)
                EntreCeldas()
                CeldaTema(apariencia: .oscura, elegida: $apariencia)
            }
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

/// A window in that appearance, standing on the line the three share; «Automática» is half and half.
private struct CeldaTema: View {
    let apariencia: Apariencia
    @Binding var elegida: Apariencia
    @State private var hover = false

    private static let caja = CGRect(x: 0, y: 74, width: 120, height: 124)
    private static let alto: CGFloat = 112
    private static let marco = "M-600 196H0Q8 196 8 188V120Q8 112 16 112H104Q112 112 112 120V188Q112 196 120 196H720"

    var body: some View {
        let _ = cuerpo("CeldaTema")
        let si = apariencia == elegida, viva = si || hover, e = Self.alto / Self.caja.height
        Button { elegida = apariencia } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottom) {
                    ZStack {
                        ventana.environment(\.colorScheme, apariencia == .clara ? .light : .dark)
                        if apariencia == .sistema {
                            ventana.environment(\.colorScheme, .light).mask(alignment: .trailing) { Rectangle().frame(width: 52 * e) }
                        }
                    }
                    .frame(width: 104 * e, height: 84 * e)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7))
                    .padding(.bottom, 2 * e)
                    FormaTrazo(d: Self.marco, caja: Self.caja)
                        .stroke(viva ? Color.hueso : .huesoTenue, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                }
                .frame(height: Self.alto)
                .frame(maxWidth: .infinity)
                .clipped()
                HStack(spacing: 9) {
                    Circle().strokeBorder(viva ? Color.hueso : .bordeControl, lineWidth: si ? 5 : 1.5).frame(width: 17, height: 17)
                    Text(apariencia.titulo).font(Tipo.texto(15, peso: si ? 600 : 450)).foregroundStyle(viva ? Color.hueso : .huesoSuave)
                }
                .padding(.horizontal, 14).frame(height: 42)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(apariencia == .sistema ? "Sigue el modo claro u oscuro de tu Mac" : "")
        .accessibilityLabel(apariencia.titulo)
        .accessibilityHint(apariencia == .sistema ? "Sigue el modo claro u oscuro de tu Mac" : "")
        .accessibilityAddTraits(si ? .isSelected : [])
    }

    private var ventana: some View {
        HStack(spacing: 0) {
            Color.piedraAlta.frame(width: 23)
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(Color.hueso).frame(width: 27, height: 4.5)
                Capsule().fill(Color.hueso.opacity(0.35)).frame(width: 46, height: 3.5)
                Capsule().fill(Color.hueso.opacity(0.35)).frame(width: 34, height: 3.5)
            }
            .padding(.leading, 7).padding(.top, 13)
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
        let _ = cuerpo("FilaInicioSesion")
        VStack(spacing: 0) {
            FilaInterruptor(titulo: "Abrir Fogar al iniciar sesión", detalle: "Solo esta ventana: lo que va en segundo plano arranca aparte.", fallo: error,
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
        let _ = cuerpo("FilaAvisos")
        let estado = conv.vivo ? conv.cabecera?.notify_device : nil
        FilaInterruptor(titulo: Textos.avisosEnEsteMac,
                        detalle: estado == nil ? Textos.avisosSinSaber : Textos.avisosDetalle(suenan: avisos.disponible),
                        fallo: conv.errorAvisos,
                        encendido: Binding(get: { estado == true }, set: { conv.avisosAhora($0) }))
            .disabled(estado == nil || conv.cambiandoAvisos)
    }
}
