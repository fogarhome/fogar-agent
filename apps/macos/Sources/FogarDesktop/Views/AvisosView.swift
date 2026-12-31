import FogarWire
import SwiftUI

/// The floating alert: what it is, what it says, and what to do with it. A click on it (off its
/// buttons) opens the conversation it was asked in, if it has one.
struct ContenidoAviso: View {
    let modelo: Avisos
    var alMedir: (CGSize) -> Void = { _ in }
    /// Where VoiceOver is, while it is on the alert.
    @AccessibilityFocusState private var lector: Parte?

    private enum Parte { case mensaje, hecho, posponer, voz, cerrar }

    var body: some View {
        let _ = cuerpo("ContenidoAviso")
        // Nothing is drawn at rest: the hidden panel must cost nothing.
        if let a = modelo.dibujado {
            let espera = a.outcome == .waiting
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 36, height: 36).accessibilityHidden(true)
                    // The longest one (500 characters) scrolls instead of filling the screen. The button goes
                    // inside the scroll, never around it, or the scroll would take the click.
                    ViewThatFits(in: .vertical) {
                        abrible(a) { mensaje(a) }
                        ScrollView { abrible(a) { mensaje(a) } }
                    }
                    // Eight lines and a half: the cut one says there is more.
                    .frame(maxHeight: 212)
                    .fixedSize(horizontal: false, vertical: true)
                    // A press started on one alert does not end on the next.
                    iconos(a, espera: espera).id(a.id)
                }
                if espera { permiso(a).id(a.id) }
                if let fallo = modelo.fallos[a.id] {
                    LineaFallo(texto: fallo)
                } else if let nota = a.voice.flatMap(Textos.vozAviso) {
                    Text(nota).meta()
                }
            }
            .padding(14)
            .frame(width: PanelAviso.ancho, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(Cristal())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Aviso de Fogar")
            // The buttons are new with each alert: VoiceOver goes to the new words, and still holds it.
            .onChange(of: a.id) { if lector != nil { lector = .mensaje } }
            .onChange(of: lector) { _, v in modelo.lector(encima: v != nil) }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { alMedir($0) }
        }
    }

    /// A click opens its conversation, if it has one.
    @ViewBuilder
    private func abrible<V: View>(_ a: WireAlert, @ViewBuilder _ que: () -> V) -> some View {
        let v = que().contentShape(Rectangle()).accessibilityElement(children: .combine)
        if a.conversation != nil {
            Button { modelo.abrir(a) } label: { v }
                .buttonStyle(.plain)
                .help("Abrir la conversación")
                .accessibilityHint("Abre la conversación")
                .accessibilityFocused($lector, equals: .mensaje)
        } else {
            v.accessibilityFocused($lector, equals: .mensaje)
        }
    }

    private func mensaje(_ a: WireAlert) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Textos.texto(a)).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
            if let e = Textos.estado(a) { Text(e).font(Tipo.texto(13)).foregroundStyle(Color.hueso) }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // The flame is «happening now»; it breathes while the voice does.
                Group {
                    if modelo.hablando(a) { Brasa(tam: 7) } else { Circle().fill(Color.llama) }
                }
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
                Text([Textos.cabecera(a, ahora: Date()), modelo.enCola > 0 ? Textos.masEsperan(modelo.enCola) : nil]
                    .compactMap(\.self).joined(separator: " · "))
            }
            .meta()
        }
        .lineSpacing(2)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
    }

    /// Always in sight, without a menu; the name comes with the pointer.
    private func iconos(_ a: WireAlert, espera: Bool) -> some View {
        HStack(spacing: 2) {
            Group {
                BotonVozAviso(aviso: a, modelo: modelo).accessibilityFocused($lector, equals: .voz)
                if !espera {
                    icono(Textos.visto(a), "checkmark", .hecho) { await modelo.hecho(a.id) }
                        // Return only while the person has the keyboard here.
                        .keyboardShortcut(modelo.conTeclado ? .defaultAction : nil)
                    icono(Textos.posponer, "clock", .posponer) { await modelo.posponer(a.id) }
                }
            }
            .disabled(modelo.ocupados.contains(a.id))
            // Not «Visto»: it only gets out of the way.
            icono("Cerrar: sigue en la lista de avisos", "xmark", .cerrar) { modelo.descartar() }
        }
        .padding(.vertical, 4) // On the app icon's middle.
    }

    private func icono(_ nombre: String, _ simbolo: String, _ parte: Parte, _ accion: @escaping () async -> Void) -> some View {
        Button { Task { await accion() } } label: { Label(nombre, systemImage: simbolo) }
            .buttonStyle(BotonIcono())
            .help(nombre)
            .accessibilityFocused($lector, equals: parte)
    }

    /// In words: «seen» gives up an order that waits, and so would putting it off.
    private func permiso(_ a: WireAlert) -> some View {
        HStack(spacing: 8) {
            Button(Textos.continuar) { Task { await modelo.continuar(a) } }
                .keyboardShortcut(modelo.conTeclado ? .defaultAction : nil)
                .buttonStyle(Pildora(variante: .principal, pequena: true))
                .accessibilityFocused($lector, equals: .hecho)
            Button(Textos.noContinuar) { Task { await modelo.hecho(a.id) } }
                .buttonStyle(Pildora(pequena: true))
                .accessibilityFocused($lector, equals: .posponer)
        }
        .padding(.leading, 46) // Under the words.
        .disabled(modelo.ocupados.contains(a.id))
    }
}

