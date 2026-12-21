defmodule ServiceRadarWebNGWeb.Observability.ResourceDetail do
  @moduledoc """
  Request the resource projection on the single source read only. Keep it out
  of the original record, exports, rule drafts and side streams.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.ResourceContext.Reference
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  def inventory?(scope), do: EntityAccess.authorize("in:devices", scope) == :ok

  def read(entity, query, scope, run) do
    case Catalog.resource_context(entity, scope) do
      %{"version" => 1, "token" => token} ->
        case run.(query <> " " <> token, %{scope: scope}) do
          {:error, :unsupported_read_model} ->
            split(run.(query, %{scope: scope}), false)

          result ->
            split(result, true)
        end

      _ ->
        split(run.(query, %{scope: scope}), false)
    end
  end

  defp split({:ok, %{"results" => [row]} = response}, projected?) when is_map(row) do
    {context, source} = Map.pop(row, "resource_context")
    result = {:ok, %{response | "results" => [source]}}

    case context do
      %{"version" => 1} when projected? -> {result, context}
      _ -> {result, nil}
    end
  end

  defp split(result, _), do: {result, nil}

  attr(:context, :map, required: true)
  attr(:timezone, :string, required: true)

  def panel(assigns) do
    assigns = assign(assigns, :subject, subject(assigns.context))

    ~H"""
    <section
      id="resource-context"
      aria-label="Resource context"
      class="space-y-3 rounded-lg border border-sr-line p-4 text-sm"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h3 class="font-semibold">Current inventory</h3>
        <span class="text-xs text-sr-muted">
          Checked
          <.user_time id="resource-checked" value={@context["checked_at"]} timezone={@timezone} />
        </span>
      </div>
      <div class="flex flex-wrap gap-x-5 gap-y-2">
        <.device
          :if={@subject}
          label={if @subject["kind"] == "device", do: "Device", else: "Current guest"}
          device={@subject}
        />
        <.device label="Collection target" device={@context["collection_target"]} />
        <.device :if={@subject} label="Current host" device={@context["resident_host"]} />
      </div>
      <div :if={@subject} class="space-y-2">
        <p class="text-xs text-sr-muted">
          Identity observed
          <.user_time
            id="resource-identity"
            value={@context["identity_observed_at"]}
            timezone={@timezone}
          />.
          Placement and health at the time of the original observation may differ.
        </p>
        <p :if={is_boolean(@subject["available"])}>
          {if @subject["available"], do: "Available", else: "Unavailable"} at
          <.user_time id="resource-availability" value={@subject["observed_at"]} timezone={@timezone} />
        </p>
        <p :if={@subject["runtime"]}>
          Runtime {@subject["runtime"]} at
          <.user_time
            id="resource-runtime"
            value={@subject["runtime_observed_at"]}
            timezone={@timezone}
          />
        </p>
      </div>
      <p :if={!@subject}>{gap(@context["resolution"])}</p>
      <.family
        id="origin"
        label="Alerts originating from this event"
        data={get_in(@context, ["source_links", "alerts"])}
        timezone={@timezone}
      />
      <div :if={@subject && @context["evidence"]} class="space-y-2 border-t border-sr-line pt-3">
        <h4 class="font-semibold">Later observations for this device</h4>
        <p class="text-xs text-sr-muted">
          These records share the current device identity. A match alone cannot establish cause or service impact.
        </p>
        <.family
          :for={
            {key, label} <- [
              {"transitions", "Active probe changes"},
              {"alerts", "Same-device alerts"},
              {"anomaly_episodes", "Anomaly episodes"}
            ]
          }
          id={key}
          label={label}
          data={@context["evidence"][key]}
          timezone={@timezone}
        />
      </div>
    </section>
    """
  end

  defp subject(%{"resolution" => "resolved", "subject" => %{"uid" => uid} = subject}) do
    if Reference.device?(uid), do: subject
  end

  defp subject(_), do: nil

  defp gap("ambiguous"), do: "Conflicting matches prevent a unique device link."
  defp gap("stale"), do: "Inventory is too old to verify the current device."
  defp gap("incomplete"), do: "The inventory check could not finish."
  defp gap(_), do: "No verified device match for this observation."

  defp device(assigns) do
    ~H"""
    <span :if={Reference.device?(@device["uid"])} class="min-w-0">
      <span class="block text-xs text-sr-muted">{@label}</span>
      <.link navigate={~p"/devices/#{@device["uid"]}"} class="break-all font-mono text-xs underline">
        {@device["uid"]}
      </.link>
    </span>
    """
  end

  defp family(assigns) do
    ~H"""
    <div :if={@data} id={"resource-#{@id}"} class="space-y-1">
      <div class="flex flex-wrap items-baseline gap-x-2">
        <span class="font-medium">{@label}</span>
        <span class="text-xs text-sr-muted">{coverage(@data)}</span>
      </div>
      <div :if={@data["from_exclusive"]} class="text-xs text-sr-muted">
        After
        <.user_time id={"resource-#{@id}-from"} value={@data["from_exclusive"]} timezone={@timezone} />
        through
        <.user_time id={"resource-#{@id}-through"} value={@data["through"]} timezone={@timezone} />
      </div>
      <div :for={{item, index} <- Enum.with_index(@data["items"])} class="flex flex-wrap gap-x-3">
        <.user_time
          id={"resource-#{@id}-#{index}"}
          value={item["time"]}
          timezone={@timezone}
          style={:compact}
        />
        <span :if={@id == "transitions"}>
          {item["previous_state"] || "unknown"} → {item["state"]}
          <strong :if={item["conflict"]}>Conflicting reports</strong>
        </span>
        <.link
          :if={@id in ["alerts", "origin"] && Reference.uuid(item["id"])}
          navigate={~p"/alerts/#{item["id"]}"}
          class="underline"
        >
          Open alert
        </.link>
        <span :if={@id == "anomaly_episodes"} class="break-all font-mono text-xs">{item["id"]}</span>
      </div>
    </div>
    """
  end

  defp coverage(%{"coverage" => "complete", "items" => []}), do: "No matches in this check"
  defp coverage(%{"coverage" => "complete"}), do: "Complete"

  defp coverage(%{"coverage" => "partial"} = data) do
    reasons = Map.get(data, "reasons", [])

    notes =
      for {true, note} <- [
            {"conflict" in reasons, "conflicting probe reports"},
            {reasons != ["conflict"], "some records may be missing"}
          ],
          do: note

    Enum.join(["Partial results" | notes], " · ")
  end

  defp coverage(_), do: "Check unavailable"
end
