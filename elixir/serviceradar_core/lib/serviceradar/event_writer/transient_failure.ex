defmodule ServiceRadar.EventWriter.TransientFailure do
  @moduledoc """
  Tells a failure that is not its messages' fault from one that may be.

  A store that is unreachable, restarting, failing over or overloaded refuses good messages too.
  `mark/1` wraps such a reason in `ServiceRadar.EventWriter.TransientMessageError`, and
  `ServiceRadar.EventWriter.Pipeline` then redelivers the message with backoff for as long as its
  stream holds it. Any other reason is returned unchanged and counts towards the message's retry
  limit.
  """

  alias Ash.Error.Unknown.UnknownError
  alias ServiceRadar.Analytics.StarRocks.StreamLoad
  alias ServiceRadar.EventWriter.TransientMessageError

  # SQLSTATE classes in which PostgreSQL reports its own state rather than a fault in the
  # statement or its values: connection, transaction rollback (deadlock, serialization),
  # insufficient resources, operator intervention (shutdown, cancel, starting up), system error.
  @transient_sqlstate_classes ["08", "40", "53", "57", "58"]

  # lock_not_available, and read_only_sql_transaction from a primary that was just demoted.
  @transient_sqlstates ["55P03", "25006"]

  # `:trace_migration_paused` is the trace write gate pausing loads for an online cutover.
  # The alert-evaluation reasons are the refusals of `Rollout.admission_ready/0` that the
  # alert admission backlog does not defer.
  @transient_reasons [
    :trace_migration_paused,
    :exposure_delivery_busy,
    :exposure_delivery_ownership_lost,
    :alert_evaluation_capability_unavailable,
    :alert_evaluation_draining,
    :legacy_alert_evaluator_present
  ]

  @doc "Wraps a transient `reason` in `TransientMessageError`; returns any other unchanged."
  @spec mark(term()) :: term()
  def mark(reason) do
    if transient?(reason), do: %TransientMessageError{reason: reason}, else: reason
  end

  # A load the warehouse rejected for its data or schema stays an error.
  defp transient?({:warehouse_load, _dataset, reason}), do: StreamLoad.transient?(reason)

  defp transient?({tag, _reason})
       when tag in [:exposure_delivery_session_unavailable, :direct_session_unavailable],
       do: true

  defp transient?(reason) when is_atom(reason), do: reason in @transient_reasons
  defp transient?(%DBConnection.ConnectionError{}), do: true

  defp transient?(%Postgrex.Error{postgres: %{pg_code: sqlstate}}),
    do: transient_sqlstate?(sqlstate)

  # Ash reports an exception raised inside an action as an UnknownError holding its rendered
  # text, such as "** (Postgrex.Error) FATAL 57P01 (admin_shutdown) ...".
  defp transient?(%UnknownError{error: error}) when is_binary(error) do
    String.contains?(error, "(DBConnection.ConnectionError)") or
      case Regex.run(~r/\(Postgrex\.Error\) [A-Z]+ ([0-9A-Z]{5}) \(/, error) do
        [_match, sqlstate] -> transient_sqlstate?(sqlstate)
        nil -> false
      end
  end

  defp transient?(%UnknownError{error: error}), do: transient?(error)

  defp transient?(reasons) when is_list(reasons), do: Enum.any?(reasons, &transient?/1)

  defp transient?(%{__exception__: true, errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &transient?/1)

  # A processor's own tag around the failure, or an exit's `{reason, call}`.
  defp transient?(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.any?(&transient?/1)

  defp transient?(_reason), do: false

  defp transient_sqlstate?(<<class::binary-size(2), _rest::binary>> = sqlstate),
    do: sqlstate in @transient_sqlstates or class in @transient_sqlstate_classes

  defp transient_sqlstate?(_sqlstate), do: false
end
