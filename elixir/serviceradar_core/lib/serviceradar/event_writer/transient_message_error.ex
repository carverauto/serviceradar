defmodule ServiceRadar.EventWriter.TransientMessageError do
  @moduledoc """
  The failure of a message for a reason that is not the message's fault, so a
  later delivery of the same bytes can succeed: a store that is unreachable,
  restarting or overloaded. `reason` is the processor's reason.

  `ServiceRadar.EventWriter.Pipeline` NAKs such a message with backoff, and
  never terminates it: it is redelivered until it is stored or its stream's own
  age or size limit removes it.
  """

  defexception [:reason]

  @impl true
  def message(%__MODULE__{reason: reason}),
    do: "message not stored yet: #{inspect(reason, limit: 8, printable_limit: 128)}"
end
