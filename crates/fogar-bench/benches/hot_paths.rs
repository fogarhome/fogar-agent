//! PLACEHOLDER benchmark harness (std only; `cargo bench -p fogar-bench`). Measures per-call cost of
//! the per-frame hot paths so regressions show up early. NOT the energy gate: idle CPU, wakeups/s
//! and phys_footprint are measured on the M2 with the fogar-energy-budget protocol (S7).
#![allow(clippy::unwrap_used, clippy::disallowed_methods)]

use std::{hint::black_box, time::Instant};

fn bench(name: &str, iters: u32, mut f: impl FnMut()) {
    for _ in 0..iters / 10 {
        f();
    }
    let t = Instant::now();
    for _ in 0..iters {
        f();
    }
    let per = t.elapsed() / iters;
    println!("{name:<40} {per:>12?}/iter ({iters} iters)");
}

fn main() {
    let mut tts = Vec::new();
    fogar_proto::encode_tts_frame(1, &[123i16; 4800], &mut tts);
    bench("parse_tts_frame (200 ms frame)", 100_000, || {
        let f = fogar_proto::parse_tts_frame(black_box(&tts)).unwrap();
        black_box(f.samples().fold(0i32, |a, s| a.wrapping_add(i32::from(s))));
    });
    let samples = vec![0.25f32; 320];
    let mut out = Vec::with_capacity(320 * 4);
    bench("encode_upload_f32le (20 ms chunk)", 100_000, || {
        out.clear();
        fogar_proto::encode_upload_f32le(black_box(&samples), &mut out);
    });
    let token = r#"{"type":"token","turn_id":"t-1","text":"Vale, pongo la serie."}"#;
    bench("decode_server(token)", 100_000, || {
        black_box(fogar_proto::decode_server(black_box(token)).unwrap());
    });
    // One push of a long open conversation (what every token of a streamed reply sends).
    let view = long_conversation();
    bench("encode_response(Conversation ~45 KiB)", 2_000, || {
        let r = fogar_ports::ipc::IpcResponse::Conversation(black_box(view.clone()));
        black_box(fogar_host::ipc_wire::encode_response(r).unwrap());
    });
    bench("clone(ConversationView ~45 KiB)", 2_000, || {
        black_box(black_box(&view).clone());
    });
    // The core's side of one streamed token in a long open conversation: apply it, re-render.
    let (mut chat, mut tokens) = streaming_chat(2_200);
    let mut shown = fogar_ports::ipc::ConversationView::default();
    chat.render(&mut shown);
    assert!(
        shown.entries.len() >= 30,
        "the history and the running turn are shown"
    );
    bench("token+render(open conversation ~45 KiB)", 2_000, || {
        let (ev, bytes) = tokens.next().unwrap();
        chat.on_event_sized(None, ev, bytes, 0);
        black_box(chat.render(&mut shown));
    });
    let mut vad = fogar_core::vad::EnergyVad::new(fogar_core::vad::VadConfig::default());
    bench("EnergyVad::process (20 ms chunk)", 100_000, || {
        black_box(vad.process(black_box(&samples)));
    });
}

/// 20 exchanges, ~45 KiB of text: near the core's 48 KiB budget for the open conversation.
fn long_conversation() -> fogar_ports::ipc::ConversationView {
    use fogar_ports::ipc::{ConversationView, MessageView, TurnView, ViewEntry};
    let reply = "Una respuesta larga con `código`, \"comillas\" y\nvarias líneas. ".repeat(30);
    let mut v = ConversationView::default();
    v.id = Some("c-1".into());
    for i in 0..20 {
        let mut m = MessageView::default();
        m.id = format!("m-{i}");
        m.text = format!("pregunta {i}");
        m.mine = true;
        v.entries.push(ViewEntry::Message(m));
        let mut t = TurnView::default();
        t.turn_id = format!("t-{i}");
        t.reply = reply.clone();
        v.entries.push(ViewEntry::Turn(t));
    }
    v
}

/// `c-1` open with 20 long exchanges of history and a turn running, plus `n` token events of it.
fn streaming_chat(
    n: usize,
) -> (
    fogar_core::conversation::Chat,
    std::vec::IntoIter<(fogar_proto::events::Event, usize)>,
) {
    use fogar_proto::events::decode_event;
    use serde_json::json;
    let reply = "Una respuesta larga con `código`, \"comillas\" y\nvarias líneas. ".repeat(30);
    let messages: Vec<_> = (0..20)
        .flat_map(|i| {
            [
                json!({"role":"user","text":format!("pregunta {i}")}),
                json!({"role":"assistant","text":reply}),
            ]
        })
        .collect();
    let mut chat = fogar_core::conversation::Chat::default();
    chat.set_list(&[serde_json::from_value(
        json!({"id":"c-1","agent":"main","created_at":"x","title":"T"}),
    )
    .unwrap()]);
    chat.open("c-1");
    chat.on_state(
        "c-1",
        serde_json::from_value(json!({"id":"c-1","agent":"main","created_at":"x","as_of":1}))
            .unwrap(),
    );
    chat.on_history(
        "c-1",
        serde_json::from_value(
            json!({"conversation_id":"c-1","messages":messages,"has_more":false}),
        )
        .unwrap(),
    );
    let start = json!({"type":"turn_start","turn_id":"t-x","conversation":"c-1","origin":"user",
        "by":{"device_id":"d","name":"Cocina","self":false}})
    .to_string();
    chat.on_event_sized(None, decode_event(&start), start.len(), 0);
    let tokens: Vec<_> = (0..n)
        .map(|i| {
            let t = json!({"type":"token","turn_id":"t-x","conversation":"c-1",
                "text":format!("pal{i} ")})
            .to_string();
            (decode_event(&t), t.len())
        })
        .collect();
    (chat, tokens.into_iter())
}
