//! IPC v23: the view the core renders, sent through the wire codec as patches and rebuilt by
//! readers, through the changes that tend to break it: steps between tokens, a turn cancelled
//! with a step running, another conversation opened mid-turn, a message from another device,
//! the turn and text bounds, the account changing mid-turn, emoji and accents split across tokens.
//! Two connections at once, one of them slow (it gets only some of the views, like a watch that
//! skips versions). After every view each reader holds exactly what a whole view decodes to.
#![allow(clippy::unwrap_used)]

use fogar_core::conversation::Chat;
use fogar_host::ipc_wire::{ResponseDecoder, ResponseEncoder, decode_response, encode_response};
use fogar_ports::ipc::{ConversationView, IpcResponse};
use fogar_proto::events::decode_event;
use serde_json::{Value, json};

struct Reader {
    enc: ResponseEncoder,
    dec: ResponseDecoder,
    every: usize,
    seen: usize,
    bytes: usize,
}

impl Reader {
    fn new(every: usize) -> Self {
        Self {
            enc: ResponseEncoder::default(),
            dec: ResponseDecoder::default(),
            every,
            seen: 0,
            bytes: 0,
        }
    }

    fn push(&mut self, v: &ConversationView) {
        self.seen += 1;
        if !self.seen.is_multiple_of(self.every) {
            return;
        }
        let body = self
            .enc
            .encode(IpcResponse::Conversation(v.clone()))
            .unwrap();
        self.bytes += body.len();
        let IpcResponse::Conversation(rebuilt) = self.dec.decode(&body).unwrap() else {
            panic!("not a conversation")
        };
        let whole = encode_response(IpcResponse::Conversation(v.clone())).unwrap();
        let IpcResponse::Conversation(expected) = decode_response(&whole).unwrap() else {
            panic!("not a conversation")
        };
        assert_eq!(rebuilt, expected, "view {}", self.seen);
    }
}

struct Script {
    chat: Chat,
    view: ConversationView,
    readers: Vec<Reader>,
    whole_bytes: usize,
}

impl Script {
    fn new() -> Self {
        Self {
            chat: Chat::default(),
            view: ConversationView::default(),
            readers: vec![Reader::new(1), Reader::new(3)],
            whole_bytes: 0,
        }
    }

    /// Renders after a change and pushes it to every reader, like the engine's `store`.
    fn show(&mut self) {
        if self.chat.render(&mut self.view) {
            self.whole_bytes += encode_response(IpcResponse::Conversation(self.view.clone()))
                .unwrap()
                .len();
            for r in &mut self.readers {
                r.push(&self.view);
            }
        }
    }

    fn event(&mut self, v: Value) {
        let text = v.to_string();
        self.chat
            .on_event_sized(None, decode_event(&text), text.len(), 0);
        self.show();
    }

    fn start(&mut self, conv: &str, turn: &str) {
        self.event(
            json!({"type":"turn_start","turn_id":turn,"conversation":conv,
            "origin":"user","by":{"device_id":"d","name":"Cocina","self":true}}),
        );
    }

    fn token(&mut self, conv: &str, turn: &str, text: &str) {
        self.event(json!({"type":"token","turn_id":turn,"conversation":conv,"text":text}));
    }

    fn step(&mut self, conv: &str, turn: &str, n: u32, state: &str) {
        self.event(
            json!({"type":"turn_step","turn_id":turn,"conversation":conv,"step":n,
            "name":"exec","state":state,"detail":"ls -la ñ","input":"ls -la","output":null}),
        );
    }

    fn end(&mut self, conv: &str, turn: &str, reason: &str) {
        self.event(json!({"type":"turn_end","turn_id":turn,"conversation":conv,"reason":reason}));
    }

    /// Opens `id` with `pairs` exchanges of history, as the engine does with the gateway's answers.
    fn open(&mut self, id: &str, pairs: usize) {
        let list: Vec<_> = ["c-1", "c-2"]
            .iter()
            .map(|c| {
                serde_json::from_value(json!({"id":c,"agent":"main","created_at":"x","title":"T"}))
                    .unwrap()
            })
            .collect();
        self.chat.set_list(&list);
        self.chat.open(id);
        self.show();
        self.chat.on_state(
            id,
            serde_json::from_value(json!({"id":id,"agent":"main","created_at":"x","as_of":1}))
                .unwrap(),
        );
        self.show();
        let messages: Vec<_> = (0..pairs)
            .flat_map(|i| {
                [
                    json!({"id":format!("u{i}"),"role":"user","text":format!("pregunta {i} 🙂")}),
                    json!({"id":format!("a{i}"),"role":"assistant",
                        "text":"Respuesta con `código`, \"comillas\" y\nlíneas. ".repeat(8)}),
                ]
            })
            .collect();
        self.chat.on_history(
            id,
            serde_json::from_value(
                json!({"conversation_id":id,"messages":messages,"has_more":true}),
            )
            .unwrap(),
        );
        self.show();
    }
}

const SPLIT: [&str; 9] = [
    "Hola",
    " 👨",
    "\u{200D}👩",
    "\u{200D}👧",
    " cafe",
    "\u{301}",
    " 🇪",
    "🇸",
    " \"vale\"\n",
];

#[test]
fn readers_rebuild_the_core_view_exactly() {
    let mut s = Script::new();
    s.open("c-1", 10);

    // Steps between tokens; cancelled with a step still running.
    s.start("c-1", "t-1");
    for t in SPLIT {
        s.token("c-1", "t-1", t);
    }
    s.step("c-1", "t-1", 1, "running");
    s.token("c-1", "t-1", " después del paso");
    s.step("c-1", "t-1", 1, "done");
    s.step("c-1", "t-1", 2, "running");
    s.token("c-1", "t-1", " y más");
    s.end("c-1", "t-1", "cancelled");

    // Another conversation opened mid-turn, then back.
    s.start("c-1", "t-2");
    s.token("c-1", "t-2", "Empiezo");
    s.open("c-2", 3);
    s.token("c-1", "t-2", " (en la otra)");
    s.start("c-2", "t-9");
    for t in SPLIT {
        s.token("c-2", "t-9", t);
    }
    s.end("c-2", "t-9", "done");
    s.open("c-1", 10);
    s.token("c-1", "t-2", " sigo");
    s.event(json!({"type":"message","id":"m-7","conversation":"c-1","text":"desde el móvil",
        "state":"delivered","from":{"source":"device","device_id":"m","name":"Móvil","self":false}}));
    s.end("c-1", "t-2", "done");

    // The turn and text bounds: the oldest go while a long reply streams.
    for n in 0..24 {
        let turn = format!("b-{n}");
        s.start("c-1", &turn);
        for _ in 0..40 {
            s.token("c-1", &turn, "palabra, ");
        }
        s.end("c-1", &turn, "done");
    }

    // The account changes mid-turn: the core empties everything, then another person opens.
    s.start("c-1", "t-x");
    s.token("c-1", "t-x", "a medias");
    assert!(s.chat.clear());
    s.show();
    s.open("c-1", 2);
    s.start("c-1", "t-y");
    s.token("c-1", "t-y", "nuevo");

    let fast = &s.readers[0];
    assert!(fast.seen > 1000, "{} views", fast.seen);
    assert!(
        fast.bytes * 10 < s.whole_bytes,
        "patches {} B vs whole views {} B",
        fast.bytes,
        s.whole_bytes
    );
}
