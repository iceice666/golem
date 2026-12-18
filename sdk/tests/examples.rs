//! Every file in schema/examples must read and write back as the same JSON value.

use golem_sdk::{Command, Event};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;
use std::fs;
use std::path::Path;

fn round_trip<T: Serialize + DeserializeOwned>(dir: &str) -> usize {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../schema/examples")
        .join(dir);
    let mut count = 0;
    for entry in fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        let text = fs::read_to_string(&path).unwrap();
        let original: Value = serde_json::from_str(&text).unwrap();
        let parsed: T =
            serde_json::from_str(&text).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        let written = serde_json::to_value(&parsed).unwrap();
        assert_eq!(original, written, "{}", path.display());
        count += 1;
    }
    count
}

#[test]
fn events() {
    assert!(round_trip::<Event>("event") >= 7);
}

#[test]
fn commands() {
    assert!(round_trip::<Command>("command") >= 9);
}
