defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.EditorEvents do
  @moduledoc """
  Channel, routing, escalation, silence and provider actions. The LiveView
  authorizes the event and refreshes the socket scope before dispatching here.
  """

  import Phoenix.Component
  import Phoenix.LiveView

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Channels
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Loading
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Policies
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Providers
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Reads
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Routes
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Silences
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderVersions
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  def handle_authorized("new_channel", _params, socket) do
    {:noreply,
     socket
     |> assign(:channel_form, Channels.blank_channel_form(socket.assigns.providers))
     |> assign(:test_result, nil)}
  end

  def handle_authorized("edit_channel", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Reads.fetch_channel(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "That channel is not available.")}

      channel ->
        {:noreply,
         socket
         |> assign(:channel_form, Channels.channel_form(channel, socket.assigns.providers))
         |> assign(:test_result, nil)}
    end
  end

  def handle_authorized("cancel_channel_form", _params, socket) do
    {:noreply, socket |> assign(:channel_form, nil) |> assign(:test_result, nil)}
  end

  def handle_authorized("validate_channel", %{"channel" => params} = raw, socket) do
    form = Channels.merge_channel_form(socket.assigns.channel_form, params, raw["config"], socket)
    {:noreply, assign(socket, :channel_form, form)}
  end

  def handle_authorized("save_channel", %{"channel" => params} = raw, socket) do
    scope = socket.assigns.current_scope
    form = Channels.merge_channel_form(socket.assigns.channel_form, params, raw["config"], socket)
    {config, secret_refs} = Channels.split_config(form)

    attrs =
      Form.put_if(
        %{
          name: Form.blank_to_nil(params["name"]),
          description: Form.blank_to_nil(params["description"]),
          execution_route: Form.blank_to_nil(params["execution_route"]),
          agent_uid: Form.blank_to_nil(params["agent_uid"]),
          fallback_channel_id: Form.blank_to_nil(params["fallback_channel_id"]),
          fail_closed: Form.truthy?(params["fail_closed"]),
          rate_limit_per_minute: Form.integer_or_nil(params["rate_limit_per_minute"]),
          config: config,
          secret_refs: secret_refs
        },
        :max_attempts,
        Form.integer_or_nil(params["max_attempts"])
      )

    case Channels.save_channel(scope, form, attrs, params["provider_id"]) do
      {:ok, _channel} ->
        {:noreply,
         socket
         |> put_flash(:info, "Channel saved")
         |> assign(:channel_form, nil)
         |> assign(:test_result, nil)
         |> Loading.do_load_tab("channels")}

      {:error, _rejection, message} ->
        {:noreply, put_flash(socket, :error, "Could not save the channel: #{message}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not save the channel: #{Form.error_message(reason)}")}
    end
  end

  def handle_authorized("confirm_disable_channel", %{"id" => id}, socket) do
    case Map.get(socket.assigns.channel_index, to_string(id)) do
      nil ->
        {:noreply, socket}

      channel ->
        {:noreply,
         assign(socket, :confirmation, %{
           title: "Disable #{channel.name}?",
           message:
             "The channel stops delivering and its delivery history is preserved. Routing to it will record deliveries with suppression reason channel disabled rather than dropping them silently.",
           event: "disable_channel",
           confirm_label: "Disable channel",
           id: to_string(id),
           items: []
         })}
    end
  end

  def handle_authorized("disable_channel", %{"id" => id}, socket) do
    Channels.toggle_channel(socket, id, :disable, "Channel disabled")
  end

  def handle_authorized("enable_channel", %{"id" => id}, socket) do
    Channels.toggle_channel(socket, id, :enable, "Channel enabled")
  end

  def handle_authorized("dismiss_confirmation", _params, socket) do
    {:noreply, assign(socket, :confirmation, nil)}
  end

  def handle_authorized("test_channel", _params, socket) do
    case socket.assigns.channel_form do
      nil ->
        {:noreply, socket}

      form ->
        {config, secrets} = Channels.test_payload(form)

        result =
          case TestSend.run(form[:provider], config, secrets) do
            {:ok, outcome} -> outcome
            {:error, outcome} -> outcome
          end

        {:noreply, assign(socket, :test_result, result)}
    end
  end

  def handle_authorized("new_route", _params, socket) do
    {:noreply, assign(socket, :route_form, Routes.blank_route_form())}
  end

  def handle_authorized("edit_route", %{"id" => id}, socket) do
    case Reads.fetch_route(socket.assigns.current_scope, id) do
      nil -> {:noreply, put_flash(socket, :error, "That route is not available.")}
      route -> {:noreply, assign(socket, :route_form, Routes.route_form(route))}
    end
  end

  def handle_authorized("cancel_route_form", _params, socket) do
    {:noreply, socket |> assign(:route_form, nil) |> assign(:preview, nil)}
  end

  def handle_authorized("validate_route", %{"route" => params}, socket) do
    {:noreply, assign(socket, :route_form, Routes.merge_route_form(socket.assigns.route_form, params))}
  end

  def handle_authorized("save_route", %{"route" => params}, socket) do
    form = Routes.merge_route_form(socket.assigns.route_form, params)

    case Predicate.to_document(form.params["combinator"], form.rows) do
      {:ok, document} ->
        attrs = Routes.route_attrs(form.params, document)

        case Routes.save_route(socket.assigns.current_scope, form, attrs) do
          {:ok, _route} ->
            {:noreply,
             socket
             |> put_flash(:info, "Route saved")
             |> assign(:route_form, nil)
             |> Loading.do_load_tab("routes")}

          {:error, reason} ->
            {:noreply, assign(socket, :route_form, Map.put(form, :error, Form.error_message(reason)))}
        end

      {:error, reason} ->
        {:noreply, assign(socket, :route_form, Map.put(form, :error, Form.predicate_error(reason)))}
    end
  end

  def handle_authorized("toggle_route", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with route when not is_nil(route) <- Reads.fetch_route(scope, id),
         action = if(route.enabled, do: :disable, else: :enable),
         {:ok, _updated} <-
           route |> Ash.Changeset.for_update(action, %{}, scope: scope) |> Ash.update() do
      {:noreply, socket |> put_flash(:info, "Route updated") |> Loading.do_load_tab("routes")}
    else
      nil -> {:noreply, put_flash(socket, :error, "That route is not available.")}
      {:error, reason} -> {:noreply, put_flash(socket, :error, Form.error_message(reason))}
    end
  end

  def handle_authorized("move_route", %{"id" => id, "direction" => direction}, socket) when direction in ["up", "down"] do
    scope = socket.assigns.current_scope
    step = if direction == "up", do: -10, else: 10

    with route when not is_nil(route) <- Reads.fetch_route(scope, id),
         priority = max(route.priority + step, 0),
         {:ok, _updated} <-
           route
           |> Ash.Changeset.for_update(:update, %{priority: priority}, scope: scope)
           |> Ash.update() do
      {:noreply, Loading.do_load_tab(socket, "routes")}
    else
      nil -> {:noreply, put_flash(socket, :error, "That route is not available.")}
      {:error, reason} -> {:noreply, put_flash(socket, :error, Form.error_message(reason))}
    end
  end

  def handle_authorized("move_route", _params, socket), do: {:noreply, socket}

  def handle_authorized("add_predicate_row", _params, socket) do
    {:noreply, Form.update_rows(socket, &(&1 ++ [Predicate.blank_row()]))}
  end

  def handle_authorized("remove_predicate_row", %{"index" => index}, socket) do
    position = Form.integer_or_nil(index)

    {:noreply,
     Form.update_rows(socket, fn rows ->
       if is_nil(position), do: rows, else: List.delete_at(rows, position)
     end)}
  end

  def handle_authorized("preview_routing", _params, socket) do
    {:noreply, assign(socket, :preview, Routes.routing_preview(socket))}
  end

  def handle_authorized("new_policy", _params, socket) do
    {:noreply, assign(socket, :policy_form, Policies.blank_policy_form())}
  end

  def handle_authorized("edit_policy", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.policies, &(to_string(&1.id) == to_string(id))) do
      nil -> {:noreply, put_flash(socket, :error, "That policy is not available.")}
      policy -> {:noreply, assign(socket, :policy_form, Policies.policy_form(policy))}
    end
  end

  def handle_authorized("cancel_policy_form", _params, socket) do
    {:noreply, assign(socket, :policy_form, nil)}
  end

  def handle_authorized("validate_policy", %{"policy" => params}, socket) do
    form = Policies.merge_policy_form(socket.assigns.policy_form, params)

    {:noreply, assign(socket, :policy_form, Policies.with_policy_warning(form, socket.assigns.channel_index))}
  end

  def handle_authorized("save_policy", %{"policy" => params}, socket) do
    form = Policies.merge_policy_form(socket.assigns.policy_form, params)

    cond do
      form.steps == [] ->
        {:noreply, assign(socket, :policy_form, Map.put(form, :error, "A policy needs at least one step."))}

      Enum.any?(form.steps, &((&1["channel_ids"] || []) == [])) ->
        {:noreply,
         assign(
           socket,
           :policy_form,
           Map.put(form, :error, "Step #{Policies.empty_step_number(form.steps)} names no channel.")
         )}

      true ->
        Policies.save_policy_and_steps(socket, form)
    end
  end

  def handle_authorized("add_step", _params, socket) do
    {:noreply, Policies.update_steps(socket, &(&1 ++ [Policies.blank_step(length(&1))]))}
  end

  def handle_authorized("remove_step", %{"index" => index}, socket) do
    position = Form.integer_or_nil(index)

    {:noreply,
     Policies.update_steps(socket, fn steps ->
       if is_nil(position), do: steps, else: List.delete_at(steps, position)
     end)}
  end

  def handle_authorized("move_step", %{"index" => index, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    position = Form.integer_or_nil(index)
    {:noreply, Policies.update_steps(socket, &Policies.move(&1, position, direction))}
  end

  def handle_authorized("move_step", _params, socket), do: {:noreply, socket}

  def handle_authorized("new_silence", _params, socket) do
    {:noreply, assign(socket, :silence_form, Silences.blank_silence_form())}
  end

  def handle_authorized("edit_silence", %{"id" => id}, socket) do
    case Reads.fetch_silence(socket.assigns.current_scope, id) do
      nil -> {:noreply, put_flash(socket, :error, "That silence is not available.")}
      silence -> {:noreply, assign(socket, :silence_form, Silences.silence_form(silence))}
    end
  end

  def handle_authorized("cancel_silence_form", _params, socket) do
    {:noreply, assign(socket, :silence_form, nil)}
  end

  def handle_authorized("validate_silence", %{"silence" => params}, socket) do
    form = Silences.merge_silence_form(socket.assigns.silence_form, params)

    {:noreply, assign(socket, :silence_form, Silences.with_blast_radius(form, socket.assigns.current_scope))}
  end

  def handle_authorized("save_silence", %{"silence" => params}, socket) do
    form = Silences.merge_silence_form(socket.assigns.silence_form, params)

    with {:ok, matchers} <- Predicate.to_document(form.params["combinator"], form.rows),
         {:ok, attrs} <- Silences.silence_attrs(form.params, matchers, socket.assigns.current_scope),
         {:ok, _silence} <- Silences.save_silence(socket.assigns.current_scope, form, attrs) do
      {:noreply,
       socket
       |> put_flash(:info, "Silence saved")
       |> assign(:silence_form, nil)
       |> Loading.do_load_tab("silences")}
    else
      {:error, reason} ->
        {:noreply, assign(socket, :silence_form, Map.put(form, :error, Silences.silence_error(reason)))}
    end
  end

  def handle_authorized("confirm_cancel_silence", %{"id" => id}, socket) do
    {:noreply,
     assign(socket, :confirmation, %{
       title: "Cancel this silence?",
       message:
         "Suppression stops on the next dispatch evaluation. The silence stays listed as cancelled so the audit trail survives.",
       event: "cancel_silence",
       confirm_label: "Cancel silence",
       id: to_string(id),
       items: []
     })}
  end

  def handle_authorized("cancel_silence", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with silence when not is_nil(silence) <- Reads.fetch_silence(scope, id),
         {:ok, _cancelled} <-
           silence |> Ash.Changeset.for_update(:cancel, %{}, scope: scope) |> Ash.update() do
      {:noreply,
       socket
       |> put_flash(:info, "Silence cancelled")
       |> assign(:confirmation, nil)
       |> Loading.do_load_tab("silences")}
    else
      nil ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, "Silence unavailable.")}

      {:error, reason} ->
        {:noreply, socket |> assign(:confirmation, nil) |> put_flash(:error, Form.error_message(reason))}
    end
  end

  def handle_authorized("confirm_disable_provider", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    affected = Providers.channels_for_provider(scope, id)

    {:noreply,
     assign(socket, :confirmation, %{
       title: "Disable this provider?",
       message:
         "These channels become unusable and their deliveries will be recorded with suppression reason channel disabled:",
       event: "disable_provider",
       confirm_label: "Disable provider",
       id: to_string(id),
       items: Enum.map(affected, & &1.name)
     })}
  end

  def handle_authorized("disable_provider", %{"id" => id}, socket) do
    Providers.toggle_provider(socket, id, :disable, "Provider disabled")
  end

  def handle_authorized("enable_provider", %{"id" => id}, socket) do
    Providers.toggle_provider(socket, id, :activate, "Provider activated")
  end

  def handle_authorized("new_provider_upload", _params, socket) do
    {:noreply,
     socket
     |> assign(:provider_upload, ProviderUpload.blank_form())
     |> assign(:provider_versions, nil)}
  end

  def handle_authorized("replace_provider_definition", %{"id" => id}, socket) do
    Providers.with_declarative_provider(socket, id, fn provider ->
      {:noreply, assign(socket, :provider_upload, ProviderUpload.form_for(provider))}
    end)
  end

  def handle_authorized("cancel_provider_upload", _params, socket) do
    {:noreply, assign(socket, :provider_upload, nil)}
  end

  def handle_authorized("validate_provider_upload", %{"provider" => params}, socket) do
    {:noreply, assign(socket, :provider_upload, Providers.upload_form(socket, params))}
  end

  def handle_authorized("save_provider_upload", %{"provider" => params}, socket) do
    form = Providers.upload_form(socket, params)

    case form.definition do
      nil -> {:noreply, assign(socket, :provider_upload, Providers.nothing_to_save(form))}
      definition -> Providers.save_definition(socket, form, definition)
    end
  end

  def handle_authorized("show_provider_versions", %{"id" => id}, socket) do
    Providers.with_declarative_provider(socket, id, fn provider ->
      {:noreply, assign(socket, :provider_versions, Providers.version_panel(socket, provider))}
    end)
  end

  def handle_authorized("close_provider_versions", _params, socket) do
    {:noreply, assign(socket, :provider_versions, nil)}
  end

  def handle_authorized("confirm_rollback_provider", %{"id" => id, "version" => version}, socket) do
    Providers.with_declarative_provider(socket, id, fn provider ->
      panel = Providers.version_panel(socket, provider)

      case panel.entries |> ProviderVersions.supersedable() |> ProviderVersions.find(Form.integer_or_nil(version)) do
        nil ->
          {:noreply, put_flash(socket, :error, "That provider version is not available.")}

        entry ->
          {:noreply,
           socket
           |> assign(:provider_versions, panel)
           |> assign(:confirmation, Providers.rollback_confirmation(provider, entry, panel.channels))}
      end
    end)
  end

  def handle_authorized("rollback_provider", %{"id" => id, "version" => version}, socket) do
    Providers.with_declarative_provider(socket, id, fn provider ->
      Providers.roll_back(socket, provider, Form.integer_or_nil(version))
    end)
  end

  def handle_authorized(_event, _params, socket), do: {:noreply, socket}
end
