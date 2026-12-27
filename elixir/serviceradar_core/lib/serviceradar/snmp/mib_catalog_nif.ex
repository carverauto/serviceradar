defmodule ServiceRadar.SNMP.MibCatalogNif do
  @moduledoc """
  Read-only Rustler NIF bindings for the `rust/snmp-mib` compiled catalog reader.

  NEVER links `snmp-mib-compiler` into the BEAM: MIB compilation runs strictly
  in the standalone `snmp-mib-compile` OS process via
  `ServiceRadar.SNMP.MibCompilerRunner`.
  """

  use Rustler,
    otp_app: :serviceradar_core,
    crate: "snmp_mib_nif",
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, matching the Bazel build.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  @type catalog_ref :: reference()

  @type lookup_entry :: %{
          oid: String.t(),
          name: String.t(),
          module: String.t(),
          pack: String.t(),
          kind: String.t(),
          severity: String.t() | nil,
          display_hint: String.t() | nil,
          units: String.t() | nil,
          exact: boolean(),
          instance: [non_neg_integer()],
          is_bits: boolean(),
          enumerations: [{integer(), String.t()}],
          objects: [{String.t(), String.t()}]
        }

  @type catalog_stats :: %{
          entry_count: non_neg_integer(),
          byte_len: non_neg_integer()
        }

  @doc """
  Validates and loads a compiled SNMP MIB catalog binary into an immutable native resource.
  """
  @spec load_catalog(binary()) :: {:ok, catalog_ref()} | {:error, String.t()}
  def load_catalog(_bytes), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Reads, validates, and loads a compiled SNMP MIB catalog file from disk.
  """
  @spec load_catalog_file(String.t()) :: {:ok, catalog_ref()} | {:error, String.t()}
  def load_catalog_file(_path), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Looks up an OID string by exact or longest-prefix match.
  """
  @spec lookup_oid(catalog_ref(), String.t()) ::
          {:ok, lookup_entry() | nil} | {:error, String.t()}
  def lookup_oid(_catalog, _oid_string), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Returns entry count and byte size for a loaded catalog resource.
  """
  @spec stats(catalog_ref()) :: {:ok, catalog_stats()} | {:error, String.t()}
  def stats(_catalog), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Returns true when the native NIF library is loaded in this BEAM.
  """
  @spec available?() :: boolean()
  def available? do
    function_exported?(__MODULE__, :load_catalog, 1) and
      case load_catalog(<<>>) do
        {:error, _reason} -> true
        _ -> true
      end
  rescue
    ErlangError -> false
  end
end
