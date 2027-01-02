import FogarWire
import Foundation

/// What the conversation says. Same voice as the rest of `Textos`: Spanish, short, only what the
/// agent knows.
extension Textos {
    /// `refused` to a conversation request, by the agent's reason (`fogar-core::ipc`).
    static func rechazo(_ motivo: String) -> String {
        switch motivo {
        case "engine busy": "El agente está ocupado ahora mismo. Prueba otra vez en un momento."
        case "needs the signed Fogar app": "El agente solo deja hacer esto a la app de Fogar firmada como él."
        case "unsupported request": "Este agente todavía no sabe hacer esto. Instala el agente que va con esta app."
        case "ipc version mismatch": "El agente habla otra versión que esta app. Actualiza el que esté atrasado."
        default: "El agente no ha aceptado esto. Prueba otra vez."
        }
    }

    static let tomaPerdida = "Se perdió la conexión con el agente y la grabación se descartó. Vuelve a grabar cuando reconecte."

    static let microDenegado = "Fogar no puede usar el micrófono. Ábrelo en Ajustes del Sistema → Privacidad y seguridad → Micrófono."

    static let corteSilencio = "He parado de grabar porque no te oía. Revisa el texto y envíalo."
    static let corteSeguridad = "He parado de grabar porque la toma era muy larga. Revisa el texto y envíalo."

    /// Words of a dictation were lost: what happened and what to do, by what is left of it.
    static func incompleto(_ motivo: WireIncompleteReason, hayTexto: Bool) -> String {
        if hayTexto { return "Se perdió parte de lo que dijiste. Revisa el texto y complétalo, o bórralo y repite el dictado." }
        return motivo == .speechOff
            ? "La voz no está disponible ahora. Repite el dictado en un rato."
            : "No se pudo transcribir lo que dijiste. Repite el dictado."
    }

    static func aviso(_ n: WireNotice) -> String {
        switch n {
        case .silenceCut: corteSilencio
        case .safetyCut: corteSeguridad
        case .incomplete(let i): incompleto(i.reason, hayTexto: i.has_text)
        }
    }

    /// `CancelTurn` while the agent has no link: nothing could be asked to stop.
    static let cancelarSinConexion = "Fogar no está conectado: no se pudo parar."

    static func rechazoTexto(_ r: WireTextRefusal) -> String {
        switch r {
        case .empty: "Escribe algo antes de enviarlo."
        case .tooLong: "Es demasiado largo para un mensaje. Pártelo en dos."
        case .notReady: "Fogar no está conectado al gateway ahora. Tu texto sigue en la caja."
        case .recording: "Termina de grabar antes de enviar texto."
        case .missingScope: soloLectura
        }
    }

    static let agenteNoDisponible = "Ese agente no está disponible para este Mac."

    /// A v7 action (send now aside) that the agent did not do.
    static func rechazoAccion(_ r: WireActionRefusal) -> String {
        switch r {
        case .agentNotAllowed: agenteNoDisponible
        case .notReady: "Fogar no está conectado al gateway ahora. Prueba cuando vuelva."
        case .busy: rechazo("engine busy")
        case .missingScope: soloLectura
        case .noHistoryId: "No se pueden cargar mensajes más antiguos de esta conversación."
        case .limitReached: "Ya hay demasiados temporizadores y recordatorios. Cancela alguno y vuelve a probar."
        case .notWaiting: "Este encargo ya no espera tu permiso."
        }
    }

    /// The quiet note under a reply whose voice could not play (`nil`: nothing to say).
    static func escucha(_ e: WireListenState) -> String? {
        switch e {
        case .loading, .playing: nil
        case .unavailable: "No se puede escuchar esta respuesta"
        case .noVoice: "La voz no está disponible ahora"
        case .failed: "No se ha podido reproducir"
        }
    }

    /// The start of a reply, to say which one a button is about (VoiceOver).
    static func inicio(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 60 ? String(t.prefix(60)) + "…" : t
    }

