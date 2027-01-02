import Foundation
import Network
import Testing
@testable import FogarWire

/// The golden JSON pinned in `crates/fogar-host/src/ipc_wire.rs` (`golden_json`): what the Swift
/// app must parse and produce. If Rust changes it, IPC_VERSION bumps and these fail.
@Suite struct GoldenJSON {
    @Test func eventDecodes() throws {
        let json = #"{"type":"event","data":{"link":"ready","phase":"ready","gateway":{"address":"http://green-house:8004","name":"green-house","version":"1.29.0","client_name":"Mac de Sito","user":"Sito"},"sessions":3,"turns_completed":7,"boot_mode":"normal","peer_check":"same_signer","transcriber":"up","tts":"down","read_only":false,"account":null,"orchestrator":"unknown","outages":[]}}"#
        guard case .event(let s) = try WireCodec.decodeResponse(Data(json.utf8)) else {
            Issue.record("not an event"); return
        }
        #expect(!s.read_only)
        #expect(s.phase == .ready)
        #expect(s.gateway?.name == "green-house")
        #expect(s.gateway?.client_name == "Mac de Sito")
        #expect(s.gateway?.user == "Sito")
        #expect(s.sessions == 3 && s.turns_completed == 7)
        #expect(s.peer_check == .sameSigner)
    }

