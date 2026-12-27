defmodule ServiceRadar.Observability.RuleIndexNif do
  @moduledoc """
  Rustler NIF bindings for the shared `serviceradar-rule-index` crate.

  Used by core rule preview so preview matching shares the exact compiled
  rule matcher executed by `serviceradar-telemetry-writer`.
  """

  use Rustler,
    otp_app: :serviceradar_core,
    crate: "rule_index_nif",
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, as the Bazel build does with
    # -Cpanic=unwind: the crate refuses to compile with panic=abort.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  @type index_ref :: reference()
  @type signal :: String.t()

  @doc """
  Compiles a JSON-encoded `RuleSetSnapshot` into an immutable native index resource.
  """
  @spec compile_index(String.t()) :: {:ok, index_ref()} | {:error, String.t()}
  def compile_index(_snapshot_json), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Matches a JSON-encoded event record against a compiled rule index.
  """
  @spec match_event(index_ref(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def match_event(_index, _record_json), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Matches a JSON-encoded metric record against a compiled rule index.
  """
  @spec match_metric(index_ref(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def match_metric(_index, _record_json), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Matches a JSON-encoded log record against stateful log and promotion rules.
  """
  @spec match_log(index_ref(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def match_log(_index, _record_json), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Stateless one-shot helper for UI rule preview: compiles `snapshot_json` and
  matches `record_json` for `signal` (`"event"`, `"metric"`, or `"log"`).
  """
  @spec preview_match(String.t(), signal(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def preview_match(_snapshot_json, _signal, _record_json), do: :erlang.nif_error(:nif_not_loaded)

  def preview_logs(clause, rows) do
    snapshot =
      ServiceRadar.TelemetryWriter.SnapshotPublisher.encode_rule_set_snapshot(%{
        promotion_rules: [%{rule_id: "preview", match: clause}]
      })

    with {:ok, index} <- compile_index(snapshot) do
      matching_logs(index, rows)
    end
  end

  defp matching_logs(index, rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, matches} ->
      with {:ok, json} <- match_log(index, Jason.encode!(row)),
           {:ok, %{"promotions" => promotions}} <- Jason.decode(json) do
        {:cont, {:ok, if(promotions == [], do: matches, else: [row | matches])}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, matches} -> {:ok, %{"results" => Enum.reverse(matches)}}
      error -> error
    end
  end
end
