defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Channels do
  @moduledoc false
  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.OutboundMail
  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ChannelWrite
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads

  def blank_channel_form(providers) do
    provider = List.first(providers)

    %{
      mode: :new,
      id: nil,
      record: nil,
      provider: provider,
      params: %{
        "name" => "",
        "description" => "",
        "provider_id" => provider && to_string(provider.id),
        "execution_route" => "control_plane",
        "agent_uid" => "",
        "max_attempts" => to_string(provider_default(provider)),
        "rate_limit_per_minute" => "",
        "fallback_channel_id" => "",
        "fail_closed" => "false"
      },
      config_params: %{},
      warnings: [],
      mailer_warning: email_mailer_warning(provider)
    }
  end

  def channel_form(channel, providers) do
    provider = Enum.find(providers, &(to_string(&1.id) == to_string(channel.provider_id)))

    %{
      mode: :edit,
      id: to_string(channel.id),
      record: channel,
      provider: provider || channel.provider,
      params: %{
        "id" => to_string(channel.id),
        "name" => channel.name || "",
        "description" => channel.description || "",
        "provider_id" => to_string(channel.provider_id),
        "execution_route" => to_string(channel.execution_route),
        "agent_uid" => channel.agent_uid || "",
        "max_attempts" => to_string(channel.max_attempts),
        "rate_limit_per_minute" => Form.stringify(channel.rate_limit_per_minute),
        "fallback_channel_id" => Form.stringify(channel.fallback_channel_id),
        "fail_closed" => to_string(channel.fail_closed)
      },
      # Only the public part of `secret_refs` reaches the form. A stored secret
      # renders as an empty password input with a "leave blank to keep" hint; the
      # resolved value never enters assigns or the DOM.
      config_params: Map.merge(channel.config || %{}, SecretRefs.public_params(channel.secret_refs || %{})),
      warnings: [],
      mailer_warning: email_mailer_warning(provider || channel.provider)
    }
  end

  def merge_channel_form(nil, params, config, socket) do
    merge_channel_form(blank_channel_form(socket.assigns.providers), params, config, socket)
  end

  def merge_channel_form(form, params, config, socket) do
    provider =
      Enum.find(socket.assigns.providers, &(to_string(&1.id) == to_string(params["provider_id"]))) ||
        form[:provider]

    merged_params = Map.merge(form.params, params)

    form
    |> Map.put(:params, merged_params)
    |> Map.put(:provider, provider)
    |> Map.put(
      :config_params,
      form.config_params
      |> Kernel.||(%{})
      |> Map.merge(drop_unused_config_keys(config || %{}))
    )
    |> Map.put(:warnings, channel_warnings(merged_params, socket.assigns.channel_index))
    |> Map.put(:mailer_warning, email_mailer_warning(provider))
  end

  defp email_mailer_warning(provider) when is_map(provider) do
    key = Map.get(provider, :provider_key) || Map.get(provider, "provider_key")

    if to_string(key || "") == "email" do
      case OutboundMail.diagnose() do
        :ok -> nil
        {:error, {_class, message}} -> message
      end
    end
  end

  defp email_mailer_warning(_provider), do: nil

  # Failover problems are surfaced before save, not after a delivery fails.
  defp channel_warnings(params, index) do
    fallback_id = Form.blank_to_nil(params["fallback_channel_id"])
    fail_closed? = Form.truthy?(params["fail_closed"])
    fallback = fallback_id && Map.get(index, fallback_id)

    []
    |> add_if(
      fail_closed? and not is_nil(fallback_id),
      "Fail closed is set, so the selected failover channel will never be used. Clear one of the two."
    )
    |> add_if(
      not is_nil(fallback_id) and is_nil(fallback),
      "The selected failover channel is not readable, so failover cannot be verified."
    )
    |> add_if(
      match?(%{enabled: false}, fallback),
      "The selected failover channel is disabled, so a failover to it would be recorded as suppressed with reason channel disabled."
    )
    |> add_if(
      cycles?(params["id"], fallback, index),
      "The selected failover channel points back at this channel, which is a cycle. Failover is one hop and would dead-end."
    )
  end

  defp cycles?(nil, _fallback, _index), do: false
  defp cycles?(_id, nil, _index), do: false

  defp cycles?(id, %{fallback_channel_id: target}, _index) when not is_nil(target) do
    to_string(target) == to_string(id)
  end

  defp cycles?(_id, _fallback, _index), do: false

  defp add_if(list, true, message), do: list ++ [message]
  defp add_if(list, _false, _message), do: list

  def split_config(form) do
    schema = provider_schema(form[:provider])
    secret_fields = SecretRefs.secret_ref_fields(schema)
    select_keys = Enum.map(secret_fields, &SecretRefs.credential_select_key/1)
    keys = secret_fields ++ select_keys

    {secrets, config} =
      form
      |> Map.get(:config_params, %{})
      |> drop_unused_config_keys()
      |> Enum.split_with(fn {key, _value} -> to_string(key) in keys end)

    {normalize_channel_config(schema, Map.new(config)), Map.new(secrets)}
  end

  # A test send needs plaintext for a secret the operator just typed, and the
  # stored `secretref:` handle for one they left alone. Passing both lets the
  # transport resolve whichever applies, and the plaintext is handed straight to
  # `Request.secrets` without ever entering socket assigns.
  def test_payload(form) do
    schema = provider_schema(form[:provider])
    secret_fields = SecretRefs.secret_ref_fields(schema)
    params = Map.get(form, :config_params, %{})

    secrets =
      secret_fields
      |> Enum.flat_map(fn field ->
        case Form.blank_to_nil(Map.get(params, field)) do
          nil -> []
          value -> if SecretRefs.secret_ref?(value), do: [], else: [{field, value}]
        end
      end)
      |> Map.new()

    # The typed plaintext is carried in `secrets` only. It is dropped from the
    # config document so a transport that logs or summarises its configuration
    # cannot echo a credential the operator just typed.
    config =
      params
      |> Map.drop(Enum.map(secret_fields, &SecretRefs.credential_select_key/1))
      |> Map.drop(Map.keys(secrets))
      |> then(&normalize_channel_config(schema, &1))

    {config, secrets}
  end

  defp normalize_channel_config(schema, config) when is_map(schema) and is_map(config) do
    ConfigSchema.normalize_params(schema, config)
  end

  defp normalize_channel_config(_schema, _config), do: %{}

  # Resolved through the same runtime contract mechanism the form renders from
  # (tasks 3.5.4). Secret-field detection and the test-send payload MUST see the
  # schema the operator actually filled in: reading the stored copy here while
  # the form rendered the package's would classify a package-declared secret as
  # ordinary configuration and put a credential in `config`.
  defp provider_schema(provider), do: Contracts.config_schema(provider)

  defp provider_default(%{default_max_attempts: value}) when is_integer(value), do: value
  defp provider_default(_provider), do: 3

  def save_channel(scope, %{mode: :new}, attrs, provider_id) do
    ChannelWrite.run(scope, fn ->
      NotificationChannel
      |> Ash.Changeset.for_create(:create, Map.put(attrs, :provider_id, Form.blank_to_nil(provider_id)), scope: scope)
      |> Ash.create()
    end)
  end

  def save_channel(scope, %{record: record}, attrs, _provider_id) when not is_nil(record) do
    ChannelWrite.run(scope, fn ->
      record
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> Ash.update()
    end)
  end

  def save_channel(_scope, _form, _attrs, _provider_id), do: {:error, :no_channel}

  def toggle_channel(socket, id, action, message) do
    scope = socket.assigns.current_scope

    with channel when not is_nil(channel) <- Reads.fetch_channel(scope, id),
         {:ok, _updated} <- apply_channel_toggle(scope, channel, action) do
      {:noreply,
       socket
       |> put_flash(:info, message)
       |> assign(:confirmation, nil)
       |> Loading.do_load_tab("channels")}
    else
      nil ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, "Channel unavailable.")}

      {:error, _rejection, rejection_message} ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, rejection_message)}

      {:error, reason} ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, Form.error_message(reason))}
    end
  end

  defp apply_channel_toggle(scope, channel, :enable) do
    ChannelWrite.run(scope, fn -> update_channel_state(scope, channel, :enable) end)
  end

  defp apply_channel_toggle(scope, channel, :disable), do: update_channel_state(scope, channel, :disable)

  defp update_channel_state(scope, channel, action) do
    channel |> Ash.Changeset.for_update(action, %{}, scope: scope) |> Ash.update()
  end

  defp drop_unused_config_keys(params) when is_map(params) do
    params
    |> Enum.reject(fn {key, _value} ->
      key |> to_string() |> String.starts_with?("_unused_")
    end)
    |> Map.new()
  end

  defp drop_unused_config_keys(_params), do: %{}
end