/// macOS's own glass, with enough tint for the words over any app behind.
private struct Cristal: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular.tint(Color.noche.opacity(0.55)), in: .rect(cornerRadius: Medida.radioVidrio))
        } else {
            content.background { FondoFlotante(radio: Medida.radioVidrio) }
        }
    }
}

/// The stop square while it speaks, the speaker when silent.
private struct BotonVozAviso: View {
    let aviso: WireAlert
    let modelo: Avisos

    var body: some View {
        let _ = cuerpo("BotonVozAviso")
        let habla = modelo.hablando(aviso)
        Button { Task { if habla { await modelo.parar(aviso.id) } else { await modelo.escuchar(aviso.id) } } } label: {
            Label(habla ? "Parar" : "Escuchar", systemImage: habla ? "stop.fill" : "speaker.wave.2")
        }
        .buttonStyle(BotonIcono())
        .help(habla ? "Parar la voz del aviso" : "Escuchar el aviso")
        .accessibilityLabel(habla ? "Parar la voz del aviso" : "Escuchar el aviso")
    }
}

/// What went wrong, next to what caused it.
private struct LineaFallo: View {
    let texto: String

    var body: some View {
        let _ = cuerpo("LineaFallo")
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            EstadoIcono(tono: .bad, tam: 12)
            Text(texto).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true)
        }
        .font(Tipo.meta)
        .accessibilityElement(children: .combine)
    }
}

/// Pending alerts, running timers and reminders, in that order. Past `alto` it scrolls.
struct ListaAvisos: View {
    var alto: CGFloat = 420
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let _ = cuerpo("ListaAvisos")
        if avisos.vacio {
            VStack(alignment: .leading, spacing: 2) {
                Text(Textos.avisosVacio).font(Tipo.texto(13)).foregroundStyle(Color.huesoSuave)
                Text(Textos.avisosVacioPista).meta()
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    parte("Avisos pendientes", avisos.alertas, id: \.id) { FilaAviso(aviso: $0) }
                    parte("Temporizadores", avisos.temporizadores, id: \.id) { FilaAutomatizacion(cosa: $0) }
                    parte("Recordatorios", avisos.recordatorios, id: \.id) { FilaAutomatizacion(cosa: $0) }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: alto)
            .fixedSize(horizontal: false, vertical: true)
            // The countdowns stop when nobody can see them.
            .vigilaVisibilidad()
        }
    }

    @ViewBuilder
    private func parte<T, F: View>(_ titulo: String, _ cosas: [T], id: KeyPath<T, String>,
                                     @ViewBuilder fila: @escaping (T) -> F) -> some View {
        if !cosas.isEmpty {
            Text(titulo).font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoTenue)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(cosas, id: id) { fila($0) }
        }
    }
}

