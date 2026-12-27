defmodule ServiceRadarSRQL.Native do
  @moduledoc """
  Rust NIF bindings for SRQL parsing and translation.
  """
  use Rustler,
    otp_app: :serviceradar_srql,
    crate: "srql_nif",
    load_data: :rustler_load_data,
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, as the Bazel build does with
    # -Cpanic=unwind: the crate refuses to compile with panic=abort.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  @compile {:no_warn_unused_function, {:rustler_load_data, 2}}

  # Rustler `load_data` must be a named function so the macro can quote it.
  @doc false
  def rustler_load_data(_env, _priv) do
    %{
      tmp_dir:
        System.get_env("RUSTLER_TMPDIR") ||
          System.get_env("RUSTLER_TEMP_DIR") ||
          System.tmp_dir!()
    }
  end

  @doc """
  Translate an SRQL query to SQL and return the result as JSON, with no
  permitted-signal set.

  Equivalent to `translate/6` with `nil`, so entities that require a trusted
  signal set (`in:otel_services`) are rejected as forbidden.
  """
  def translate(query, limit, cursor, direction, mode), do: translate(query, limit, cursor, direction, mode, nil)

  @doc """
  Translate an SRQL query to SQL and return the result as JSON.

  `permitted_signals` is the caller's trusted list of viewable OTel signals
  (`"logs"`, `"traces"`, `"metrics"`), computed by its access gate and never
  derived from the query string, or `nil` when no set applies. A query that
  needs the set and lacks it, or asks for a signal outside it, returns
  `{:error, "forbidden: " <> reason}`.
  """
  def translate(query, limit, cursor, direction, mode, permitted_signals),
    do: translate(query, limit, cursor, direction, mode, permitted_signals, nil)

  @doc """
  Translate an SRQL query to SQL with compile options from the caller's own
  definitions, and return the result as JSON.

  `permitted_signals` is as in `translate/6`. `options` is a map with string
  keys, or `nil`, from `ServiceRadar.Analytics.StarRocks.TraceSummaries.srql_options/0`.
  The keys read are `"trace_summary_horizon_seconds"`, the trace summary
  writer's late-span horizon, and `"trace_layout"`, the warehouse's trace
  layout (`"legacy"` or `"partitioned"`). StarRocks trace summary queries are
  refused without the horizon, and a horizon without a layout is refused, as is
  an unknown layout.

  `"camera_scope"` is the caller's camera scope as `ServiceRadar.Camera.Access.scope/2`
  returns it, `:all` or `{:device_groups, ids}`. `in:camera_sources` applies it
  inside the query and is refused as forbidden without one. Unknown keys are ignored.

  `in:dashboards` and its aliases are always refused as forbidden: SRQL does not
  translate them, because only web-ng's dashboard search applies the dashboard
  visibility policy.
  """
  def translate(query, limit, cursor, direction, mode, permitted_signals, options) do
    translate_with_options(query, limit, cursor, direction, mode, %{
      permitted_signals: permitted_signals,
      trace_summary_horizon_seconds: horizon_option(options),
      trace_layout: layout_option(options),
      camera_scope: camera_scope_option(options)
    })
  end

  defp horizon_option(%{"trace_summary_horizon_seconds" => seconds}) when is_integer(seconds), do: seconds
  defp horizon_option(_options), do: nil

  defp layout_option(%{"trace_layout" => layout}) when is_binary(layout), do: layout
  defp layout_option(_options), do: nil

  defp camera_scope_option(%{"camera_scope" => scope}), do: scope
  defp camera_scope_option(_options), do: nil

  @doc false
  def translate_with_options(_query, _limit, _cursor, _direction, _mode, _options), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Sign the next keyset cursor for a keyset-paged translation.

  A translation whose order is a single declared keyset key (`uid` on devices
  and agents) carries `pagination.keyset` (`entity`, `column`, `direction`)
  instead of `next_cursor`. The executor that ran a full page passes the last
  row's `column` value as `key`. Returns `{:ok, cursor}` or `{:error, reason}`.
  """
  def keyset_cursor(_entity, _column, _direction, _key), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Compile a bounded JSON request of exact device/interface pairs to current
  IF-MIB rates. Backend mode comes from the trusted dataset reader routing.
  """
  def translate_interface_rates(_request, _mode), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Parse an SRQL query and return the AST as JSON.
  This allows consuming the structured query without re-parsing in Elixir.
  """
  def parse_ast(_query), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Apply a read-time redaction policy, as JSON, to the JSON result rows of
  `query`. Use `ServiceRadarSRQL.Redaction.redact_rows/3` rather than calling
  this directly. Returns `{:ok, rows_json}` or `{:error, reason}`.
  """
  def redact_rows(_query, _rows_json, _policy_json), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Encode normalized SRQL row JSON into an Apache Arrow IPC file payload.
  """
  def encode_arrow_json(columns, rows_json), do: encode_arrow_json(columns, rows_json, [])

  @doc """
  As `encode_arrow_json/2`, with the columns in `float64_columns` always written
  as Float64. A number stored as text is converted; any other value that is not
  a finite number becomes null.
  """
  def encode_arrow_json(_columns, _rows_json, _float64_columns), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Decode an Arancini Cap'n Proto update payload into JSON.
  """
  def decode_arancini_update_capnp(_payload), do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  def encode_arancini_update_capnp(_json_payload), do: :erlang.nif_error(:nif_not_loaded)
end
