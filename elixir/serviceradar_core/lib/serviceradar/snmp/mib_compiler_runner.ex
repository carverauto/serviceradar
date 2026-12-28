defmodule ServiceRadar.SNMP.MibCompilerRunner do
  @moduledoc """
  Runs the standalone `snmp-mib-compile` binary in a separate OS process with
  timeout and file/size validation bounds.

  NEVER links `snmp-mib-compiler` into the BEAM.

  Also handles publishing and rolling back the compiled operator layer in NATS
  Object Store (`serviceradar-snmp-mibs-operator`) plus its KV pointer
  (`serviceradar-snmp-mibs`), retaining only the current and previous version.
  """

  alias Gnat.Jetstream.API.Object
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.SNMP.MibCatalogLoader

  @operator_object_bucket "serviceradar-snmp-mibs-operator"
  @operator_pointer_bucket "serviceradar-snmp-mibs"
  @operator_pointer_key "current"
  @default_timeout_ms 30_000
  @default_max_operator_bytes 16 * 1024 * 1024
  @default_max_upload_file_bytes 4 * 1024 * 1024
  @default_max_files 128

  @type compile_result :: %{
          catalog_bytes: binary(),
          catalog_sha256: String.t(),
          catalog_byte_size: non_neg_integer(),
          report: map(),
          findings_summary: map(),
          details: [map()],
          module_count: non_neg_integer(),
          oid_count: non_neg_integer()
        }

  @doc "NATS Object Store bucket for operator MIB catalogs."
  @spec operator_object_bucket() :: String.t()
  def operator_object_bucket, do: @operator_object_bucket

  @doc "NATS KV bucket holding the active operator catalog pointer."
  @spec operator_pointer_bucket() :: String.t()
  def operator_pointer_bucket, do: @operator_pointer_bucket

  @doc "Maximum allowed compiled operator catalog size in bytes."
  @spec max_operator_bytes() :: pos_integer()
  def max_operator_bytes do
    Application.get_env(
      :serviceradar_core,
      :snmp_mib_max_operator_bytes,
      @default_max_operator_bytes
    )
  end

  @doc """
  Compiles uploaded operator MIB files via the external `snmp-mib-compile` binary.

  `files` is a list of `%{path: relative_filename, content: binary()}` maps.
  """
  @spec compile([map()], keyword()) :: {:ok, compile_result()} | {:error, term()}
  def compile(files, opts \\ []) when is_list(files) do
    max_operator = Keyword.get(opts, :max_operator_bytes, max_operator_bytes())
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    bin = Keyword.get(opts, :compiler_bin) || compiler_bin()

    with :ok <- validate_files(files),
         {:ok, exe} <- resolve_executable(bin) do
      run_in_temp_dir(files, exe, timeout_ms, max_operator, opts)
    end
  end

  @doc """
  Validates relative file paths and upload sizes before staging files for compilation.
  """
  @spec validate_files([map()]) :: :ok | {:error, term()}
  def validate_files([]), do: {:error, :no_files}

  def validate_files(files) when length(files) > @default_max_files do
    {:error, {:too_many_files, length(files), @default_max_files}}
  end

  def validate_files(files) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case validate_single_file(file) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  Builds a compiler manifest map for operator MIB files.
  """
  @spec build_manifest([map()], keyword()) :: map()
  def build_manifest(files, opts \\ []) do
    pack_name = Keyword.get(opts, :pack, "operator")
    import_only_files = Keyword.get(opts, :import_only_files, [])

    operator_pack = %{
      "name" => pack_name,
      "class" => "operator",
      "files" => Enum.map(files, fn file -> %{"path" => file.path} end)
    }

    packs =
      if import_only_files == [] do
        [operator_pack]
      else
        [
          operator_pack,
          %{
            "name" => "shipped-imports",
            "class" => "standard",
            "import_only" => true,
            "files" => import_only_files
          }
        ]
      end

    %{"packs" => packs}
  end

  @doc """
  Parses the `report.json` output produced by `snmp-mib-compile`.
  """
  @spec parse_report(binary()) :: {:ok, map(), map()} | {:error, term()}
  def parse_report(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = report} ->
        findings = List.wrap(Map.get(report, "findings"))
        summary = Enum.frequencies_by(findings, fn f -> Map.get(f, "kind", "unknown") end)
        {:ok, report, summary}

      {:error, reason} ->
        {:error, {:invalid_report_json, reason}}
    end
  end

  @doc """
  Parses the `detail.jsonl` output produced by `snmp-mib-compile`.
  """
  @spec parse_detail_jsonl(String.t()) :: {:ok, [map()]} | {:error, term()}
  def parse_detail_jsonl(path) when is_binary(path) do
    entries =
      path
      |> File.stream!(:line)
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == ""))
      |> Enum.reduce_while([], fn line, acc ->
        case Jason.decode(line) do
          {:ok, %{} = obj} -> {:cont, [obj | acc]}
          {:error, reason} -> {:halt, {:error, {:invalid_detail_jsonl, reason}}}
        end
      end)

    case entries do
      {:error, _} = err -> err
      list -> {:ok, Enum.reverse(list)}
    end
  end

  @doc """
  Publishes a compiled operator layer binary to NATS Object Store and updates
  the KV pointer last, retaining only the current and previous versions.

  Accepts injectable storage callbacks in `opts`:
  - `:get_pointer` - `fn -> {:ok, map() | nil} | {:error, term}`
  - `:put_object` - `fn bucket, name, bytes -> :ok | {:error, term}`
  - `:put_pointer` - `fn bucket, key, map -> :ok | {:error, term}`
  - `:delete_object` - `fn bucket, name -> :ok | {:error, term}`
  """
  @spec publish_operator_layer(binary(), non_neg_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def publish_operator_layer(catalog_bytes, version, opts \\ [])
      when is_binary(catalog_bytes) and is_integer(version) and version >= 1 do
    max_bytes = Keyword.get(opts, :max_operator_bytes, max_operator_bytes())
    # --- Private helpers -------------------------------------------------------
    size = byte_size(catalog_bytes)

    if size > max_bytes do
      {:error, {:operator_catalog_too_large, size, max_bytes}}
    else
      do_publish(catalog_bytes, version, size, opts)
    end
  end

  @doc """
  Rolls back the operator layer KV pointer to its stored previous version.
  """
  @spec rollback_operator_layer(keyword()) :: {:ok, map()} | {:error, term()}
  def rollback_operator_layer(opts \\ []) do
    get_pointer = Keyword.get(opts, :get_pointer, &default_get_pointer/0)
    put_pointer = Keyword.get(opts, :put_pointer, &default_put_pointer/3)

    with {:ok, %{} = current} <- get_pointer.(),
         prev_sha when is_binary(prev_sha) and prev_sha != "" <-
           Map.get(current, "previous_sha256") do
      prev_ver = Map.get(current, "previous_version") || 1

      rolled_back = %{
        "version" => prev_ver,
        "sha256" => prev_sha,
        "object" => prev_sha,
        "byte_size" => Map.get(current, "previous_byte_size", 0),
        "previous_sha256" => Map.get(current, "sha256"),
        "previous_version" => Map.get(current, "version"),
        "previous_byte_size" => Map.get(current, "byte_size", 0),
        "activated_at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      case put_pointer.(@operator_pointer_bucket, @operator_pointer_key, rolled_back) do
        :ok -> {:ok, rolled_back}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, _} -> {:error, :no_previous_version}
      nil -> {:error, :no_previous_version}
      "" -> {:error, :no_previous_version}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Fetches and SHA-256 verifies the active operator catalog binary from NATS
  Object Store (`serviceradar-snmp-mibs-operator`) via the KV pointer
  (`serviceradar-snmp-mibs` / `current`).

  Returns `:none` when NATS is unavailable or no operator layer is published.
  Returns `{:error, reason}` when a pointer exists but the object cannot be
  validated (oversized, digest mismatch, or read failure).

  Accepts injectable storage callbacks in `opts`:
  - `:get_pointer` - `fn -> {:ok, map() | nil} | {:error, term}`
  - `:get_object` - `fn bucket, name -> {:ok, binary()} | {:error, term}`
  - `:max_operator_bytes` - max allowed byte size
  """
  @spec fetch_operator_layer(keyword()) :: {:ok, binary()} | :none | {:error, term()}
  def fetch_operator_layer(opts \\ []) do
    max_bytes = Keyword.get(opts, :max_operator_bytes, max_operator_bytes())
    get_pointer = Keyword.get(opts, :get_pointer, &default_get_pointer/0)
    get_object = Keyword.get(opts, :get_object, &default_get_object/2)

    case get_pointer.() do
      {:ok, %{} = pointer} ->
        fetch_pointer_object(pointer, get_object, max_bytes)

      {:ok, _} ->
        :none

      {:error, reason} ->
        if unavailable_pointer_reason?(reason), do: :none, else: {:error, reason}
    end
  rescue
    _ -> :none
  catch
    :exit, _ -> :none
  end

  defp fetch_pointer_object(pointer, get_object, max_bytes) do
    expected_sha =
      (Map.get(pointer, "sha256") || Map.get(pointer, "digest") || "")
      |> to_string()
      |> String.trim()
      |> String.downcase()

    object_name =
      (Map.get(pointer, "object") || expected_sha)
      |> to_string()
      |> String.trim()

    if expected_sha == "" or object_name == "" do
      :none
    else
      with {:ok, bytes} when is_binary(bytes) <- get_object.(@operator_object_bucket, object_name),
           :ok <- check_catalog_size(bytes, max_bytes),
           :ok <- verify_digest(bytes, expected_sha) do
        {:ok, bytes}
      else
        {:error, reason} -> {:error, reason}
        _ -> :none
      end
    end
  end

  defp verify_digest(bytes, expected_sha) do
    actual = MibCatalogLoader.sha256_hex(bytes)

    if actual == expected_sha do
      :ok
    else
      {:error, {:operator_catalog_digest_mismatch, expected_sha, actual}}
    end
  end

  defp unavailable_pointer_reason?(reason)
       when reason in [:not_connected, :connection_dead, :not_found, :timeout],
       do: true

  defp unavailable_pointer_reason?(%{"code" => 404}), do: true
  defp unavailable_pointer_reason?(%{"err_code" => code}) when code in [10_037, 10_059], do: true
  defp unavailable_pointer_reason?(_), do: false

  defp do_publish(catalog_bytes, version, size, opts) do
    get_pointer = Keyword.get(opts, :get_pointer, &default_get_pointer/0)
    put_object = Keyword.get(opts, :put_object, &default_put_object/3)
    put_pointer = Keyword.get(opts, :put_pointer, &default_put_pointer/3)
    delete_object = Keyword.get(opts, :delete_object, &default_delete_object/2)

    sha = MibCatalogLoader.sha256_hex(catalog_bytes)

    with {:ok, current} <- get_pointer.(),
         :ok <- put_object.(@operator_object_bucket, sha, catalog_bytes) do
      prev_sha = if is_map(current), do: Map.get(current, "sha256")
      prev_version = if is_map(current), do: Map.get(current, "version")
      prev_size = if is_map(current), do: Map.get(current, "byte_size", 0)
      dropped_sha = if is_map(current), do: Map.get(current, "previous_sha256")

      pointer = %{
        "version" => version,
        "sha256" => sha,
        "object" => sha,
        "byte_size" => size,
        "previous_sha256" => if(prev_sha == sha, do: dropped_sha, else: prev_sha),
        "previous_version" =>
          if(prev_sha == sha, do: Map.get(current, "previous_version"), else: prev_version),
        "previous_byte_size" =>
          if(prev_sha == sha, do: Map.get(current, "previous_byte_size", 0), else: prev_size),
        "activated_at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      case put_pointer.(@operator_pointer_bucket, @operator_pointer_key, pointer) do
        :ok ->
          prune_old_object(delete_object, dropped_sha, [sha, pointer["previous_sha256"]])
          {:ok, pointer}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp prune_old_object(_delete_fn, nil, _keep), do: :ok
  defp prune_old_object(_delete_fn, "", _keep), do: :ok

  defp prune_old_object(delete_fn, dropped_sha, keep) do
    if dropped_sha in keep do
      :ok
    else
      _ = delete_fn.(@operator_object_bucket, dropped_sha)
      :ok
    end
  end

  defp validate_single_file(%{path: path, content: content})
       when is_binary(path) and is_binary(content) do
    cond do
      byte_size(content) > @default_max_upload_file_bytes ->
        {:error, {:file_too_large, path, byte_size(content), @default_max_upload_file_bytes}}

      not safe_relative_path?(path) ->
        {:error, {:unsafe_path, path}}

      true ->
        :ok
    end
  end

  defp validate_single_file(_), do: {:error, :invalid_file_entry}

  @doc "Returns true only for clean relative paths without traversal or absolute prefixes."
  @spec safe_relative_path?(String.t()) :: boolean()
  def safe_relative_path?(path) when is_binary(path) do
    trimmed = String.trim(path)

    trimmed != "" and
      not String.starts_with?(trimmed, ["/", "\\"]) and
      not String.contains?(trimmed, ["\0", "\\"]) and
      trimmed
      |> Path.split()
      |> Enum.all?(fn segment ->
        segment not in ["", ".", ".."] and not String.starts_with?(segment, "/")
      end)
  end

  def safe_relative_path?(_), do: false

  defp run_in_temp_dir(files, exe, timeout_ms, max_operator, opts) do
    tmp_root =
      Path.join(
        System.tmp_dir!(),
        "sr_mib_compile_#{System.unique_integer([:positive, :monotonic])}"
      )

    src_dir = Path.join(tmp_root, "src")
    out_dir = Path.join(tmp_root, "out")
    manifest_path = Path.join(src_dir, "manifest.json")

    try do
      File.mkdir_p!(src_dir)
      File.mkdir_p!(out_dir)

      Enum.each(files, fn %{path: rel, content: content} ->
        dest = Path.join(src_dir, rel)
        File.mkdir_p!(Path.dirname(dest))
        File.write!(dest, content)
      end)

      manifest = build_manifest(files, opts)
      File.write!(manifest_path, Jason.encode!(manifest))

      args = ["--manifest", manifest_path, "--output", out_dir]

      case run_port_with_timeout(exe, args, timeout_ms) do
        {:ok, 0, _output} ->
          read_compile_outputs(out_dir, max_operator)

        {:ok, code, output} ->
          {:error, {:compiler_exit, code, String.slice(output, 0, 2000)}}

        {:error, :timeout} ->
          {:error, :compiler_timeout}

        {:error, reason} ->
          {:error, reason}
      end
    after
      File.rm_rf(tmp_root)
    end
  end

  defp read_compile_outputs(out_dir, max_operator) do
    catalog_path = Path.join(out_dir, "catalog.bin")
    report_path = Path.join(out_dir, "report.json")
    detail_path = Path.join(out_dir, "detail.jsonl")

    with {:ok, catalog_bytes} <- File.read(catalog_path),
         :ok <- check_catalog_size(catalog_bytes, max_operator),
         {:ok, report_bytes} <- File.read(report_path),
         {:ok, report, findings_summary} <- parse_report(report_bytes),
         {:ok, details} <- parse_detail_jsonl(detail_path) do
      {:ok,
       %{
         catalog_bytes: catalog_bytes,
         catalog_sha256: MibCatalogLoader.sha256_hex(catalog_bytes),
         catalog_byte_size: byte_size(catalog_bytes),
         report: report,
         findings_summary: findings_summary,
         details: details,
         module_count: Map.get(report, "modules", 0),
         oid_count: Map.get(report, "oids", 0)
       }}
    end
  end

  defp check_catalog_size(bytes, max_bytes) do
    if byte_size(bytes) > max_bytes do
      {:error, {:operator_catalog_too_large, byte_size(bytes), max_bytes}}
    else
      :ok
    end
  end

  defp run_port_with_timeout(exe, args, timeout_ms) do
    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms
    collect_port(port, deadline, [])
  end

  defp collect_port(port, deadline, chunks) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect_port(port, deadline, [chunk | chunks])

      {^port, {:exit_status, status}} ->
        output = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        {:ok, status, output}
    after
      remaining ->
        kill_port(port)
        {:error, :timeout}
    end
  end

  defp kill_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        Port.close(port)
        _ = System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
        :ok

      nil ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp compiler_bin do
    Application.get_env(:serviceradar_core, :snmp_mib_compile_bin) ||
      System.get_env("SNMP_MIB_COMPILE_BIN") ||
      System.find_executable("snmp-mib-compile")
  end

  defp resolve_executable(nil), do: {:error, :compiler_not_found}

  defp resolve_executable(path) when is_binary(path) do
    cond do
      File.regular?(path) -> {:ok, path}
      found = System.find_executable(path) -> {:ok, found}
      true -> {:error, {:compiler_not_found, path}}
    end
  end

  # Default NATS Object Store / KV helpers (used when callbacks are not injected).
  defp default_get_pointer do
    with {:ok, conn} <- Connection.get() do
      case Gnat.Jetstream.API.KV.get_value(conn, @operator_pointer_bucket, @operator_pointer_key) do
        nil -> {:ok, nil}
        raw when is_binary(raw) -> Jason.decode(raw)
        {:ok, nil} -> {:ok, nil}
        {:ok, raw} when is_binary(raw) -> Jason.decode(raw)
        {:error, :not_found} -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp default_get_object(bucket, name) do
    with {:ok, conn} <- Connection.get(),
         {:ok, collector} <- Agent.start_link(fn -> [] end) do
      try do
        case Object.get(conn, bucket, name, fn chunk ->
               Agent.update(collector, &[chunk | &1])
             end) do
          :ok ->
            bytes =
              collector
              |> Agent.get(& &1)
              |> Enum.reverse()
              |> IO.iodata_to_binary()

            {:ok, bytes}

          {:error, reason} ->
            {:error, reason}
        end
      after
        Agent.stop(collector)
      end
    end
  end

  defp default_put_object(bucket, name, bytes) do
    with {:ok, conn} <- Connection.get(),
         {:ok, io} <- StringIO.open(bytes) do
      try do
        case Object.put(conn, bucket, name, io) do
          {:ok, _meta} -> :ok
          {:error, reason} -> {:error, reason}
        end
      after
        StringIO.close(io)
      end
    end
  end

  defp default_put_pointer(bucket, key, pointer) do
    case ServiceRadar.NATS.JetStreamPublish.publish_acked(
           "$KV.#{bucket}.#{key}",
           Jason.encode!(pointer),
           timeout: 5_000
         ) do
      {:ok, %{seq: seq}} when seq > 0 -> :ok
      {:ok, other} -> {:error, {:invalid_kv_ack, other}}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp default_delete_object(bucket, name) do
    with {:ok, conn} <- Connection.get() do
      case Object.delete(conn, bucket, name) do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
