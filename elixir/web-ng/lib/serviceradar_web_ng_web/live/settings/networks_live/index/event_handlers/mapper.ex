defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.EventHandlers.Mapper do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Data
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Formatting
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperForms
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperParams
  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperPersistence

  alias ServiceRadar.NetworkDiscovery.MapperTargets

  @preview_limit 8

  def handle_event("preview_mapper_seeds", _params, socket) do
    scope = socket.assigns.current_scope

    if can_manage_networks?(scope) and socket.assigns.show_mapper_form in [:new_mapper_job, :edit_mapper_job] do
      fields = socket.assigns.mapper_form.source

      job = %{
        id: socket.assigns.mapper_job && socket.assigns.mapper_job.id,
        name: fields["name"],
        options: %{"seed_query" => fields["seed_query"]}
      }

      partition = String.trim(fields["partition"] || "")
      seeds = socket.assigns.mapper_seeds_text
      actor = Keyword.fetch!(Ash.Scope.to_opts(scope), :actor)
      ref = make_ref()

      {:noreply,
       socket
       |> clear_preview()
       |> assign(:mapper_seed_preview, {:loading, ref})
       |> start_async({:mapper_seed_preview, ref}, fn ->
         preview(job, seeds, partition, actor)
       end)}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to preview discovery targets")}
    end
  end

  def handle_event("save_mapper_job", params, socket) do
    scope = socket.assigns.current_scope
    job_params = normalize_mapper_job_params(Map.get(params, "mapper_job", %{}))
    seeds = parse_seeds_text(Map.get(params, "seeds", ""))
    unifi_params = normalize_unifi_params(Map.get(params, "unifi", %{}))
    mikrotik_params = normalize_mikrotik_params(Map.get(params, "mikrotik", %{}))

    case save_mapper_job(
           socket.assigns.mapper_job,
           job_params,
           seeds,
           unifi_params,
           mikrotik_params,
           scope
         ) do
      {:ok, _job} ->
        {:noreply,
         socket
         |> assign(:mapper_jobs, load_mapper_jobs(scope))
         |> put_flash(:info, "Discovery job saved")
         |> push_navigate(to: ~p"/settings/networks/discovery")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save discovery job: #{format_mapper_save_error(reason)}")}
    end
  end

  def handle_event("mapper_form_change", params, socket) do
    # Update the form with changed values to trigger conditional rendering
    job_params = Map.get(params, "mapper_job", %{})
    seeds_text = Map.get(params, "seeds", socket.assigns.mapper_seeds_text)

    # Merge changed params into existing form
    current_form_data = socket.assigns.mapper_form.source
    updated_form_data = Map.merge(current_form_data, job_params)
    updated_form = to_form(updated_form_data, as: :mapper_job)

    unifi =
      socket.assigns.mapper_unifi_form.source
      |> Map.merge(normalize_unifi_params(Map.get(params, "unifi", %{})))
      |> to_form(as: :unifi)

    mikrotik =
      build_mikrotik_fields_from_params(
        Map.get(socket.assigns, :mapper_mikrotik, empty_mikrotik_fields()),
        Map.get(params, "mikrotik", %{})
      )

    {:noreply,
     socket
     |> clear_preview()
     |> assign(:mapper_form, updated_form)
     |> assign(:mapper_unifi_form, unifi)
     |> assign(:mapper_seeds_text, seeds_text)
     |> assign(:mapper_mikrotik, mikrotik)}
  end

  defp preview(_job, _seeds, "", _actor), do: {:error, "Enter a partition to preview targets."}

  defp preview(job, seeds, partition, actor) do
    # Count repeats in the preview even though storage accepts each literal once.
    manual = String.split(seeds, ~r/[\n,]+/, trim: true)

    with {:ok, result} <-
           MapperTargets.resolve(MapperTargets.query(job), manual, partition, actor: actor),
         :ok <- MapperTargets.check_run_size(job, result.seeds) do
      {:ok,
       result
       |> Map.drop([:seeds, :devices])
       |> Map.put(:total, length(result.seeds))
       |> Map.put(:sample, Enum.take(result.seeds, @preview_limit))}
    end
  end

  defp clear_preview(socket) do
    case socket.assigns.mapper_seed_preview do
      {:loading, ref} ->
        socket |> cancel_async({:mapper_seed_preview, ref}) |> assign(:mapper_seed_preview, nil)

      _ ->
        assign(socket, :mapper_seed_preview, nil)
    end
  end
end
