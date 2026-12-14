defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareTechnicalComponents do
  @moduledoc """
  The end of the Software tab: facts about the last scan, its files, and
  questions to the agents. Nobody needs it to keep a host up to date.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareData
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary

  attr(:software, :map, required: true)
  attr(:commands, :map, required: true)
  attr(:ask?, :boolean, required: true)
  attr(:timezone, :string, required: true)

  def technical_details(assigns) do
    ~H"""
    <details
      id="software-technical"
      phx-hook="DetailsState"
      class="group/technical rounded-sr-surface border border-sr-line bg-sr-surface"
    >
      <summary class="flex cursor-pointer list-none items-center gap-2 rounded-sr-surface px-4 py-3 focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-sr-brand [&::-webkit-details-marker]:hidden">
        <h3 class="text-sm font-semibold text-sr-ink">Technical details</h3>
        <.icon
          name="hero-chevron-down"
          class="ml-auto size-4 shrink-0 text-sr-muted transition-transform group-open/technical:rotate-180"
        />
      </summary>
      <div class="divide-y divide-sr-line border-t border-sr-line">
        <.scan_facts :if={@software.scan} scan={@software.scan} timezone={@timezone} />
        <.scan_sources :if={@software.scan} software={@software} />
        <.scan_files
          :if={@software.artifacts != []}
          artifacts={@software.artifacts}
          timezone={@timezone}
        />
        <.ask_host :if={@ask?} question={@commands.host} />
        <.ask_hosts :if={@ask?} question={@commands.hosts} />
      </div>
    </details>
    """
  end

  attr(:id, :string, default: nil)
  attr(:title, :string, required: true)
  slot(:inner_block, required: true)

  defp part(assigns) do
    ~H"""
    <section id={@id} class="space-y-3 p-4">
      <h4 class="text-sm font-semibold text-sr-ink">{@title}</h4>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr(:scan, :map, required: true)
  attr(:timezone, :string, required: true)

  defp scan_facts(assigns) do
    ~H"""
    <.part id="software-scan-facts" title="Last scan">
      <dl class="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-[auto_minmax(0,1fr)]">
        <.fact label="Result">{@scan.state}, {@scan.coverage_state}</.fact>
        <.time_fact
          id="software-scan-last"
          label="Last scan"
          value={@scan.last_scan_at}
          zone={@timezone}
        />
        <.time_fact
          id="software-scan-success"
          label="Last complete scan"
          value={@scan.last_successful_scan_at}
          zone={@timezone}
        />
        <.time_fact
          id="software-scan-change"
          label="Last change of the packages"
          value={@scan.last_changed_scan_at}
          zone={@timezone}
        />
        <.fact :if={@scan.agent_id} label="Agent">
          <.link navigate={~p"/agents/#{@scan.agent_id}"} class="text-sr-brand underline">
            {@scan.agent_id}
          </.link>
        </.fact>
        <.fact :if={@scan.collector_name} label="Scanner">
          {@scan.collector_name} {@scan.collector_version}
        </.fact>
        <.fact label="Scan ID">{@scan.scan_id}</.fact>
        <.fact :if={@scan.package_set_hash} label="Package list hash">{@scan.package_set_hash}</.fact>
        <.fact :if={@scan.artifact_hash} label="File hash">{@scan.artifact_hash}</.fact>
        <.fact :if={@scan.upload_reason} label="Uploaded because">{@scan.upload_reason}</.fact>
      </dl>
    </.part>
    """
  end

  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  defp fact(assigns) do
    ~H"""
    <dt class="text-sr-muted">{@label}</dt>
    <dd class="break-all text-sr-ink">{render_slot(@inner_block)}</dd>
    """
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:zone, :string, required: true)

  defp time_fact(assigns) do
    ~H"""
    <.fact :if={@value} label={@label}>
      <.user_time id={@id} value={@value} timezone={@zone} style={:full} />
    </.fact>
    """
  end

  attr(:software, :map, required: true)

  defp scan_sources(assigns) do
    assigns = assign(assigns, :sources, Enum.take(assigns.software.scan.source_summaries || [], SoftwareData.page_size()))

    ~H"""
    <.part id="software-sources" title="Where the packages come from">
      <p :if={@software.sources != []} class="text-sm text-sr-ink">
        Stored packages: {Enum.map_join(@software.sources, ", ", fn {source, count} ->
          "#{source}: #{SoftwareSummary.delimited(count)}"
        end)}
      </p>
      <p :if={@sources != []} class="text-sm text-sr-ink">What the last scan read:</p>
      <ul :if={@sources != []} class="divide-y divide-sr-line text-sm text-sr-ink">
        <li :for={source <- @sources} class="py-1.5">
          {source["source"] || source["name"]}: {source["state"] || "unknown"}, {SoftwareSummary.delimited(
            source["package_count"] || 0
          )} packages
          <span class="block break-words text-sr-muted">
            {source["reason"] || source["error"] || source["skipped_reason"]}
          </span>
        </li>
      </ul>
      <p :if={@sources == [] and @software.sources == []} class="text-sm text-sr-muted">
        The scan did not report where it looked.
      </p>
    </.part>
    """
  end

  attr(:artifacts, :list, required: true)
  attr(:timezone, :string, required: true)

  defp scan_files(assigns) do
    ~H"""
    <.part id="software-files" title="Stored files">
      <ul class="space-y-2 text-sm">
        <li :for={artifact <- @artifacts}>
          <span class="break-all text-sr-ink">{artifact.object_key}</span>
          <span class="text-sr-muted">
            {artifact.format} {artifact.spec_version}, {file_size(artifact.size_bytes)},
            <.user_time
              id={"software-file-#{artifact.id}"}
              value={artifact.uploaded_at}
              timezone={@timezone}
              style={:full}
            />
          </span>
        </li>
      </ul>
    </.part>
    """
  end

  attr(:question, :map, required: true)

  defp ask_host(assigns) do
    ~H"""
    <.part title="Ask this host">
      <p class="text-sm text-sr-muted">
        Asks the agent on this host whether a package is installed. Use it when this page seems to be out of date.
      </p>
      <.form
        for={@question.form}
        id="software-ask-host"
        phx-submit="software_ask_host"
        class="grid gap-3 sm:grid-cols-[repeat(3,minmax(0,1fr))_auto] sm:items-end"
      >
        <.package_fields form={@question.form} />
        <.ui_button
          type="submit"
          size="md"
          variant="outline"
          class="sm:mb-3"
          disabled={@question.command != nil}
        >
          Ask
        </.ui_button>
      </.form>
      <div id="software-host-answer" role="status" class="space-y-2 text-sm">
        <p :if={@question.command} class="text-sr-muted">Waiting for the answer</p>
        <p :if={@question.error} class="text-sr-danger">{@question.error}</p>
        <.host_answer :if={@question.answer} answer={@question.answer} />
      </div>
    </.part>
    """
  end

  attr(:answer, :map, required: true)

  defp host_answer(assigns) do
    shown = Enum.take(value(assigns.answer, :packages) || [], SoftwareData.page_size())

    assigns =
      assign(assigns,
        matched?: value(assigns.answer, :matched) == true,
        count: value(assigns.answer, :count) || length(shown),
        shown: shown,
        stale?: assigns.answer |> value(:freshness) |> value(:verdict) == "stale"
      )

    ~H"""
    <p :if={not @matched?} class="font-medium text-sr-ink">Not installed on this host.</p>
    <p :if={@matched?} class="font-medium text-sr-ink">
      Installed. {if @count > length(@shown),
        do: "#{@count} packages match, the first #{length(@shown)} are shown."}
    </p>
    <ul :if={@matched?} class="text-sr-ink">
      <li :for={package <- @shown}>
        {value(package, :name)} <span class="font-mono text-xs">{value(package, :version)}</span>
        <span class="text-sr-muted">{value(package, :package_manager)}</span>
      </li>
    </ul>
    <p :if={@stale?} class="text-sr-muted">
      The agent has not read the packages for a while, so this may be out of date.
    </p>
    """
  end

  attr(:question, :map, required: true)

  defp ask_hosts(assigns) do
    ~H"""
    <.part title="Ask other hosts">
      <p class="text-sm text-sr-muted">
        Asks the agents of other hosts whether a package is installed.
      </p>
      <.form
        for={@question.form}
        id="software-ask-hosts"
        phx-submit="software_ask_hosts"
        class="space-y-3"
      >
        <div class="grid gap-3 sm:grid-cols-3">
          <.package_fields form={@question.form} />
        </div>
        <div class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_minmax(0,2fr)_auto] sm:items-end">
          <.input
            field={@question.form[:hosts]}
            type="select"
            label="Hosts"
            options={[{"All connected hosts", "connected"}, {"Selected agents", "selected"}]}
          />
          <.input
            field={@question.form[:agent_ids]}
            label="Agent IDs (only for selected agents)"
            placeholder="agent-a, agent-b"
          />
          <.ui_button
            type="submit"
            size="md"
            variant="outline"
            class="sm:mb-3"
            disabled={@question.command != nil}
          >
            Ask
          </.ui_button>
        </div>
      </.form>
      <div id="software-hosts-answer" role="status" class="space-y-2 text-sm">
        <p :if={@question.command} class="text-sr-muted">Waiting for the answers</p>
        <p :if={@question.error} class="text-sr-danger">{@question.error}</p>
        <.hosts_answer :if={@question.answer} answer={@question.answer} />
      </div>
    </.part>
    """
  end

  attr(:answer, :map, required: true)

  defp hosts_answer(assigns) do
    %{coverage: coverage, hosts: hosts} = assigns.answer
    installed = Enum.filter(hosts, &(value(&1, :matched) == true))

    assigns =
      assign(assigns,
        answered: value(coverage, :answered) || 0,
        asked: value(coverage, :targeted) || 0,
        installed: length(installed),
        shown: Enum.take(installed, SoftwareData.page_size())
      )

    ~H"""
    <p :if={@asked == 0} class="text-sr-ink">No agent is connected, so no host was asked.</p>
    <p :if={@asked > 0} class="font-medium text-sr-ink">
      Installed on {@installed} of {@answered} hosts that answered. {@asked} were asked.
    </p>
    <ul class="text-sr-ink">
      <li :for={host <- @shown}>
        <.link
          :if={value(host, :device_uid)}
          navigate={~p"/devices/#{value(host, :device_uid)}?tab=software"}
          class="text-sr-brand underline"
        >
          {value(host, :agent_id)}
        </.link>
        <span :if={is_nil(value(host, :device_uid))}>{value(host, :agent_id)}</span>
      </li>
    </ul>
    <p :if={@installed > length(@shown)} class="text-sr-muted">
      The first {length(@shown)} hosts are shown.
    </p>
    """
  end

  attr(:form, :map, required: true)

  defp package_fields(assigns) do
    ~H"""
    <.input field={@form[:name]} label="Package name" placeholder="nginx" required />
    <.input field={@form[:version]} label="Version (optional)" />
    <.input field={@form[:source]} label="Source (optional)" placeholder="dpkg" />
    """
  end

  # Answers of agents arrive with text keys, those of core with atoms.
  defp value(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_missing, _key), do: nil

  defp file_size(bytes) when is_integer(bytes) and bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)} MB"
  defp file_size(bytes) when is_integer(bytes) and bytes >= 1024, do: "#{div(bytes, 1024)} KB"
  defp file_size(bytes) when is_integer(bytes), do: "#{bytes} bytes"
  defp file_size(_unknown), do: "size unknown"
end