    static let dictadoPerdido = "Se perdió la conexión con el agente y con ella lo dictado. Prueba otra vez."
    static let dictadoPideMicro = "Permite el micrófono a Fogar y vuelve a dictar."
    static let dictadoFallido = "No te he oído, o no se ha podido transcribir."
    static let dictadoCopiado = "Copiado. Pégalo con ⌘V."
    static let dictadoQuiza = "Si no se ha escrito, pégalo con ⌘V."
    static let dictadoSinCopiar = "Otra app tiene ocupado el portapapeles y el texto se ha perdido. Vuelve a dictar."
    static let dictadoIncompleto = "Puede faltar el final: revisa el texto."

    static let avisosEnEsteMac = "Recibir avisos en este Mac"
    /// `suenan`: this gateway has reminders. They ring on the notification device; a timer, where it was asked.
    static func avisosDetalle(suenan: Bool) -> String {
        "Cuando Fogar te escriba por su cuenta, lo verás en la conversación."
            + (suenan ? " Tus recordatorios suenan aquí; un temporizador, en el dispositivo donde lo pides." : "")
    }
    static let avisosSinSaber = "Sin conexión con Fogar no se sabe si este Mac recibe los avisos."

    static func rechazoToma(_ r: WireCaptureRefusal) -> String {
        switch r {
        case .notSubscribed: "La app ha perdido la conversación con el agente. Espera un momento y prueba otra vez."
        case .permissionNotDetermined: "Antes de grabar, permite el micrófono."
        case .permissionDenied: microDenegado
        case .noMicrophone: "Este Mac no tiene un micrófono que Fogar pueda usar."
        case .notReady: "Fogar no está conectado al gateway ahora. Puedes escribir cuando vuelva."
        case .noTranscriber: "El gateway no puede transcribir ahora. Escribe, que eso sí funciona."
        case .busy: "Ya hay una grabación en marcha."
        }
    }

    /// The microphone button's help and VoiceOver hint.
    static func micro(_ e: EstadoMicro) -> String {
        switch e {
        case .listo: "Pulsa para hablar: verás el texto mientras hablas."
        case .sinConexion: "Sin conexión con Fogar: ahora no se puede grabar."
        case .soloAppFirmada: "La conversación solo funciona con la app de Fogar firmada como el agente."
        case .sinTranscriptor: "El gateway no puede transcribir ahora. Escribe, o prueba a dictar en un rato."
        case .pedirPermiso: "Fogar necesita tu permiso para usar el micrófono."
        case .denegado: microDenegado
        case .desconocido: "Fogar aún no sabe si puede usar el micrófono de este Mac. Puedes escribir."
        }
    }

    static let cargandoHilo = "Cargando la conversación…"

    /// The open conversation's history failed; the agent asks again by itself. `visto`: what it
    /// last showed is still on screen.
    static func hiloFallido(visto: Bool) -> String {
        visto ? "No se ha podido actualizar esta conversación. Puede que falten mensajes; Fogar lo vuelve a intentar."
            : "No se ha podido cargar esta conversación. Fogar lo vuelve a intentar."
    }

    /// `casa`: the home's name, when known.
    static func avisoLista(_ a: AvisoLista, casa: String?) -> String {
        switch a {
        case .ninguna: "Aún no hay conversaciones. Escribe y empieza una."
        case .cargando: "Cargando tus conversaciones…"
        case .fallida: "No se han podido cargar tus conversaciones."
        case .sinAgente: "El agente de Fogar no contesta"
        case .sinGateway: "Sin conexión con \(casa ?? "tu casa")"
        }
    }

    /// The line under the box when the conversation itself is not available.
    static func enlace(_ e: EnlaceConversacion, listo: Bool) -> String? {
        switch e {
        case .viva: listo ? nil : "Sin conexión. Puedes leer lo que ya está aquí. Lo que escribas se queda en la caja hasta que vuelva."
        case .buscando: "Conectando con el agente…"
        case .sinAgente: "El agente no está en marcha. Arráncalo y la conversación vuelve sola."
        case .soloAppFirmada: "El agente solo abre la conversación a la app de Fogar firmada como él. Instala la app que va con el agente."
        case .noDisponible: "Esta app y el agente no se entienden: actualiza el que esté atrasado (mira Estado)."
        }
    }

