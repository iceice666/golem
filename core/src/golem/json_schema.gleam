//// The core checks that a reply matches the `output` schema of an `Infer` or
//// `RunAgent` itself, so the check does not depend on the backend.
////
//// Only this part of JSON Schema is checked: `type` (a name or a list of
//// names), `properties`, `required`, `additionalProperties: false`, `items`
//// and `enum`. Other keywords are ignored.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import golem/value.{type Value}

pub fn check(schema: Value, data: Value) -> Result(Nil, String) {
  at(schema, data, "$")
}

fn at(schema: Value, data: Value, path: String) -> Result(Nil, String) {
  use _ <- result.try(check_type(schema, data, path))
  use _ <- result.try(check_enum(schema, data, path))
  case data {
    value.Object(fields) -> check_object(schema, fields, path)
    value.Array(items) ->
      case value.field(schema, "items") {
        Ok(item_schema) ->
          list.index_fold(items, Ok(Nil), fn(acc, item, i) {
            use _ <- result.try(acc)
            at(item_schema, item, path <> "[" <> int.to_string(i) <> "]")
          })
        Error(Nil) -> Ok(Nil)
      }
    _ -> Ok(Nil)
  }
}

fn type_name(data: Value) -> List(String) {
  case data {
    value.Null -> ["null"]
    value.Bool(_) -> ["boolean"]
    value.Int(_) -> ["integer", "number"]
    value.Float(_) -> ["number"]
    value.String(_) -> ["string"]
    value.Array(_) -> ["array"]
    value.Object(_) -> ["object"]
  }
}

fn check_type(schema: Value, data: Value, path: String) -> Result(Nil, String) {
  let wanted = case value.field(schema, "type") {
    Ok(value.String(t)) -> [t]
    Ok(value.Array(ts)) ->
      list.filter_map(ts, fn(t) {
        case t {
          value.String(s) -> Ok(s)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
  let actual = type_name(data)
  case wanted == [] || list.any(wanted, list.contains(actual, _)) {
    True -> Ok(Nil)
    False ->
      Error(
        path
        <> " should be "
        <> string.join(wanted, " or ")
        <> ", but it is "
        <> string.join(actual, "/"),
      )
  }
}

fn check_enum(schema: Value, data: Value, path: String) -> Result(Nil, String) {
  case value.field(schema, "enum") {
    Ok(value.Array(options)) ->
      case list.any(options, value.equal(_, data)) {
        True -> Ok(Nil)
        False ->
          Error(
            path <> " is not one of " <> value.to_string(value.Array(options)),
          )
      }
    _ -> Ok(Nil)
  }
}

fn check_object(
  schema: Value,
  fields: List(#(String, Value)),
  path: String,
) -> Result(Nil, String) {
  let properties = case value.field(schema, "properties") {
    Ok(value.Object(p)) -> p
    _ -> []
  }
  let required = case value.field(schema, "required") {
    Ok(value.Array(r)) ->
      list.filter_map(r, fn(x) {
        case x {
          value.String(s) -> Ok(s)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
  let closed =
    value.field(schema, "additionalProperties") == Ok(value.Bool(False))
  use _ <- result.try(
    list.try_each(required, fn(name) {
      case list.key_find(fields, name) {
        Ok(_) -> Ok(Nil)
        Error(Nil) -> Error(path <> "." <> name <> " is required")
      }
    }),
  )
  list.try_each(fields, fn(field) {
    let #(name, data) = field
    case list.key_find(properties, name) {
      Ok(sub) -> at(sub, data, path <> "." <> name)
      Error(Nil) ->
        case closed {
          True -> Error(path <> "." <> name <> " is not allowed")
          False -> Ok(Nil)
        }
    }
  })
}
