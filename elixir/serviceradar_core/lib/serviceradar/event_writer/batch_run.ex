defmodule ServiceRadar.EventWriter.BatchRun do
  @moduledoc """
  Runs a processor over a batch and says which messages failed, and why.

  A batch is stored together, so one message that can never be stored fails every message beside
  it. When a batch that failed that way holds a message the pipeline is about to give up on
  (`last_attempt?`), it is run again in halves, and those in halves, until each failing message
  has failed alone. The others are stored. This repeats work the way a redelivery does, and
  processors are idempotent for that reason. It waits for the last attempt so that a failure no
  message caused is not multiplied by the size of every batch.

  A transient failure (`ServiceRadar.EventWriter.TransientFailure`) is never split: the messages
  are not at fault, and more, smaller writes would add to an overload.
  """

  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.TransientFailure
  alias ServiceRadar.EventWriter.TransientMessageError

  require Logger

  @type result ::
          {:ok, non_neg_integer()}
          | {:incomplete, non_neg_integer(), [{struct(), term()}]}
          | {:error, term()}

  @doc "Runs `processor` over `messages`. `last_attempt?` says whether another failure of a message ends it."
  @spec run(module(), [struct()], (struct() -> boolean())) :: result()
  def run(processor, messages, last_attempt?) when is_function(last_attempt?, 1) do
    case attempt(processor, messages) do
      {:error, reason} = failed ->
        if splittable?(messages, reason) and Enum.any?(messages, last_attempt?),
          do: processor |> run_halves(messages) |> result(),
          else: failed

      other ->
        other
    end
  end

  defp result({count, []}), do: {:ok, count}
  defp result({count, failures}), do: {:incomplete, count, failures}

  defp run_halves(processor, messages) do
    {left, right} = Enum.split(messages, div(length(messages), 2))
    {left_count, left_failures} = run_part(processor, left)
    {right_count, right_failures} = run_part(processor, right)
    {left_count + right_count, left_failures ++ right_failures}
  end

  defp run_part(processor, messages) do
    case attempt(processor, messages) do
      {:ok, count} ->
        {count, []}

      {:incomplete, count, failures} ->
        {count, failures}

      {:error, reason} ->
        if splittable?(messages, reason),
          do: run_halves(processor, messages),
          else: {0, Enum.map(messages, &{&1, reason})}
    end
  end

  defp splittable?([_, _ | _], %struct{})
       when struct in [TransientMessageError, EdgeRecordTransientError], do: false

  defp splittable?([_, _ | _], _reason), do: true
  defp splittable?(_messages, _reason), do: false

  defp attempt(processor, messages) do
    messages |> processor.process_batch() |> mark()
  catch
    kind, reason ->
      failure = kind |> crash_reason(reason, __STACKTRACE__) |> TransientFailure.mark()

      # A store that is down raises in every batch; the pipeline logs that, rate-limited.
      if !is_struct(failure, TransientMessageError),
        do: Logger.error(Exception.format(kind, reason, __STACKTRACE__))

      {:error, failure}
  end

  defp crash_reason(:error, reason, stacktrace),
    do: Exception.normalize(:error, reason, stacktrace)

  defp crash_reason(kind, reason, _stacktrace), do: {kind, reason}

  defp mark({:error, reason}), do: {:error, TransientFailure.mark(reason)}

  defp mark({:incomplete, count, failures}) do
    {:incomplete, count,
     Enum.map(failures, fn {message, reason} -> {message, TransientFailure.mark(reason)} end)}
  end

  defp mark(result), do: result
end