    /// The progress line of an open turn.
    static func progreso(_ p: WireProgress, herramienta: String?) -> String {
        switch p {
        case .preparing: "Preparando…"
        case .thinking: "Pensando…"
        case .tool: herramienta.flatMap(nombreSeguro).map { "Usando \($0)…" } ?? "Usando una herramienta…"
        case .working: "Trabajando…"
        }
    }

    /// How a turn ended, when it is worth a line (`done` is not).
    static func desenlace(_ t: WireTurn) -> String? {
        switch t.outcome {
        case nil, .done?: nil
        case .cancelled?: "Cancelada."
        case .interrupted?: "Se cortó antes de terminar."
        case .replaced?: "Fogar pasó a tu siguiente mensaje."
        case .timeout?: "Fogar tardó demasiado y lo dejó."
        case .closed?: "Se cerró la conexión con el gateway."
        case .error?: t.error_code.flatMap(fraseOrquestador) ?? t.error_code.flatMap(rechazoEnvio)
            ?? t.error_code.flatMap(nombreSeguro).map { "Algo falló en el gateway (\($0))." } ?? "Algo falló en el gateway."
        }
    }

    /// Gateway 5.0 orchestrator errors, each with its own phrase; any other code keeps the generic one.
    static func fraseOrquestador(_ code: String) -> String? {
        switch code {
        case "orchestrator_auth_failed": "El modelo de Fogar no tiene acceso ahora: lo tiene que arreglar quien administra Fogar."
        case "orchestrator_model_unavailable": "El modelo de Fogar no está disponible ahora."
        case "orchestrator_rate_limited": "El modelo está saturado o sin saldo. Prueba más tarde."
        case "orchestrator_timeout": "Fogar tardó demasiado en responder."
        case "orchestrator_agent_unavailable": "Este agente ya no está disponible para este Mac."
        default: nil
        }
    }

    /// The gateway let nothing out, and why: under the message, or as the end of its turn.
    static func rechazoEnvio(_ code: String) -> String? {
        switch code {
        case "conversation_deleting": "No se envió: este chat se está eliminando."
        case "command_not_permitted": "No se envió: OpenClaw lo tomaría como una orden y tu cuenta no puede darlas. Si solo quieres hablar de ella, empieza con otra palabra."
        case "guest_not_allowed": "No se envió: un invitado no puede escribir en un chat privado."
        case "orchestrator_not_isolated": "No se envió: OpenClaw no separa a los agentes entre sí, y así Fogar no contesta en los chats de la casa. Lo arregla quien administra Fogar. Los privados siguen funcionando."
        case "orchestrator_isolation_unknown": "No se envió: Fogar no ha podido comprobar si OpenClaw separa a los agentes entre sí, y sin saberlo no contesta en los chats de la casa. Lo mira quien administra Fogar. Los privados siguen funcionando."
        default: nil
        }
    }