    /// IPC v5: the account answers.
    @Test func accountAnswersDecode() throws {
        guard case .loggedIn(let g) = try WireCodec.decodeResponse(
            Data(#"{"type":"logged_in","data":{"address":"http://green-house:8004","name":"green-house","version":"1.29.0","client_name":"Mac de Sito","user":"Sito"}}"#.utf8)) else {
            Issue.record("not logged_in"); return
        }
        #expect(g.name == "green-house" && g.user == "Sito")
        guard case .loginFailed(let f) = try WireCodec.decodeResponse(
            Data(#"{"type":"login_failed","data":{"reason":"needs_secure_address"}}"#.utf8)) else {
            Issue.record("not login_failed"); return
        }
        #expect(f.reason == .needsSecureAddress)
        guard case .loggedOut(let o) = try WireCodec.decodeResponse(
            Data(#"{"type":"logged_out","data":{"gateway_reached":false}}"#.utf8)) else {
            Issue.record("not logged_out"); return
        }
        #expect(!o.gateway_reached)
    }

    /// Pairing left the vocabulary in v5: an agent still sending it is not understood.
    @Test func pairingIsGone() {
        for json in [#"{"type":"pair_failed","data":{"reason":"invalid_code"}}"#, #"{"type":"unpaired"}"#] {
            #expect(throws: (any Error).self) { try WireCodec.decodeResponse(Data(json.utf8)) }
        }
    }

    @Test func datalessDecodes() throws {
        guard case .subscribed = try WireCodec.decodeResponse(Data(#"{"type":"subscribed"}"#.utf8)) else {
            Issue.record("not subscribed"); return
        }
    }

    @Test func notPairedStatusHasNullGateway() throws {
        let json = #"{"type":"status","data":{"link":"not_paired","phase":"not_paired","gateway":null,"sessions":0,"turns_completed":0,"boot_mode":"safe","peer_check":"uid_only","transcriber":"unknown","tts":"unknown","read_only":true,"account":null,"orchestrator":"unknown","outages":[]}}"#
        guard case .status(let s) = try WireCodec.decodeResponse(Data(json.utf8)) else {
            Issue.record("not a status"); return
        }
        #expect(s.gateway == nil && s.peer_check == .uidOnly && s.boot_mode == "safe")
    }

    /// IPC v6: the conversation view (messages and turns as entries) and the answers.
    @Test func conversationDecodes() throws {
        let json = #"{"type":"conversation","data":{"id":"0b9d","activity":"recording","live":"pon la","draft":"borrador","entries":[{"type":"message","data":{"id":"r-1","text":"¿qué tiempo hace?","mine":false,"from_name":"Cocina","state":"pending","error_code":null,"history_id":null,"attachments":[{"index":1,"name":"foto.jpg","mime":"image/jpeg","size":1200,"width":4,"height":null}]}},{"type":"turn","data":{"turn_id":"t-3","source":"mine","by_name":"Cocina","by_self":false,"reply":"Soleado.","progress":"tool","tool":"ha_call_service","outcome":null,"error_code":null,"history_id":null,"steps":[{"step":1,"name":"exec","state":"failed","ms":2310,"detail":"ls -la","at":3,"io":true},{"step":0,"name":null,"state":"running","ms":null,"detail":null,"at":0,"io":false}],"files":[{"message_id":"a-7","index":0,"name":"informe.pdf","mime":"application/pdf","size":193,"width":null,"height":null,"error":null},{"message_id":null,"index":null,"name":"plano.png","mime":"","size":0,"width":null,"height":null,"error":"attachment_pending"}],"files_left_out":2}},{"type":"turn","data":{"turn_id":"t-4","source":"push","by_name":null,"by_self":false,"reply":"Recuerda la cita.","progress":null,"tool":null,"outcome":"error","error_code":"TURN_ERROR","history_id":null,"steps":[],"files":[],"files_left_out":0}},{"type":"message","data":{"id":"","text":"otra","mine":true,"from_name":null,"state":"failed","error_code":"missing_scope","history_id":null,"attachments":[]}}],"state":"loading","mic":"granted","transcriber":"degraded","notice":{"type":"silence_cut"},"read_only":true,"agents":["main","cocina"],"default_agent":"main","notify_device":true,"has_older":true,"older_from":"h-9"}}"#
        guard case .conversation(let c) = try WireCodec.decodeResponse(Data(json.utf8)) else {
            Issue.record("not a conversation"); return
        }
        #expect(c.id == "0b9d" && c.activity == .recording && c.live == "pon la" && c.draft == "borrador")
        #expect(c.agents == ["main", "cocina"] && c.default_agent == "main" && c.notify_device == true && c.has_older)
        #expect(c.older_from == "h-9" && c.state == .loading)
        #expect(c.entries.count == 4 && c.read_only && c.mic == .granted && c.notice == .silenceCut)
        guard case .message(let m) = c.entries[0], case .turn(let t) = c.entries[1], case .turn(let p) = c.entries[2],
              case .message(let f) = c.entries[3] else {
            Issue.record("entries"); return
        }
        #expect(m.state == .pending && m.from_name == "Cocina" && !m.mine)
        #expect(m.attachments == [WireAttachment(index: 1, name: "foto.jpg", mime: "image/jpeg", size: 1200, width: 4, height: nil)])
        #expect(!"\(m.attachments)".contains("foto"), "a file's name is a person's words")
        #expect(t.tool == "ha_call_service" && t.progress == .tool && t.by_name == "Cocina")
        // v13: the steps, headers only.
        #expect(t.steps.count == 2 && t.steps[0].state == .failed && t.steps[0].at == 3 && t.steps[0].io)
        #expect(t.steps[0].detail == "ls -la" && t.steps[1].name == nil && p.steps.isEmpty)
        // v28: the files of the reply.
        #expect(t.files.count == 2 && t.files_left_out == 2 && p.files.isEmpty && p.files_left_out == 0)
        #expect(t.files[0].message_id == "a-7" && t.files[0].index == 0 && t.files[0].error == nil)
        #expect(t.files[1].message_id == nil && t.files[1].index == nil && t.files[1].error == "attachment_pending")
        #expect(!"\(t.files)".contains("informe"), "a file's name may say what the person asked for")
        guard case .stepIo(let io) = try WireCodec.decodeResponse(Data(#"{"type":"step_io","data":{"turn":"t-3","step":1,"found":true,"detail":"ls -la","input":"ls -la\n\tcd /","output":null,"cut":true}}"#.utf8)) else {
            Issue.record("not step_io"); return
        }
        #expect(io.found && io.turn == "t-3" && io.input == "ls -la\n\tcd /" && io.output == nil && io.cut)
        #expect(p.source == .push && p.outcome == .error)
        #expect(f.state == .failed && f.error_code == "missing_scope" && f.mine)
        guard case .conversations(let l) = try WireCodec.decodeResponse(Data(#"{"type":"conversations","data":{"conversations":[{"id":"0b9d","title":"La serie","private":false,"last_turn_at":"2026-11-27T10:00:00Z","running":true,"group":"Casa / 2026","deleting":true},{"id":"c-2","title":null,"private":true,"last_turn_at":null,"running":false,"group":null,"deleting":false}],"state":"failed"}}"#.utf8)) else {
            Issue.record("not conversations"); return
        }
        #expect(l.conversations.count == 2 && l.conversations[0].running && l.conversations[1].private && l.state == .failed)
        #expect(l.conversations[0].deleting && !l.conversations[1].deleting)
        #expect(l.conversations[0].group == "Casa / 2026" && l.conversations[1].group == nil)
        for (json, ok) in [(#"{"type":"list_subscribed"}"#, WireResponse.listSubscribed),
                           (#"{"type":"conversation_opened"}"#, .conversationOpened),
                           (#"{"type":"text_refused","data":{"reason":"missing_scope"}}"#,
                            .textRefused(WireTextRefused(reason: .missingScope)))] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
        }
        // v6: the turn confirmation left the vocabulary.
        #expect(throws: (any Error).self) { try WireCodec.decodeResponse(Data(#"{"type":"turn_visible_noted"}"#.utf8)) }
        guard case .captureRefused(let r) = try WireCodec.decodeResponse(
            Data(#"{"type":"capture_refused","data":{"reason":"permission_not_determined"}}"#.utf8)) else {
            Issue.record("not capture_refused"); return
        }
        #expect(r.reason == .permissionNotDetermined)
        guard case .micPermission(let m) = try WireCodec.decodeResponse(
            Data(#"{"type":"mic_permission","data":{"state":"not_determined"}}"#.utf8)) else {
            Issue.record("not mic_permission"); return
        }
        #expect(m.state == .notDetermined)
    }

    /// IPC v15: the group catalogue and the answers to a group change (the Rust golden JSON).
    @Test func v15GroupsDecode() throws {
        for (json, ok) in [
            (#"{"type":"conversation_groups","data":{"groups":["Casa","Trabajo \"2026\""]}}"#,
             WireResponse.conversationGroups(WireConversationGroups(groups: ["Casa", "Trabajo \"2026\""]))),
            (#"{"type":"conversation_groups","data":{"groups":[]}}"#, .conversationGroups(WireConversationGroups(groups: []))),
            (#"{"type":"conversation_groups","data":{"groups":null}}"#, .conversationGroups(WireConversationGroups(groups: nil))),
            (#"{"type":"group_done"}"#, .groupDone),
            (#"{"type":"group_refused","data":{"reason":"not_found"}}"#, .groupRefused(WireGroupRefused(reason: .notFound))),
            (#"{"type":"group_refused","data":{"reason":"too_many"}}"#, .groupRefused(WireGroupRefused(reason: .tooMany))),
            (#"{"type":"group_refused","data":{"reason":"not_ready"}}"#, .groupRefused(WireGroupRefused(reason: .notReady))),
            // v17
            (#"{"type":"github_state","data":{"state":null}}"#, .githubState(WireGithubStateIs(state: nil))),
            (#"{"type":"github_state","data":{"state":"open"}}"#, .githubState(WireGithubStateIs(state: .open))),
            (#"{"type":"github_state","data":{"state":"draft"}}"#, .githubState(WireGithubStateIs(state: .draft))),
            (#"{"type":"github_state","data":{"state":"merged"}}"#, .githubState(WireGithubStateIs(state: .merged))),
            (#"{"type":"github_state","data":{"state":"closed"}}"#, .githubState(WireGithubStateIs(state: .closed))),
        ] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
        }
    }

    /// IPC v20: timers, reminders and their alerts (the Rust golden JSON).
    @Test func v20AlertsDecode() throws {
        for (json, ok) in [
            (#"{"type":"alerts_subscribed"}"#, WireResponse.alertsSubscribed),
            (#"{"type":"alerts","data":{"alerts":null}}"#, .alerts(WireAlerts(alerts: nil))),
            (#"{"type":"alerts","data":{"alerts":[{"id":"a-1","kind":"timer","text":"la \"pasta\"","due_ms":1798221600000,"late":true,"ring":true,"ring_until_ms":1798222200000,"home":false,"conversation":"0b9d","voice":"playing","outcome":null,"sticky":false}]}}"#,
             .alerts(WireAlerts(alerts: [WireAlert(id: "a-1", kind: .timer, text: "la \"pasta\"", due_ms: 1_798_221_600_000, late: true,
                                                   ring: true, ring_until_ms: 1_798_222_200_000, home: false, conversation: "0b9d", voice: .playing,
                                                   outcome: nil, sticky: false)]))),
            (#"{"type":"alerts","data":{"alerts":[{"id":"","kind":"order","text":null,"due_ms":0,"late":false,"ring":false,"ring_until_ms":null,"home":false,"conversation":null,"voice":null,"outcome":"waiting","sticky":false}]}}"#,
             .alerts(WireAlerts(alerts: [WireAlert(id: "", kind: .order, text: nil, due_ms: 0, late: false, ring: false, ring_until_ms: nil,
                                                   home: false, conversation: nil, voice: nil, outcome: .waiting, sticky: false)]))),
            (#"{"type":"automations","data":{"automations":null}}"#, .automations(WireAutomations(automations: nil))),
            (#"{"type":"automations","data":{"automations":[{"id":"a-2","kind":"reminder","text":"Sacar la basura","next_ms":1798221600000,"duration_s":null,"days":["mon","sun"],"home":true}]}}"#,
             .automations(WireAutomations(automations: [WireAutomation(id: "a-2", kind: .reminder, text: "Sacar la basura", next_ms: 1_798_221_600_000,
                                                                       duration_s: nil, days: [.mon, .sun], home: true)]))),
            (#"{"type":"alert_done"}"#, .alertDone),
            (#"{"type":"action_refused","data":{"reason":"limit_reached"}}"#, .actionRefused(WireActionRefused(reason: .limitReached))),
            (#"{"type":"action_refused","data":{"reason":"not_waiting"}}"#, .actionRefused(WireActionRefused(reason: .notWaiting))),
        ] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
            #expect(!"\(ok)".contains("pasta") && !"\(ok)".contains("basura"))
        }
    }

    /// IPC v7: the answers to writing for real (the Rust golden JSON).
    @Test func v7AnswersDecode() throws {
        for (json, ok) in [(#"{"type":"withdrawn"}"#, WireResponse.withdrawn),
                           (#"{"type":"notify_device_set"}"#, .notifyDeviceSet),
                           (#"{"type":"action_refused","data":{"reason":"agent_not_allowed"}}"#,
                            .actionRefused(WireActionRefused(reason: .agentNotAllowed))),
                           (#"{"type":"action_refused","data":{"reason":"no_history_id"}}"#,
                            .actionRefused(WireActionRefused(reason: .noHistoryId)))] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
        }
        let json = #"{"type":"older_page","data":{"conversation":"0b9d","entries":[{"type":"message","data":{"id":"","text":"¿y ayer?","mine":true,"from_name":null,"state":"past","error_code":null,"history_id":"h-7","attachments":[]}},{"type":"turn","data":{"turn_id":"","source":"mine","by_name":null,"by_self":false,"reply":"Llovió.","progress":null,"tool":null,"outcome":"done","error_code":null,"history_id":"h-8","steps":[],"files":[],"files_left_out":0}}],"has_more":true,"next":"h-7"}}"#
        guard case .olderPage(let p) = try WireCodec.decodeResponse(Data(json.utf8)) else {
            Issue.record("not older_page"); return
        }
        #expect(p.conversation == "0b9d" && p.entries.count == 2 && p.has_more && p.next == "h-7")
        guard case .turn(let t) = p.entries[1] else { Issue.record("not a turn"); return }
        #expect(t.history_id == "h-8")
        // A v6 view (no v7 fields) still decodes in the tolerant path: unknown.
        let v6 = #"{"id":null,"activity":"idle","live":"","draft":null,"entries":[],"mic":"granted","transcriber":"up","notice":null,"read_only":false}"#
        let c = try JSONDecoder().decode(ConversacionTolerante.self, from: Data(v6.utf8)).wire
        #expect(c.agents.isEmpty && c.default_agent == nil && c.notify_device == nil && !c.has_older && c.state == .ready)
    }

    /// v19: why words are missing; a notice this app does not know never costs the connection.
    @Test func theNoticeOfLostWordsDecodes() throws {
        for (json, ok) in [
            (#"{"type":"incomplete","data":{"reason":"no_final","has_text":true}}"#,
             WireNotice.incomplete(WireIncomplete(reason: .noFinal, has_text: true))),
            (#"{"type":"safety_cut"}"#, .safetyCut),
            (#"{"type":"from_the_future","data":{"a":1}}"#, nil),
        ] {
            let v = #"{"id":null,"activity":"idle","live":"","draft":null,"entries":[],"mic":"granted","transcriber":"up","notice":\#(json),"read_only":false}"#
            #expect(try JSONDecoder().decode(ConversacionTolerante.self, from: Data(v.utf8)).wire.notice == ok)
        }
    }

    /// IPC v10: the approvals (the Rust golden JSON).
    @Test func v10ApprovalsDecode() throws {
        let json = #"{"type":"approvals","data":{"items":[{"id":"9f2c","conversation":"c-1","kind":"exec","title":"Ejecutar un comando","summary":"ls -la \"/tmp\"","risk":"high","expires_at":"2026-12-15T18:02:00+00:00","resolved":null,"cut":false},{"id":"41ab","conversation":"c-7","kind":"plugin","title":"Enviar el correo","summary":"","risk":"normal","expires_at":null,"resolved":{"decision":"approved","by":"Sito"},"cut":false}],"can_approve_high":true}}"#
        let want = WireApprovals(items: [
            WireApproval(id: "9f2c", conversation: "c-1", kind: .exec, title: "Ejecutar un comando",
                         summary: "ls -la \"/tmp\"", risk: .high,
                         expires_at: "2026-12-15T18:02:00+00:00", resolved: nil, cut: false),
            WireApproval(id: "41ab", conversation: "c-7", kind: .plugin, title: "Enviar el correo",
                         summary: "", risk: .normal, expires_at: nil,
                         resolved: WireApprovalResolution(decision: .approved, by: "Sito"), cut: false),
        ], can_approve_high: true)
        #expect(try WireCodec.decodeResponse(Data(json.utf8)) == .approvals(want))
        for (json, ok) in [
            (#"{"type":"approvals_subscribed"}"#, WireResponse.approvalsSubscribed),
            (#"{"type":"approvals","data":{"items":[],"can_approve_high":null}}"#,
             .approvals(WireApprovals(items: [], can_approve_high: nil))),
            (#"{"type":"approval_answered","data":{"outcome":"already_resolved"}}"#,
             .approvalAnswered(WireApprovalAnswered(outcome: .alreadyResolved))),
            (#"{"type":"approval_answered","data":{"outcome":"not_ready"}}"#,
             .approvalAnswered(WireApprovalAnswered(outcome: .notReady))),
        ] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
        }
        for (raw, outcome) in [("done", WireApprovalOutcome.done), ("gone", .gone),
                               ("forbidden", .forbidden), ("retry", .retry)] {
            let json = #"{"type":"approval_answered","data":{"outcome":"\#(raw)"}}"#
            #expect(try WireCodec.decodeResponse(Data(json.utf8))
                    == .approvalAnswered(WireApprovalAnswered(outcome: outcome)))
        }
        for (raw, d) in [("denied", WireApprovalDecision.denied), ("expired", .expired),
                         ("resolved", .resolved)] {
            #expect(WireApprovalDecision(rawValue: raw) == d)
        }
        #expect(WireApprovalKind(rawValue: "other") == .other)
    }

    /// v11 (S10): the agent's dictation pushes, as the Rust golden JSON.
    @Test func dictationPushesDecode() throws {
        for (json, ok) in [
            (#"{"type":"capture_mode_set"}"#, WireResponse.captureModeSet),
            (#"{"type":"capture_level","data":{"level":200}}"#, .captureLevel(WireCaptureLevel(level: 200))),
            (#"{"type":"dictated","data":{"text":"hola \"Fogar\"","partial":true,"incomplete":null}}"#,
             .dictated(WireDictated(text: "hola \"Fogar\"", partial: true, incomplete: nil))),
            (#"{"type":"dictated","data":{"text":"hola","partial":true,"incomplete":"no_final"}}"#,
             .dictated(WireDictated(text: "hola", partial: true, incomplete: .noFinal))),
        ] {
            #expect(try WireCodec.decodeResponse(Data(json.utf8)) == ok)
        }
        let d = WireDictated(text: "secreto", partial: false, incomplete: nil)
        #expect(!"\(d)".contains("secreto") && !String(reflecting: d).contains("secreto"))
    }

    /// Requests are compared as JSON objects: JSONEncoder's key order is not stable.
    @Test(arguments: [
        // Fixed test credentials only: a failing expectation prints both sides.
        (WireRequest.login(WireLogin(address: "https://casa.ts.net", username: "sito", password: "p\"w", new_password: nil)),
         #"{"type":"login","data":{"address":"https://casa.ts.net","username":"sito","password":"p\"w"}}"#),
        (.logout, #"{"type":"logout"}"#),
        (.hello(WireHello(version: 2)), #"{"type":"hello","data":{"version":2}}"#),
        (.subscribe, #"{"type":"subscribe"}"#),
        (.discover, #"{"type":"discover"}"#),
        (.subscribeConversation, #"{"type":"subscribe_conversation"}"#),
        (.sendText(WireSendText(text: "hola \"Fogar\"\n", interrupt: false)),
         #"{"type":"send_text","data":{"text":"hola \"Fogar\"\n","interrupt":false}}"#),
        // `nil` is left out (Rust reads it as false).
        (.sendText(WireSendText(text: "x", interrupt: nil)), #"{"type":"send_text","data":{"text":"x"}}"#),
        (.captureStart(WireCaptureStart(gesture: .hold, mode: .hold, then: .review)),
         #"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"hold"},"then":"review"}}"#),
        (.captureEnd(WireCaptureEnd(then: .review)), #"{"type":"capture_end","data":{"then":"review"}}"#),
        (.cancelTurn, #"{"type":"cancel_turn"}"#),
        (.requestMicPermission, #"{"type":"request_mic_permission"}"#),
        (.listConversations, #"{"type":"list_conversations"}"#),
        (.openConversation(WireOpen(id: "0b9d")), #"{"type":"open_conversation","data":{"id":"0b9d"}}"#),
        // Swift leaves a nil agent out (`{}`); Rust writes `null`: both decode as the default.
        (.newConversation(WireNewConversation(agent: nil)), #"{"type":"new_conversation","data":{}}"#),
        // v7, as the Rust golden JSON.
        (.sendText(WireSendText(text: "ya", interrupt: true)), #"{"type":"send_text","data":{"text":"ya","interrupt":true}}"#),
        (.newConversation(WireNewConversation(agent: "cocina")), #"{"type":"new_conversation","data":{"agent":"cocina"}}"#),
        (.withdraw(WireWithdraw(message_id: "run-7")), #"{"type":"withdraw","data":{"message_id":"run-7"}}"#),
        (.loadOlder(WireLoadOlder(before: "h-7")), #"{"type":"load_older","data":{"before":"h-7"}}"#),
        // Swift leaves a nil `before` out (`{}`): Rust reads it as the view's start.
        (.loadOlder(WireLoadOlder(before: nil)), #"{"type":"load_older","data":{}}"#),
        (.setNotifyDevice(WireSetNotifyDevice(on: true)), #"{"type":"set_notify_device","data":{"on":true}}"#),
        // v10, as the Rust golden JSON.
        (.watchApprovals, #"{"type":"watch_approvals"}"#),
        (.answerApproval(WireAnswerApproval(id: "9f2c", approve: true)),
         #"{"type":"answer_approval","data":{"id":"9f2c","approve":true}}"#),
        (.answerApproval(WireAnswerApproval(id: "41ab", approve: false)),
         #"{"type":"answer_approval","data":{"id":"41ab","approve":false}}"#),
        // v11, as the Rust golden JSON.
        (.captureStart(WireCaptureStart(gesture: .hold, mode: .auto(WireAutoMode(silence_ms: 1500)), then: .deliver)),
         #"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"auto","data":{"silence_ms":1500}},"then":"deliver"}}"#),
        (.captureStart(WireCaptureStart(gesture: .hold, mode: .handsFree, then: .send)),
         #"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"hands_free"},"then":"send"}}"#),
        (.captureEnd(WireCaptureEnd(then: .deliver)), #"{"type":"capture_end","data":{"then":"deliver"}}"#),
        (.setCaptureMode(WireSetCaptureMode(mode: .handsFree)),
         #"{"type":"set_capture_mode","data":{"mode":{"type":"hands_free"}}}"#),
        (.setCaptureMode(WireSetCaptureMode(mode: .auto(WireAutoMode(silence_ms: 1000)))),
         #"{"type":"set_capture_mode","data":{"mode":{"type":"auto","data":{"silence_ms":1000}}}}"#),
        // v15, as the Rust golden JSON (Swift leaves a nil group out; Rust reads it as `null`).
        (.createGroup(WireGroupName(name: "Casa")), #"{"type":"create_group","data":{"name":"Casa"}}"#),
        (.moveToGroup(WireMoveToGroup(id: "0b9d", group: "Casa")),
         #"{"type":"move_to_group","data":{"id":"0b9d","group":"Casa"}}"#),
        (.moveToGroup(WireMoveToGroup(id: "0b9d", group: nil)), #"{"type":"move_to_group","data":{"id":"0b9d"}}"#),
        (.renameGroup(WireRenameGroup(name: "Casa", to: "Hogar")),
         #"{"type":"rename_group","data":{"name":"Casa","to":"Hogar"}}"#),
        (.deleteGroup(WireGroupName(name: "Hogar")), #"{"type":"delete_group","data":{"name":"Hogar"}}"#),
        // v17
        (.askGithubState(WireGithubLink(owner: "fogarhome", repo: "fogar-agent", pull: true, number: 116)),
         #"{"type":"ask_github_state","data":{"owner":"fogarhome","repo":"fogar-agent","pull":true,"number":116}}"#),
        // v20
        (.watchAlerts, #"{"type":"watch_alerts"}"#),
        (.alertShown(WireAlertId(id: "a-1")), #"{"type":"alert_shown","data":{"id":"a-1"}}"#),
        (.listenAlert(WireAlertId(id: "a-1")), #"{"type":"listen_alert","data":{"id":"a-1"}}"#),
        (.alertSeen(WireAlertId(id: "a-1")), #"{"type":"alert_seen","data":{"id":"a-1"}}"#),
        (.snoozeAlert(WireAlertId(id: "a-1")), #"{"type":"snooze_alert","data":{"id":"a-1"}}"#),
        (.cancelAutomation(WireAlertId(id: "a-1")), #"{"type":"cancel_automation","data":{"id":"a-1"}}"#),
        (.continueOrder(WireAlertId(id: "a-1")), #"{"type":"continue_order","data":{"id":"a-1"}}"#),
    ])
    func requestsMatchRust(request: WireRequest, golden: String) throws {
        let ours = try JSONSerialization.jsonObject(with: WireCodec.encode(request)) as? NSDictionary
        let theirs = try JSONSerialization.jsonObject(with: Data(golden.utf8)) as? NSDictionary
        #expect(ours == theirs)
    }

    @Test func loginNeverPrintsThePassword() {
        let req = WireRequest.login(WireLogin(address: "https://casa.ts.net", username: "sito", password: "hunter2", new_password: "hunter2-nueva"))
        for s in [String(describing: req), String(reflecting: req), "\(req)"] {
            #expect(!s.contains("hunter2"), "\(s)")
            #expect(s.contains("<redacted>"), "\(s)")
        }
    }

    @Test func unknownResponseTypeIsAnError() {
        #expect(throws: (any Error).self) {
            try WireCodec.decodeResponse(Data(#"{"type":"exec","data":{}}"#.utf8))
        }
    }
}

@Suite struct Framing {
    @Test func roundTripAndPartialFrames() throws {
        let f = try frame(Data("{}".utf8))
        #expect(Array(f) == [0, 0, 0, 2, UInt8(ascii: "{"), UInt8(ascii: "}")])
        var b = FrameBuffer()
        b.append(f.prefix(3))
        #expect(try b.next() == nil)
        b.append(f.dropFirst(3) + f)
        #expect(try b.next() == Data("{}".utf8))
        #expect(try b.next() == Data("{}".utf8))
        #expect(try b.next() == nil)
    }

    @Test func limits() throws {
        #expect(throws: FrameError.tooLarge(maxFrameBytes + 1)) { try frame(Data(count: maxFrameBytes + 1)) }
        var b = FrameBuffer()
        b.append(Data([0, 1, 0, 1])) // 65537
        #expect(throws: FrameError.tooLarge(maxFrameBytes + 1)) { try b.next() }
        #expect(try frame(Data(count: maxFrameBytes)).count == maxFrameBytes + 4)
    }
}

/// End to end over a real Unix socket against an in-test listener: framing + connection.
@Suite struct OverASocket {
    /// sun_path holds 104 bytes: a longer path must fail cleanly (Network.framework would trap).
    @Test func overlongSocketPathIsUnavailableNotACrash() async {
        let path = "/tmp/" + String(repeating: "a", count: 120) + ".sock"
        await #expect(throws: LinkError.unavailable) {
            _ = try await FramedConnection.connect(path: path)
        }
    }

    @Test func connectToNothingIsUnavailable() async {
        let path = NSTemporaryDirectory() + "fogar-none-\(UUID().uuidString.prefix(8)).sock"
        await #expect(throws: LinkError.unavailable) {
            _ = try await FramedConnection.connect(path: path)
        }
    }
}

/// A private directory (0700) for a test socket, removed by the caller.
private func directorioPrivado(_ modo: mode_t = 0o700) throws -> String {
    let dir = NSTemporaryDirectory() + "fogar-w-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
    _ = chmod(dir, modo)
    return dir
}

/// Binds a Unix socket at `path` (no listen: enough for the path checks).
private func socketEn(_ path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        for (i, b) in bytes.enumerated() where i < dst.count - 1 { dst[i] = b }
    }
    _ = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    return fd
}

/// The app only talks to a socket of ours in a private directory of ours (ADR-0002 mirrored).
@Suite struct RutaDelSocket {
    @Test func socketPropioEnDirectorioPrivado() throws {
        let dir = try directorioPrivado()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let fd = socketEn(dir + "/a.sock")
        defer { _ = close(fd) }
        #expect(PeerCheck.rutaPropia(dir + "/a.sock"))
    }

    @Test func directorioAbiertoNo() throws {
        let dir = try directorioPrivado(0o755)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let fd = socketEn(dir + "/a.sock")
        defer { _ = close(fd) }
        #expect(!PeerCheck.rutaPropia(dir + "/a.sock"))
    }

    @Test func directorioEnlazadoNo() throws {
        let dir = try directorioPrivado()
        let enlace = dir + "-enlace"
        defer { try? FileManager.default.removeItem(atPath: dir); _ = unlink(enlace) }
        let fd = socketEn(dir + "/a.sock")
        defer { _ = close(fd) }
        #expect(symlink(dir, enlace) == 0)
        #expect(!PeerCheck.rutaPropia(enlace + "/a.sock"))
    }

    @Test func unFicheroQueNoEsSocketNo() throws {
        let dir = try directorioPrivado()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(FileManager.default.createFile(atPath: dir + "/a.sock", contents: Data("x".utf8)))
        #expect(!PeerCheck.rutaPropia(dir + "/a.sock"))
        // A socket of another user cannot be made in a test without root: follow-up.
    }
}

/// The app's own socket transport (`Enchufe`): frames split across reads and joined in one.
@Suite(.serialized) struct TramasPorElEnchufe {
    @Test func trozosYJuntas() async throws {
        let dir = try directorioPrivado()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/a.sock"
        let uno = try frame(Data(#"{"type":"subscribed"}"#.utf8))
        let dos = try frame(Data(#"{"type":"reconnecting"}"#.utf8))
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .unix(path: path)
        let l = try NWListener(using: params)
        defer { l.cancel() }
        l.newConnectionHandler = { conn in
            conn.start(queue: .global())
            // The first frame in two writes, 100 ms apart; then two frames in one write.
            conn.send(content: uno.prefix(3), completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                    conn.send(content: uno.dropFirst(3) + dos + dos, completion: .contentProcessed { _ in })
                }
            })
        }
        l.start(queue: .global())
        try await Task.sleep(for: .milliseconds(200))
        let c = try await FramedConnection.connect(path: path, verificacion: .rutaYUsuario)
        defer { c.cancel() }
        #expect(try WireCodec.decodeResponse(await c.receive()) == .subscribed)
        #expect(try WireCodec.decodeResponse(await c.receive()) == .reconnecting)
        #expect(try WireCodec.decodeResponse(await c.receive()) == .reconnecting)
    }
}