/// An alert nobody has seen yet.
private struct FilaAviso: View {
    let aviso: WireAlert
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let _ = cuerpo("FilaAviso")
        VStack(alignment: .leading, spacing: 6) {
            if aviso.conversation != nil {
                Button { avisos.abrir(aviso) } label: { texto }
                    .buttonStyle(.plain)
                    .help("Abrir la conversación")
                    .accessibilityHint("Abre la conversación")
            } else {
                texto
            }
            HStack(spacing: 6) {
                if aviso.outcome == .waiting {
                    Button(Textos.continuar) { Task { await avisos.continuar(aviso) } }
                    Button(Textos.noContinuar) { Task { await avisos.hecho(aviso.id) } }
                } else {
                    Button(Textos.visto(aviso)) { Task { await avisos.hecho(aviso.id) } }
                    Button(Textos.posponer) { Task { await avisos.posponer(aviso.id) } }
                }
                BotonVozAviso(aviso: aviso, modelo: avisos)
            }
            .buttonStyle(AccionTexto())
            .disabled(avisos.ocupados.contains(aviso.id))
            if let fallo = avisos.fallos[aviso.id] {
                LineaFallo(texto: fallo)
            } else if let nota = aviso.voice.flatMap(Textos.vozAviso) {
                Text(nota).meta()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private var texto: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Textos.texto(aviso)).font(Tipo.texto(14, peso: 550)).foregroundStyle(Color.hueso)
                .lineLimit(4)
                .help(Textos.texto(aviso))
            if let e = Textos.estado(aviso) {
                Text(e).font(Tipo.texto(13)).foregroundStyle(Color.huesoSuave).fixedSize(horizontal: false, vertical: true)
            }
            Text(Textos.detalle(aviso, ahora: Date())).meta()
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A running timer with its countdown, or a reminder with when it goes off next.
private struct FilaAutomatizacion: View {
    let cosa: WireAutomation
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let _ = cuerpo("FilaAutomatizacion")
        let nombre = Textos.texto(cosa)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nombre).font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                        .lineLimit(2)
                        .help(nombre)
                    if cosa.kind == .reminder {
                        Text(Textos.cuando(cosa, ahora: Date())).meta().fixedSize(horizontal: false, vertical: true)
                    } else if cosa.home {
                        Text("Para la casa").meta()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if cosa.kind == .timer { CuentaAtrasTemporizador(fin: Date(ms: cosa.next_ms)) }
                Button("Cancelar") { Task { await avisos.cancelar(cosa.id) } }
                    .buttonStyle(AccionTexto())
                    .disabled(avisos.ocupados.contains(cosa.id))
                    .accessibilityLabel("Cancelar \(nombre)")
            }
            if let fallo = avisos.fallos[cosa.id] { LineaFallo(texto: fallo) }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Once a second, only while its window can be seen.
private struct CuentaAtrasTemporizador: View {
    let fin: Date
    @Environment(\.ventanaVisible) private var visible

    var body: some View {
        let _ = cuerpo("CuentaAtrasTemporizador")
        if visible {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in cifra(ctx.date) }
        } else {
            cifra(Date())
        }
    }

    private func cifra(_ ahora: Date) -> some View {
        Text(Textos.cuentaAtras(fin, ahora: ahora))
            .font(Tipo.texto(14, peso: 550)).monospacedDigit()
            .foregroundStyle(Color.hueso)
            .fixedSize()
            .accessibilityLabel(Textos.quedan(fin, ahora: ahora))
    }
}

/// The top band's «N avisos»: opens the list in a popover (also ⌘⇧A).
struct PildoraAvisos: View {
    var compacta = false
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let _ = cuerpo("PildoraAvisos")
        @Bindable var avisos = avisos
        let n = avisos.alertas.count
        let cuantos = n == 0 ? "Avisos" : n == 1 ? "1 aviso" : "\(n) avisos"
        Button { avisos.mostrar.toggle() } label: {
            if compacta && n == 0 {
                Image(systemName: "bell.fill")
            } else {
                Label(compacta ? "\(n)" : cuantos, systemImage: "bell.fill")
                    .labelStyle(.titleAndIcon)
            }
        }
        .accessibilityLabel(cuantos)
        .buttonStyle(Pildora(pequena: true))
        .help("Avisos y temporizadores (⌘⇧A)")
        .popover(isPresented: $avisos.mostrar, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Avisos y temporizadores").font(Tipo.h2).foregroundStyle(Color.hueso)
                    .accessibilityAddTraits(.isHeader)
                ListaAvisos(alto: 520)
            }
            .padding(16)
            .frame(width: 420, alignment: .leading)
            .background(Color.noche)
        }
    }
}