    /// A tool name or error code is shown only when it is a plain identifier (`[A-Za-z0-9_.:-]`,
    /// 1–64): anything else from the gateway could be text dressed up as the app's own words.
    static func nombreSeguro(_ s: String) -> String? {
        guard (1...64).contains(s.unicodeScalars.count),
              s.unicodeScalars.allSatisfy({ c in
                  ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c) || "_.:-".unicodeScalars.contains(c)
              })
        else { return nil }
        return s
    }

    static let pushEtiqueta = "Fogar te escribió"

    /// A conversation's name in the list. OpenClaw titles it from the first message, but one
    /// started elsewhere (the web) may have no title yet: then its first message when the app has
    /// it (`Conversacion.primerMensaje`, the open one only), else the day of its last turn. The
    /// gateway's list carries nothing else (no preview, no first message).
    static func tituloConversacion(_ c: WireSummary, primerMensaje: String? = nil, zona: TimeZone = .current) -> String {
        let t = c.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !t.isEmpty { return t }
        if let p = primerMensaje.map({ recorte($0) }), !p.isEmpty { return p }
        if let d = c.last_turn_at.flatMap(fecha) { return "Conversación del \(dia(d, zona: zona))" }
        return "Conversación nueva"
    }

    /// One line of at most `max` characters (spaces and line breaks collapsed), without control,
    /// bidi or invisible characters: a message's text named as the app's own (a title).
    static func recorte(_ s: String, max: Int = 40) -> String {
        let unaLinea = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let t = String(String.UnicodeScalarView(unaLinea.unicodeScalars.filter { !enganoso($0) }))
            .split(separator: " ").joined(separator: " ")
        return t.count > max ? String(t.prefix(max)).trimmingCharacters(in: .whitespaces) + "…" : t
    }

    /// A control, bidi or invisible format character (UI spoofing): the core's
    /// `discovery::spoofing`, which cleans the gateway's names and titles.
    static func enganoso(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF: true
        default: c.properties.generalCategory == .control
        }
    }

    /// The gateway's `last_turn_at` (RFC 3339; its fraction may have nanoseconds, more than
    /// `ISO8601DateFormatter` reads, so it goes: only the day is shown).
    static func fecha(_ s: String) -> Date? {
        var t = s
        if let punto = t.firstIndex(of: "."),
           let fin = t[punto...].dropFirst().firstIndex(where: { !$0.isNumber }) {
            t.removeSubrange(punto..<fin)
        }
        return lectorFecha.date(from: t)
    }

    private static let lectorFecha = ISO8601DateFormatter()

    /// «27 de noviembre».
    static func dia(_ d: Date, zona: TimeZone) -> String {
        if formatoDia.timeZone != zona { formatoDia.timeZone = zona }
        return formatoDia.string(from: d)
    }

    /// Main actor only (the module's default isolation): its zone changes per call.
    private static let formatoDia: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_ES")
        f.dateFormat = "d 'de' MMMM"
        return f
    }()

    /// Over the pending messages, above the box.
    static func pendientesCabecera(_ n: Int) -> String {
        "En cola: \(n == 1 ? "va" : "van") cuando Fogar termine"
    }

    /// The open conversation went away (deleted elsewhere, or the agent started again) with text in
    /// the box.
    static let conversacionCerrada = "La conversación se ha cerrado. Lo que escribías sigue en la caja: si lo envías, empezará una nueva."

    /// The transcript came with another conversation open (or could not be sent to its own, and it
    /// may have arrived).
    static let dictadoEnSuChat = "Lo que dictaste está en la caja del chat donde lo dictaste. Mira que no aparezca ya allí antes de enviarlo."

    /// «Enviar ya» on a pending message, and another conversation opened meanwhile.
    static let reenvioEnLaCaja = "Tu mensaje pendiente ha vuelto a la caja de su conversación. Mira que no siga allí antes de enviarlo."

    /// «Enviar ya» on a pending message, and then a cancel, a dropped connection or the
    /// conversation read again: whether it went is not known.
    static let reenvioEnLaCajaSinSaber = "Tu mensaje pendiente ha vuelto a la caja. Mira si ya aparece en la conversación antes de enviarlo."

    /// A file's name, cut in the middle: how it ends says what it is.
    static func medio(_ s: String) -> String { s.count <= 28 ? s : s.prefix(15) + "…" + s.suffix(12) }

    /// What a file is and how much it takes: «PDF · 214 KB». A size nobody knows is not said.
    static func datosArchivo(_ a: ArchivoVisible) -> String { datosArchivo(nombre: a.nombre, mime: a.mime, bytes: a.bytes) }

    static func datosArchivo(nombre: String, mime: String, bytes: Int) -> String {
        let tipo = switch mime {
        case "application/pdf": "PDF"
        case "text/plain": "Texto"
        case "text/markdown": "Markdown"
        case "text/csv": "CSV"
        case "application/json": "JSON"
        case _ where mime.hasPrefix("image/"): "Imagen"
        default: (nombre as NSString).pathExtension.isEmpty ? "Archivo" : (nombre as NSString).pathExtension.prefix(5).uppercased()
        }
        return bytes > 0 ? "\(tipo) · \(Adjuntar.peso(bytes))" : tipo
    }

    /// A message as VoiceOver reads it.
    static func leido(_ m: WireMessage) -> String {
        let archivos = m.attachments.map(\.name).joined(separator: ", ")
        return "\(autorMensaje(m)): \(m.text)" + (archivos.isEmpty ? "" : "\(m.text.isEmpty ? "" : ". ")Archivos: \(archivos)")
    }

    /// The files of a reply, for VoiceOver when it ends or one comes; nil without any.
    static func archivosDeRespuesta(_ t: WireTurn) -> String? {
        var frases: [String] = []
        func decir(_ a: [WireReplyFile], _ uno: String, _ varios: String) {
            guard !a.isEmpty else { return }
            let nombres = a.map { Adjuntar.nombreArchivo($0.name, mime: $0.mime) }
            frases.append("\(a.count == 1 ? uno : varios): \(lista(nombres)).")
        }
        decir(t.files.filter { $0.error == nil }, "Archivo", "Archivos")
        decir(t.files.filter { $0.error == "attachment_pending" }, "Todavía no ha llegado", "Todavía no han llegado")
        decir(t.files.filter { $0.error != nil && $0.error != "attachment_pending" }, "No se puede ver", "No se pueden ver")
        if t.files_left_out > 0 { frases.append(archivosFuera(t.files_left_out)) }
        return frases.isEmpty ? nil : frases.joined(separator: " ")
    }

    /// A reply with more files than the chat shows: «at least», the agent stops counting.
    static func archivosFuera(_ n: UInt32) -> String {
        n == 1 ? "Hay al menos 1 archivo más que aquí no cabe. Pídeselo a Fogar en otro mensaje."
            : "Hay al menos \(n) archivos más que aquí no caben. Pídeselos a Fogar en otro mensaje."
    }

    private static func lista(_ n: [String]) -> String { n.formatted(.list(type: .and).locale(Locale(identifier: "es_ES"))) }

    /// Why a file was not saved, and what can be done.
    static func noGuardado(_ e: any Error) -> String {
        if (e as? CocoaError)?.code == .fileWriteOutOfSpace { return "No queda sitio en ese disco. Libera espacio o guárdalo en otro." }
        guard let f = e as? FalloPasarela else { return "No se puede escribir ahí. Prueba en otro sitio." }
        let (titulo, detalle) = FalloVisor(f).texto
        // That it could not be brought or opened is said already.
        return titulo.hasPrefix("No se ha podido") ? detalle : "\(titulo). \(detalle)"
    }

    /// What was not saved of «Guardar todos», together by reason; nil, everything was.
    static func noGuardados(_ fallos: [(por: String, quienes: [String])], de total: Int) -> String? {
        guard !fallos.isEmpty else { return nil }
        let si = total - fallos.reduce(0) { $0 + $1.quienes.count }
        let cabeza = switch si {
        case 0: "No se ha guardado ninguno."
        case 1: "Se ha guardado 1 de \(total)."
        default: "Se han guardado \(si) de \(total)."
        }
        return ([cabeza] + fallos.map { "\(lista($0.quienes.map(medio))): \($0.por)" }).joined(separator: " ")
    }

    /// Who wrote a message, for VoiceOver.
    static func autorMensaje(_ m: WireMessage) -> String {
        if m.mine { return "Tú" }
        return m.from_name.flatMap(nombreDispositivo) ?? "Alguien de casa"
    }

    static func eliminarChat(privado: Bool) -> String {
        "Se borran sus mensajes en Fogar y en OpenClaw, y no se puede recuperar."
            + (privado ? "" : " Es de la casa: deja de estar para todos.")
            + " Si Fogar está contestando, se para. Lo que ya haya apuntado en su memoria no se borra, y los archivos que enviaste pueden quedar guardados en OpenClaw."
    }

    /// A message with files that did not go, or may not have.
    static func falloAdjuntos(_ f: FalloPasarela, _ r: RechazoAdjuntos?) -> String {
        switch f {
        case .rechazado(_, "attachment_too_large"):
            switch (r?.limit, r?.max) {
            case ("count", let n?): "No se envió: como mucho van \(n) archivos por mensaje."
            case ("total_bytes", let n?): "No se envió: entre todos, el máximo son \(Adjuntar.peso(n))."
            case (_, let n?) where r?.limit != "image_side": "El máximo son \(Adjuntar.peso(n)). Quítalo para enviar"
            default: "Es demasiado grande. Quítalo para enviar"
            }
        case .rechazado(_, "unsupported_attachment"), .rechazado(_, "invalid_attachment"): "Fogar no puede leerlo. Quítalo para enviar"
        case .rechazado(_, "message_too_large"), .rechazado(413, _), .noVale: "No se envió: es demasiado para un solo mensaje. Envía los archivos por separado."
        case .rechazado(408, _): "No se envió: tardaba demasiado en subir. Prueba con menos archivos o con mejor conexión."
        case .rechazado(_, "too_many_transfers"), .rechazado(_, "transfers_busy"): "No se envió: ya se están subiendo otros archivos. Prueba dentro de un momento."
        case .rechazado(_, "conversation_deleting"), .rechazado(_, "command_not_permitted"), .rechazado(_, "guest_not_allowed"),
             .rechazado(_, "orchestrator_not_isolated"), .rechazado(_, "orchestrator_isolation_unknown"):
            if case .rechazado(_, let c?) = f { rechazoEnvio(c) ?? f.texto } else { f.texto }
        case let f where f.quizaHecho: "Puede que se enviara: Fogar no ha contestado. Mira si aparece en el chat antes de enviarlo otra vez."
        default: "No se envió. " + f.texto
        }
    }

    static func tituloEliminar(_ f: FalloPasarela, _ nombre: String) -> String {
        switch f {
        case .sinRespuesta, .rechazado(_, "conversation_delete_unconfirmed"): "Eliminando «\(nombre)»"
        case let f where f.quizaHecho: "No se sabe si se ha eliminado «\(nombre)»"
        default: "No se ha eliminado «\(nombre)»"
        }
    }

    static func falloEliminar(_ f: FalloPasarela) -> String {
        switch f {
        case .sinRespuesta, .rechazado(_, "conversation_delete_unconfirmed"):
            "Está tardando más de lo normal. Lo más probable es que Fogar siga con ello y el chat desaparezca solo. Si dentro de un rato sigue ahí, elimínalo otra vez."
        case .rechazado(_, "orchestrator_unavailable"): "OpenClaw no responde ahora. No se ha borrado nada: prueba más tarde."
        case .rechazado(_, "orchestrator_admin_required"): "A Fogar le falta permiso en OpenClaw para eliminar chats. No se ha borrado nada; lo arregla quien administra la casa."
        case .rechazado(_, "orchestrator_error"): "OpenClaw no ha aceptado eliminarlo. No se ha borrado nada."
        case .rechazado(_, "audit_unavailable"): "Fogar no ha podido apuntarlo en su registro. No se ha borrado nada: prueba otra vez."
        case let f where f.quizaHecho: "Se ha cortado la conexión. Si el chat sigue en la lista, elimínalo otra vez."
        default: f.texto
        }
    }

    /// The line under a message, when there is something to say.
    static func notaMensaje(_ m: WireMessage) -> String? {
        switch m.state {
        case .pending: return "Pendiente: va cuando Fogar termine."
        case .failed:
            switch m.error_code {
            case "missing_scope": return "No se envió: tu cuenta no puede escribir."
            case "agent_not_permitted", "agent_not_available": return agenteNoDisponible
            // Our deadline passed with no answer: the gateway may have it.
            case "unknown": return "Puede que se enviara: Fogar tardó en contestar. Mira si aparece antes de volver a escribirlo."
            default: return m.error_code.flatMap(rechazoEnvio) ?? "No se envió. Escríbelo otra vez cuando Fogar vuelva."
            }
        case .delivered, .past:
            guard !m.mine, let nombre = m.from_name.flatMap(nombreDispositivo) else { return nil }
            return "Enviado desde \(nombre)"
        }
    }

    /// A device name is the person's own text (they named the device): shown as it is, cut to
    /// 40 characters, never empty.
    static func nombreDispositivo(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(40))
    }
    /// What the open chat's header says beside its name: who sees it, its group, from which device
    /// it was started and with which agent. What is not known is not said.
    static func datosChat(_ c: WireSummary, aparato: String? = nil, agente: String? = nil) -> String {
        [c.private ? nil : "De toda la casa", c.group,
         aparato.flatMap(nombreDispositivo).map { "desde \($0)" }, agente.flatMap(nombreDispositivo).map { "con \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
    static let soloLectura = "Tu cuenta puede leer las conversaciones, pero no escribir. Pídeselo a quien administra Fogar."
}
