#![no_main]

libfuzzer_sys::fuzz_target!(|data: &[u8]| fogar_fuzz::vocabulary_rows(data));
