//! The functions that the `plugin!` macro exports. See `schema/README.md`.

use crate::{Command, Event};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub fn alloc(len: u32) -> u32 {
    let mut buf = Vec::<u8>::with_capacity(len as usize);
    let ptr = buf.as_mut_ptr();
    core::mem::forget(buf);
    ptr as usize as u32
}

/// Each call runs in a new instance that the core throws away after the call,
/// so the input and output buffers are never freed.
fn input(ptr: u32, len: u32) -> &'static [u8] {
    if len == 0 {
        return &[];
    }
    unsafe { core::slice::from_raw_parts(ptr as usize as *const u8, len as usize) }
}

fn output(value: &Value) -> u64 {
    let bytes =
        serde_json::to_vec(value).unwrap_or_else(|_| br#"{"error":"output is not JSON"}"#.to_vec());
    let bytes = bytes.into_boxed_slice();
    let len = bytes.len() as u64;
    let ptr = Box::into_raw(bytes) as *mut u8 as usize as u64;
    (ptr << 32) | len
}

fn error(text: impl Into<String>) -> u64 {
    output(&json!({ "error": text.into() }))
}

fn parse<T: DeserializeOwned>(ptr: u32, len: u32) -> Result<T, String> {
    serde_json::from_slice(input(ptr, len)).map_err(|e| e.to_string())
}

fn to_value<T: Serialize>(value: &T) -> Result<Value, String> {
    serde_json::to_value(value).map_err(|e| e.to_string())
}

pub fn init<S: Default + Serialize>() -> u64 {
    match to_value(&S::default()) {
        Ok(state) => output(&json!({ "state": state })),
        Err(e) => error(format!("cannot write the first state: {e}")),
    }
}

#[derive(Deserialize)]
struct UpdateIn<S> {
    state: S,
    event: Event,
}

pub fn update<S: Serialize + DeserializeOwned>(
    ptr: u32,
    len: u32,
    f: fn(S, Event) -> (S, Vec<Command>),
) -> u64 {
    let input: UpdateIn<S> = match parse(ptr, len) {
        Ok(i) => i,
        Err(e) => return error(format!("cannot read the input: {e}")),
    };
    let (state, commands) = f(input.state, input.event);
    match (to_value(&state), to_value(&commands)) {
        (Ok(state), Ok(commands)) => output(&json!({ "state": state, "commands": commands })),
        (Err(e), _) | (_, Err(e)) => error(format!("cannot write the output: {e}")),
    }
}

#[derive(Deserialize)]
struct StateIn<S> {
    state: S,
}

/// Whether this version reads a state as its own: the core asks before it
/// loads a new version, and calls `migrate` if not.
pub fn reads<S: DeserializeOwned>(ptr: u32, len: u32) -> u64 {
    match parse::<StateIn<S>>(ptr, len) {
        Ok(_) => output(&json!({ "reads": true })),
        Err(e) => error(format!("cannot read the state: {e}")),
    }
}

pub fn view<S: DeserializeOwned>(ptr: u32, len: u32, f: fn(&S) -> String) -> u64 {
    match parse::<StateIn<S>>(ptr, len) {
        Ok(i) => output(&json!({ "html": f(&i.state) })),
        Err(e) => error(format!("cannot read the input: {e}")),
    }
}

pub fn migrate<S: Serialize>(ptr: u32, len: u32, f: fn(Value) -> Result<S, String>) -> u64 {
    let input: StateIn<Value> = match parse(ptr, len) {
        Ok(i) => i,
        Err(e) => return error(format!("cannot read the input: {e}")),
    };
    match f(input.state).and_then(|s| to_value(&s)) {
        Ok(state) => output(&json!({ "state": state })),
        Err(e) => error(e),
    }
}

#[derive(Deserialize)]
struct QueryIn<S> {
    state: S,
    name: String,
    args: Value,
}

pub fn query<S: DeserializeOwned>(
    ptr: u32,
    len: u32,
    f: fn(&S, &str, Value) -> Result<Value, String>,
) -> u64 {
    let input: QueryIn<S> = match parse(ptr, len) {
        Ok(i) => i,
        Err(e) => return error(format!("cannot read the input: {e}")),
    };
    match f(&input.state, &input.name, input.args) {
        Ok(result) => output(&json!({ "result": result })),
        Err(e) => error(e),
    }
}
