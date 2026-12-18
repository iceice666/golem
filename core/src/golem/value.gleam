//// A JSON value that the core can read, keep and write back.
//// Payloads that the core does not look into (tool args, timer payloads,
//// plugin state) are kept as `Value`.

import gleam/dict
import gleam/dynamic/decode.{type Decoder}
import gleam/float
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/string

pub type Value {
  Null
  Bool(Bool)
  Int(Int)
  Float(Float)
  String(String)
  Array(List(Value))
  Object(List(#(String, Value)))
}

pub fn decoder() -> Decoder(Value) {
  decode.recursive(fn() {
    decode.one_of(decode.map(decode.int, Int), [
      decode.map(decode.float, Float),
      decode.map(decode.string, String),
      decode.map(decode.bool, Bool),
      decode.map(decode.list(decoder()), Array),
      decode.map(decode.dict(decode.string, decoder()), fn(d) {
        Object(
          dict.to_list(d) |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
        )
      }),
      decode.success(Null),
    ])
  })
}

pub fn to_json(value: Value) -> Json {
  case value {
    Null -> json.null()
    Bool(b) -> json.bool(b)
    Int(i) -> json.int(i)
    Float(f) -> json.float(f)
    String(s) -> json.string(s)
    Array(items) -> json.array(items, to_json)
    Object(fields) ->
      json.object(list.map(fields, fn(field) { #(field.0, to_json(field.1)) }))
  }
}

pub fn parse(text: String) -> Result(Value, json.DecodeError) {
  json.parse(text, decoder())
}

pub fn to_string(value: Value) -> String {
  value |> to_json |> json.to_string
}

/// The same value with object fields in key order, so two values that mean
/// the same JSON compare equal.
pub fn canonical(value: Value) -> Value {
  case value {
    Array(items) -> Array(list.map(items, canonical))
    Object(fields) ->
      fields
      |> list.map(fn(f) { #(f.0, canonical(f.1)) })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> Object
    Float(f) ->
      case int.to_float(float.truncate(f)) == f {
        True -> Int(float.truncate(f))
        False -> Float(f)
      }
    other -> other
  }
}

pub fn equal(a: Value, b: Value) -> Bool {
  canonical(a) == canonical(b)
}

pub fn field(value: Value, name: String) -> Result(Value, Nil) {
  case value {
    Object(fields) -> list.key_find(fields, name)
    _ -> Error(Nil)
  }
}
