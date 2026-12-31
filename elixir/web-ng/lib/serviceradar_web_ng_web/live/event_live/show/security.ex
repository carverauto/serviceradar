defmodule ServiceRadarWebNGWeb.EventLive.Show.Security do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation

  attr(:event, :map, required: true)

  def falco_runtime_summary(assigns) do
    diagnostics = Payload.falco_diagnostics(assigns.event)

    assigns =
      assigns
      |> assign(:diagnostics, diagnostics)
      |> assign(:rule, diagnostic_value(diagnostics, ["rule"]))
      |> assign(:host, diagnostic_value(diagnostics, ["host"]))
      |> assign(:process, diagnostic_value(diagnostics, ["process"]))
      |> assign(:parent_process, diagnostic_value(diagnostics, ["parent_process"]))
      |> assign(:user, diagnostic_value(diagnostics, ["user"]))
      |> assign(:container, diagnostic_value(diagnostics, ["container"]))
      |> assign(:kubernetes, diagnostic_value(diagnostics, ["kubernetes"]))
      |> assign(:attribution, diagnostic_value(diagnostics, ["attribution"]))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-rose-500/25 bg-rose-500/5 shadow-sr-surface">
      <div class="flex items-start justify-between gap-4 border-b border-rose-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-rose-600 dark:text-rose-400 block mb-1">
            Falco runtime event
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {diagnostic_value(@rule, ["name"]) || Map.get(@event, "message") || "Falco rule matched"}
          </h2>
        </div>
        <Presentation.severity_badge value={
          diagnostic_value(@rule, ["priority"]) || Map.get(@event, "severity")
        } />
      </div>

      <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
        <.diagnostic_fact label="Rule" value={diagnostic_value(@rule, ["name"])} />
        <.diagnostic_fact label="Host" value={diagnostic_value(@host, ["name"])} mono />
        <.diagnostic_fact label="Process" value={diagnostic_value(@process, ["name"])} />
        <.diagnostic_fact label="Parent" value={diagnostic_value(@parent_process, ["name"])} />
        <.diagnostic_fact label="Command" value={diagnostic_value(@process, ["command"])} mono />
        <.diagnostic_fact label="Working Dir" value={diagnostic_value(@process, ["cwd"])} mono />
        <.diagnostic_fact label="Executable" value={diagnostic_value(@process, ["executable"])} mono />
        <.diagnostic_fact
          label="Executable Flags"
          value={diagnostic_value(@process, ["executable_flags"])}
          mono
        />
        <.diagnostic_fact label="User" value={diagnostic_value(@user, ["name"])} />
        <.diagnostic_fact label="Container" value={container_display(@container)} mono />
        <.diagnostic_fact label="Image" value={image_display(@container)} mono />
        <.diagnostic_fact
          label="Kubernetes Namespace"
          value={diagnostic_value(@kubernetes, ["namespace"])}
        />
        <.diagnostic_fact label="Kubernetes Pod" value={diagnostic_value(@kubernetes, ["pod"])} />
        <.diagnostic_fact
          label="Attribution"
          value={attribution_display(@attribution)}
        />
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:mono, :boolean, default: false)

  defp diagnostic_fact(assigns) do
    ~H"""
    <div class="min-w-0">
      <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted block mb-1">
        {@label}
      </span>
      <span class={[
        "text-sm break-words text-sr-ink",
        if(@mono, do: "font-mono", else: nil),
        if(Presentation.blank?(@value), do: "text-sr-muted", else: nil)
      ]}>
        {display_diagnostic_value(@value)}
      </span>
    </div>
    """
  end

  attr(:event, :map, required: true)

  def waf_finding_summary(assigns) do
    assigns =
      assigns
      |> assign(:waf, Payload.waf_payload(assigns.event))
      |> assign(:src_ip, Payload.waf_src_ip(assigns.event))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-rose-500/25 bg-rose-500/5 shadow-sr-surface">
      <div class="flex items-start justify-between gap-4 border-b border-rose-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-rose-600 dark:text-rose-400 block mb-1">
            WAF finding
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {Payload.waf_value(@waf, "rule_message") || Map.get(@event, "message") ||
              "Coraza rule matched"}
          </h2>
        </div>
        <Presentation.severity_badge value={
          Payload.waf_value(@waf, "rule_severity") || Map.get(@event, "severity")
        } />
      </div>

      <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
        <.waf_fact label="Client IP" value={@src_ip} mono />
        <.waf_fact label="Rule ID" value={Payload.waf_value(@waf, "rule_id")} mono />
        <.waf_fact label="Request Path" value={Payload.waf_value(@waf, "request_path")} mono />
        <.waf_fact label="Request ID" value={Payload.waf_value(@waf, "request_id")} mono />
        <.waf_fact label="Policy" value={Payload.waf_value(@waf, "waf_policy")} />
        <.waf_fact label="Source" value={Payload.waf_value(@waf, "source")} />
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:mono, :boolean, default: false)

  defp waf_fact(assigns) do
    ~H"""
    <div class="min-w-0">
      <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted block mb-1">
        {@label}
      </span>
      <span class={[
        "text-sm break-words text-sr-ink",
        if(@mono, do: "font-mono", else: nil),
        if(Presentation.blank?(@value), do: "text-sr-muted", else: nil)
      ]}>
        {Presentation.display_value(@value)}
      </span>
    </div>
    """
  end

  defp display_diagnostic_value(value) when value in [nil, ""], do: "—"
  defp display_diagnostic_value(value) when is_binary(value), do: value
  defp display_diagnostic_value(value) when is_boolean(value), do: to_string(value)
  defp display_diagnostic_value(value) when is_number(value), do: to_string(value)

  defp display_diagnostic_value(value) when is_list(value) do
    Enum.map_join(value, ", ", &display_diagnostic_value/1)
  end

  defp display_diagnostic_value(value) when is_map(value) do
    Enum.map_join(value, ", ", fn {key, item} ->
      "#{Presentation.field_label(to_string(key))}: #{display_diagnostic_value(item)}"
    end)
  end

  defp container_display(container) when is_map(container) do
    diagnostic_value(container, ["name"]) || diagnostic_value(container, ["id"])
  end

  defp container_display(_), do: nil

  defp image_display(container) when is_map(container) do
    repository = diagnostic_value(container, ["image_repository"])
    tag = diagnostic_value(container, ["image_tag"])

    cond do
      is_binary(repository) and is_binary(tag) -> "#{repository}:#{tag}"
      is_binary(repository) -> repository
      true -> diagnostic_value(container, ["image"])
    end
  end

  defp image_display(_), do: nil

  defp attribution_display(attribution) when is_map(attribution) do
    status = diagnostic_value(attribution, ["status"])
    missing = diagnostic_value(attribution, ["missing"])

    case {status, missing} do
      {nil, _} -> nil
      {value, []} -> value
      {value, nil} -> value
      {value, missing_values} -> "#{value} (missing #{display_diagnostic_value(missing_values)})"
    end
  end

  defp attribution_display(_), do: nil

  defp diagnostic_value(data, [key]) when is_map(data), do: Map.get(data, key) || Map.get(data, diagnostic_atom_key(key))

  defp diagnostic_value(data, [key | rest]) when is_map(data) do
    case diagnostic_value(data, [key]) do
      %{} = nested -> diagnostic_value(nested, rest)
      _ -> nil
    end
  end

  defp diagnostic_value(_, _), do: nil

  defp diagnostic_atom_key("rule"), do: :rule
  defp diagnostic_atom_key("host"), do: :host
  defp diagnostic_atom_key("process"), do: :process
  defp diagnostic_atom_key("parent_process"), do: :parent_process
  defp diagnostic_atom_key("user"), do: :user
  defp diagnostic_atom_key("container"), do: :container
  defp diagnostic_atom_key("kubernetes"), do: :kubernetes
  defp diagnostic_atom_key("attribution"), do: :attribution
  defp diagnostic_atom_key("name"), do: :name
  defp diagnostic_atom_key("priority"), do: :priority
  defp diagnostic_atom_key("command"), do: :command
  defp diagnostic_atom_key("cwd"), do: :cwd
  defp diagnostic_atom_key("executable"), do: :executable
  defp diagnostic_atom_key("executable_flags"), do: :executable_flags
  defp diagnostic_atom_key("namespace"), do: :namespace
  defp diagnostic_atom_key("pod"), do: :pod
  defp diagnostic_atom_key("status"), do: :status
  defp diagnostic_atom_key("missing"), do: :missing
  defp diagnostic_atom_key("id"), do: :id
  defp diagnostic_atom_key("image"), do: :image
  defp diagnostic_atom_key("image_repository"), do: :image_repository
  defp diagnostic_atom_key("image_tag"), do: :image_tag
  defp diagnostic_atom_key(_), do: :__unknown__
end
