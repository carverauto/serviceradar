defmodule ServiceRadar.NetworkConfig.Native do
  @moduledoc """
  Rustler NIF bindings for `network-config-downparser`.

  Callers should use `ServiceRadar.NetworkConfig.Downparser`,
  `ServiceRadar.NetworkConfig.Diff`, or `ServiceRadar.NetworkConfig.Compliance`.
  """

  use Rustler,
    otp_app: :serviceradar_core,
    crate: "network_config_nif",
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, as the Bazel build does with
    # -Cpanic=unwind: the crate refuses to compile with panic=abort.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  @type fact :: %{
          optional(:if_name) => String.t(),
          optional(:ipv4_prefix) => String.t() | nil,
          optional(:ipv6_prefix) => String.t() | nil,
          optional(:vlan) => integer() | nil,
          optional(:description) => String.t() | nil,
          optional(:shutdown) => boolean(),
          optional(:vrf) => String.t() | nil
        }

  @spec parse_running_config(String.t()) :: {:ok, [fact()]} | {:error, String.t()}
  def parse_running_config(_body), do: :erlang.nif_error(:nif_not_loaded)

  @spec parse_config_v2_json(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def parse_config_v2_json(_body, _vendor_hint), do: :erlang.nif_error(:nif_not_loaded)

  @spec parse_config_v3_json(String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def parse_config_v3_json(_body, _config_format, _vendor_hint),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec diff_yang_json(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def diff_yang_json(_from_body, _to_body), do: :erlang.nif_error(:nif_not_loaded)

  @spec parse_to_ast_json(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def parse_to_ast_json(_body, _syntax_family), do: :erlang.nif_error(:nif_not_loaded)

  @spec parse_to_ast(String.t(), String.t() | atom()) ::
          {:ok, map()} | {:error, String.t()}
  def parse_to_ast(body, syntax_family)
      when is_binary(body) and (is_binary(syntax_family) or is_atom(syntax_family)) do
    family = if is_atom(syntax_family), do: Atom.to_string(syntax_family), else: syntax_family

    with {:ok, json} <- parse_to_ast_json(body, family),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(json) do
      {:ok, decoded}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, Exception.message(reason)}
      other -> {:error, "unexpected AST decode result: #{inspect(other)}"}
    end
  end

  @spec normalize_content_hash(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def normalize_content_hash(_body, _vendor_hint), do: :erlang.nif_error(:nif_not_loaded)

  @spec diff_configs_json(String.t(), String.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def diff_configs_json(_from_body, _to_body, _context_lines),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec diff_stanzas_json(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def diff_stanzas_json(_prev_json, _next_json), do: :erlang.nif_error(:nif_not_loaded)

  @spec evaluate_compliance_json(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def evaluate_compliance_json(_body, _stanzas_json, _rules_json),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  @spec kill_os_pid(integer()) :: :ok | {:error, String.t()}
  def kill_os_pid(_pid), do: :erlang.nif_error(:nif_not_loaded)
end
