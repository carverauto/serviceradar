defmodule ServiceRadarSRQL.Redaction do
  @moduledoc """
  Optional read-time redaction of SRQL result rows.

  The policy is the map `ServiceRadar.TelemetryWriter.Settings.redaction_policy/0`
  returns. A disabled policy, or an empty page, returns the rows untouched
  without calling the NIF. Otherwise the rows are redacted by
  `rust/srql/src/redaction`, which leaves non-telemetry entities unchanged.

  Build pagination cursors from the unredacted rows before calling this.
  """

  alias ServiceRadarSRQL.Native

  @type policy :: map() | {:ok, map()} | {:error, term()} | (-> map() | {:ok, map()} | {:error, term()})

  @doc """
  Redacts `rows` returned for `query` under `policy`.

  `policy` may be a map, `{:ok, map}`, `{:error, reason}`, or a zero-arity
  function returning one, so a caller only loads the policy when there are
  rows to redact. Returns `{:ok, rows}`, or `{:error, reason}` when the policy
  cannot be loaded or an enabled policy cannot be applied; rows are never
  returned unredacted in either case.
  """
  @spec redact_rows([term()], String.t() | nil, policy()) :: {:ok, [term()]} | {:error, term()}
  def redact_rows([], _query, _policy), do: {:ok, []}

  def redact_rows(rows, query, policy) when is_function(policy, 0), do: redact_rows(rows, query, policy.())

  def redact_rows(rows, query, {:ok, policy}), do: redact_rows(rows, query, policy)

  def redact_rows(_rows, _query, {:error, {:redaction_policy_unavailable, _} = reason}), do: {:error, reason}

  def redact_rows(_rows, _query, {:error, reason}), do: {:error, {:redaction_policy_unavailable, reason}}

  def redact_rows(rows, query, %{"enabled" => true} = policy) when is_list(rows) and is_binary(query) do
    with {:ok, rows_json} <- Jason.encode(rows),
         {:ok, policy_json} <- Jason.encode(policy) do
      case Native.redact_rows(query, rows_json, policy_json) do
        {:ok, nil} -> {:ok, rows}
        {:ok, redacted_json} -> Jason.decode(redacted_json)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def redact_rows(_rows, _query, %{"enabled" => true}), do: {:error, :invalid_redaction_input}
  def redact_rows(rows, _query, %{"enabled" => false}), do: {:ok, rows}
  def redact_rows(_rows, _query, _policy), do: {:error, :invalid_redaction_policy}
end
