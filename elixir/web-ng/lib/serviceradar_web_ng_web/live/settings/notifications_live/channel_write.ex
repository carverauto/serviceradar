defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.ChannelWrite do
  @moduledoc """
  The one write boundary for a notification channel that will deliver: create,
  update and enable, from the JSON API and the settings LiveView alike.

  The write runs in a transaction, and the written channel's effective
  configuration is then judged by the outbound URL policy and by its transport's
  own rules. A rejection rolls the write back, so a channel that cannot deliver
  is never stored as deliverable. Disabling a channel does not pass through here.
  """

  alias ServiceRadar.Notifications.Transports.ChannelCredentials
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadar.Repo
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  @type rejection :: :outbound_url_refused | :invalid_configuration

  @doc """
  Runs `write` (returning `{:ok, channel}` or `{:error, reason}`) and keeps its
  result only when the written channel passes both checks. A rejected channel
  comes back as `{:error, rejection, message}`.
  """
  @spec run(term(), (-> {:ok, struct()} | {:error, term()})) ::
          {:ok, struct()} | {:error, rejection(), String.t()} | {:error, term()}
  def run(scope, write) when is_function(write, 0) do
    fn ->
      with {:ok, written} <- write.(),
           {:ok, channel} <- Ash.load(written, [:provider], scope: scope),
           :ok <- validate_destination(channel, channel.provider),
           :ok <- validate_configuration(channel, channel.provider) do
        channel
      else
        {:error, tag, message} -> Repo.rollback({:rejected, tag, message})
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, channel} -> {:ok, channel}
      {:error, {:rejected, tag, message}} -> {:error, tag, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_configuration(channel, provider) do
    case TestSend.validate_saved_configuration(
           provider,
           channel.config || %{},
           channel.secret_refs || %{},
           channel.execution_route
         ) do
      :ok -> :ok
      {:error, message} -> {:error, :invalid_configuration, message}
    end
  end

  defp validate_destination(channel, provider) do
    case TestSend.validate_saved_destination(provider, channel.config || %{}, destination_secrets(channel, provider)) do
      :ok -> :ok
      {:error, message} -> {:error, :outbound_url_refused, message}
    end
  end

  defp destination_secrets(%{execution_route: :control_plane} = channel, provider) do
    opts = [
      broker_opts: ChannelCredentials.broker_opts(channel.id),
      grant_issuer: &ChannelCredentials.issue_grant(&1, channel.id, to_string(provider.provider_key))
    ]

    case SecretRefs.resolve_runtime_params(Contracts.config_schema(provider), channel.secret_refs || %{}, opts) do
      {:ok, resolved} -> resolved
      {:error, _errors} -> %{}
    end
  end

  defp destination_secrets(_channel, _provider), do: %{}
end
