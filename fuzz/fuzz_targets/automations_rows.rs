#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| fogar_fuzz::automations_rows(data));
