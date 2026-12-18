defmodule Golem.WasmFfi do
  @moduledoc """
  Runs plugin modules with Wasmex, inside the core's BEAM.

  - One engine with fuel turned on, shared by all calls.
  - Compiled modules are cached by the sha256 of their bytes.
  - Each call gets a new store and a new instance. The core throws both away after the call.

  Every function returns `{:ok, value}` or `{:error, text}`, so the Gleam side can read it as a `Result`.
  """

  @engine_key {__MODULE__, :engine}
  @required_exports ["memory", "golem_alloc", "golem_init", "golem_update"]

  defp engine do
    case :persistent_term.get(@engine_key, nil) do
      nil ->
        config = Wasmex.EngineConfig.consume_fuel(%Wasmex.EngineConfig{}, true)
        {:ok, engine} = Wasmex.Engine.new(config)
        :persistent_term.put(@engine_key, engine)
        engine

      engine ->
        engine
    end
  end

  defp module_key(hash), do: {__MODULE__, :module, hash}

  @doc """
  Compile a module and cache it. Refuse a module that has any import, or that lacks a required export.
  Returns `{:ok, hash}`, where hash is the hex sha256 of the bytes.
  """
  def load(bytes) when is_binary(bytes) do
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    case :persistent_term.get(module_key(hash), nil) do
      nil ->
        with {:ok, store} <- Wasmex.Store.new(nil, engine()),
             {:ok, module} <- Wasmex.Module.compile(store, bytes),
             :ok <- check_imports(module),
             :ok <- check_exports(module) do
          :persistent_term.put(module_key(hash), module)
          {:ok, hash}
        else
          {:error, reason} -> {:error, to_text(reason)}
        end

      _module ->
        {:ok, hash}
    end
  end

  defp check_imports(module) do
    case Wasmex.Module.imports(module) do
      imports when map_size(imports) == 0 -> :ok
      imports -> {:error, "the module has imports: " <> Enum.join(Map.keys(imports), ", ")}
    end
  end

  defp check_exports(module) do
    exports = Wasmex.Module.exports(module)

    case Enum.reject(@required_exports, &Map.has_key?(exports, &1)) do
      [] -> :ok
      missing -> {:error, "the module lacks exports: " <> Enum.join(missing, ", ")}
    end
  end

  @doc "Whether a loaded module has this export, for example `golem_view`."
  def has_export(hash, name) do
    case :persistent_term.get(module_key(hash), nil) do
      nil -> false
      module -> Map.has_key?(Wasmex.Module.exports(module), name)
    end
  end

  @doc """
  Call one export with a JSON input. `fuel` limits how much the call can compute,
  and `memory_bytes` limits its linear memory.
  """
  def call(hash, export, input, fuel, memory_bytes) when is_binary(input) do
    case :persistent_term.get(module_key(hash), nil) do
      nil ->
        {:error, "module #{hash} is not loaded"}

      module ->
        limits = %Wasmex.StoreLimits{memory_size: memory_bytes}

        with {:ok, store} <- Wasmex.Store.new(limits, engine()),
             :ok <- Wasmex.StoreOrCaller.set_fuel(store, fuel),
             {:ok, pid} <- Wasmex.start_link(%{store: store, module: module}) do
          try do
            run(pid, store, export, input)
          after
            GenServer.stop(pid, :normal)
          end
        else
          {:error, reason} -> {:error, to_text(reason)}
        end
    end
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp run(pid, store, export, input) do
    len = byte_size(input)

    with {:ok, memory} <- Wasmex.memory(pid),
         {:ok, [ptr]} <- alloc(pid, len),
         :ok <- Wasmex.Memory.write_binary(store, memory, ptr, input),
         {:ok, [packed]} <- Wasmex.call_function(pid, String.to_atom(export), [ptr, len], 30_000) do
      import Bitwise
      packed = packed &&& 0xFFFFFFFFFFFFFFFF
      out_ptr = packed >>> 32
      out_len = packed &&& 0xFFFFFFFF
      {:ok, Wasmex.Memory.read_binary(store, memory, out_ptr, out_len)}
    else
      {:error, reason} -> {:error, to_text(reason)}
      other -> {:error, "unexpected result: #{inspect(other)}"}
    end
  end

  defp alloc(_pid, 0), do: {:ok, [0]}
  defp alloc(pid, len), do: Wasmex.call_function(pid, :golem_alloc, [len], 30_000)

  defp to_text(reason) when is_binary(reason), do: reason
  defp to_text(reason), do: inspect(reason)
end
