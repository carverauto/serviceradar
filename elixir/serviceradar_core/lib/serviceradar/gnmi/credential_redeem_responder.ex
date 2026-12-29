defmodule ServiceRadar.Gnmi.CredentialRedeemResponder do
  @moduledoc """
  NATS request-reply responder for `serviceradar.control.gnmi.credentials.redeem`.

  Subscribes on the shared core NATS connection in queue group
  `"serviceradar-gnmi-credential-redeemer"` so enrolled gNMI collectors can
  redeem short-lived scoped `CredentialBrokerGrant` tokens into RAM without
  direct CNPG access.
  """

  use GenServer

  alias ServiceRadar.Gnmi.CredentialRedeemer
  alias ServiceRadar.NATS.Connection

  @subject "serviceradar.control.gnmi.credentials.redeem"
  @queue_group "serviceradar-gnmi-credential-redeemer"
  @retry_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Subject handled by this responder."
  @spec subject() :: String.t()
  def subject, do: @subject

  @impl true
  def init(_opts) do
    send(self(), :subscribe)
    {:ok, %{subscription: nil}}
  end

  @impl true
  def handle_info(:subscribe, state) do
    case subscribe_on_nats(state) do
      {:ok, new_state} ->
        {:noreply, new_state}

      {:error, _reason} ->
        Process.send_after(self(), :subscribe, @retry_ms)
        {:noreply, %{state | subscription: nil}}
    end
  end

  def handle_info({:msg, %{topic: @subject, body: body, reply_to: reply_to, gnat: conn}}, state)
      when is_binary(reply_to) and reply_to != "" do
    response = handle_payload(body)
    _ = Gnat.pub(conn, reply_to, Jason.encode!(response))
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc """
  Processes a raw JSON request payload and returns the JSON-serializable response map.
  """
  @spec handle_payload(binary(), keyword()) :: map()
  def handle_payload(body, opts \\ []) when is_binary(body) do
    redeem_fun = Keyword.get(opts, :redeem, &CredentialRedeemer.redeem/2)

    with {:ok, params} <- decode_params(body),
         {:ok, redeemed} <- redeem_fun.(params, opts) do
      Map.put(redeemed, "ok", true)
    else
      {:error, reason} ->
        %{"ok" => false, "error" => format_error(reason)}
    end
  end

  defp decode_params(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  defp subscribe_on_nats(%{subscription: {conn, _sid}} = state) do
    if Process.alive?(conn), do: {:ok, state}, else: do_subscribe()
  end

  defp subscribe_on_nats(_state), do: do_subscribe()

  defp do_subscribe do
    with {:ok, conn} <- Connection.get(),
         {:ok, sid} <- Gnat.sub(conn, self(), @subject, queue_group: @queue_group) do
      {:ok, %{subscription: {conn, sid}}}
    end
  end

  defp format_error({reason, detail}) when is_atom(reason), do: "#{reason}:#{detail}"
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(_), do: "redemption_failed"
end
