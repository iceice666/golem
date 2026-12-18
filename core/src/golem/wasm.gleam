//// Runs plugin modules. See `golem_wasm_ffi.ex`.

/// The hex sha256 of a module's bytes.
pub type ModuleHash =
  String

pub type Limits {
  Limits(fuel: Int, memory_bytes: Int)
}

/// Starting values from the spec. Tune them later.
pub const default_limits = Limits(fuel: 2_000_000_000, memory_bytes: 67_108_864)

/// Compile a module and cache it. Refuses modules with imports.
@external(erlang, "Elixir.Golem.WasmFfi", "load")
pub fn load(bytes: BitArray) -> Result(ModuleHash, String)

@external(erlang, "Elixir.Golem.WasmFfi", "has_export")
pub fn has_export(module: ModuleHash, name: String) -> Bool

@external(erlang, "Elixir.Golem.WasmFfi", "call")
fn ffi_call(
  module: ModuleHash,
  export: String,
  input: BitArray,
  fuel: Int,
  memory_bytes: Int,
) -> Result(BitArray, String)

/// Call one export with a JSON input, in a new instance.
pub fn call(
  module: ModuleHash,
  export: String,
  input: BitArray,
  limits: Limits,
) -> Result(BitArray, String) {
  ffi_call(module, export, input, limits.fuel, limits.memory_bytes)
}
