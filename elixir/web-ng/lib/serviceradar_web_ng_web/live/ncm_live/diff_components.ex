defmodule ServiceRadarWebNGWeb.NcmLive.DiffComponents do
  @moduledoc """
  View components for line-anchored config/stanza diffing with unified and
  side-by-side modes plus clipboard patch copy.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [icon: 1, input: 1]

  attr :diff_form, :any, required: true
  attr :revisions, :list, required: true
  attr :diff_result, :any, required: true
  attr :diff_mode, :string, required: true

  def compare_panel(assigns) do
    ~H"""
    <div class="space-y-4">
      <.form
        for={@diff_form}
        id="ncm-diff-form"
        phx-submit="run_diff"
        class="grid gap-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4 md:grid-cols-3"
      >
        <.input
          field={@diff_form[:from]}
          type="select"
          label="From Revision"
          options={revision_picker_options(@revisions)}
        />
        <.input
          field={@diff_form[:to]}
          type="select"
          label="To Revision"
          options={revision_picker_options(@revisions)}
        />
        <.input
          field={@diff_form[:stanza_kind]}
          type="text"
          label="Stanza Kind (optional)"
          placeholder="e.g. address_family"
        />
        <.input
          field={@diff_form[:parent_stanza_key]}
          type="text"
          label="Parent Stanza Key (optional)"
          placeholder="e.g. router_bgp:64496"
        />
        <.input
          field={@diff_form[:stanza_key]}
          type="text"
          label="Stanza Key (optional)"
          placeholder="e.g. ipv4 unicast"
        />
        <div class="flex items-end">
          <button
            type="submit"
            class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
          >Compare</button>
        </div>
      </.form>
      <%= if @diff_result do %>
        <div class="space-y-4 rounded-sr-panel border border-sr-line bg-sr-surface p-4">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div class="text-xs font-medium text-sr-muted">
              <%= if @diff_result["mode"] == "semantic" do %>
                +{@diff_result["added_count"] || 0} / -{@diff_result["removed_count"] || 0} / ~{@diff_result[
                  "changed_count"
                ] || 0} paths
              <% else %>
                +{@diff_result["lines_added"] || 0} / -{@diff_result["lines_removed"] || 0}
              <% end %>
            </div>
            <div class="flex items-center gap-2">
              <button
                id="ncm-diff-unified"
                type="button"
                phx-click="set_diff_mode"
                phx-value-mode="unified"
                class={[
                  "rounded-sr-control px-2.5 py-1 text-xs font-medium",
                  if(@diff_mode == "unified",
                    do: "bg-sr-brand text-white",
                    else: "border border-sr-line bg-sr-canvas text-sr-ink"
                  )
                ]}
              >
                Unified
              </button>
              <button
                id="ncm-diff-side-by-side"
                type="button"
                phx-click="set_diff_mode"
                phx-value-mode="side_by_side"
                class={[
                  "rounded-sr-control px-2.5 py-1 text-xs font-medium",
                  if(@diff_mode == "side_by_side",
                    do: "bg-sr-brand text-white",
                    else: "border border-sr-line bg-sr-canvas text-sr-ink"
                  )
                ]}
              >
                Side by Side
              </button>
              <button
                id="ncm-diff-semantic"
                type="button"
                phx-click="set_diff_mode"
                phx-value-mode="semantic"
                class={[
                  "rounded-sr-control px-2.5 py-1 text-xs font-medium",
                  if(@diff_mode == "semantic",
                    do: "bg-sr-brand text-white",
                    else: "border border-sr-line bg-sr-canvas text-sr-ink"
                  )
                ]}
              >
                Semantic Path Diff
              </button>
              <%= if is_binary(@diff_result["unified_patch"]) do %>
                <button
                  id="ncm-copy-patch"
                  type="button"
                  phx-hook=".NcmCopyPatch"
                  data-patch={@diff_result["unified_patch"] || ""}
                  class="inline-flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1 text-xs font-medium text-sr-ink hover:bg-sr-surface"
                >
                  <.icon name="hero-clipboard-document" class="h-3.5 w-3.5" />
                  <span data-copy-label>Copy Patch</span>
                </button>
              <% end %>
            </div>
          </div>
          <%= cond do %>
            <% @diff_mode == "semantic" && (@diff_result["mode"] == "semantic" || is_list(@diff_result["entries"])) -> %>
              <div
                id="ncm-semantic-diff"
                class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas text-xs"
              >
                <%= if (@diff_result["entries"] || []) == [] do %>
                  <p class="p-3 text-sr-muted">No semantic YANG path differences detected.</p>
                <% else %>
                  <table class="w-full text-left font-mono">
                    <thead class="border-b border-sr-line bg-sr-surface text-sr-muted">
                      <tr>
                        <th class="px-3 py-1.5 font-medium">YANG Path</th>
                        <th class="px-3 py-1.5 font-medium">Change</th>
                        <th class="px-3 py-1.5 font-medium">Old</th>
                        <th class="px-3 py-1.5 font-medium">New</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-sr-line/30">
                      <%= for entry <- @diff_result["entries"] || [] do %>
                        <tr>
                          <td class="px-3 py-1 text-sr-ink">{entry["path"]}</td>
                          <td class="px-3 py-1">{entry["change_type"]}</td>
                          <td class="px-3 py-1 text-red-700">{inspect(entry["old_value"])}</td>
                          <td class="px-3 py-1 text-emerald-700">{inspect(entry["new_value"])}</td>
                        </tr>
                      <% end %>
                    </tbody>
                  </table>
                <% end %>
              </div>
            <% @diff_mode == "side_by_side" -> %>
              <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas font-mono text-xs">
                <%= for hunk <- @diff_result["hunks"] || [] do %>
                  <div class="border-b border-sr-line bg-sr-surface px-3 py-1 text-[11px] text-sr-muted">
                    @@ -{hunk["old_start"]},{hunk["old_count"]} +{hunk["new_start"]},{hunk[
                      "new_count"
                    ]} @@
                  </div>
                  <div class="divide-y divide-sr-line/30">
                    <%= for {left, right} <- side_by_side_rows(hunk["lines"] || []) do %>
                      <div class="grid grid-cols-2 divide-x divide-sr-line">
                        <div class={[
                          "flex gap-2 px-2 py-0.5 whitespace-pre",
                          left && left["kind"] == "removed" && "bg-red-500/10 text-red-800",
                          is_nil(left) && "text-sr-muted/40"
                        ]}>
                          <span class="w-8 select-none text-right text-sr-muted">
                            {if(left, do: left["old_line"] || "", else: "")}
                          </span>
                          <span class="flex-1"><.diff_line_text line={left} /></span>
                        </div>
                        <div class={[
                          "flex gap-2 px-2 py-0.5 whitespace-pre",
                          right && right["kind"] == "added" && "bg-emerald-500/10 text-emerald-800",
                          is_nil(right) && "text-sr-muted/40"
                        ]}>
                          <span class="w-8 select-none text-right text-sr-muted">
                            {if(right, do: right["new_line"] || "", else: "")}
                          </span>
                          <span class="flex-1"><.diff_line_text line={right} /></span>
                        </div>
                      </div>
                    <% end %>
                  </div>
                <% end %>
              </div>
            <% true -> %>
              <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas font-mono text-xs">
                <%= for hunk <- @diff_result["hunks"] || [] do %>
                  <div class="border-b border-sr-line bg-sr-surface px-3 py-1 text-[11px] text-sr-muted">
                    @@ -{hunk["old_start"]},{hunk["old_count"]} +{hunk["new_start"]},{hunk[
                      "new_count"
                    ]} @@
                  </div>
                  <%= for line <- hunk["lines"] || [] do %>
                    <div class={[
                      "flex gap-3 px-3 py-0.5 whitespace-pre",
                      line["kind"] == "added" && "bg-emerald-500/10 text-emerald-800",
                      line["kind"] == "removed" && "bg-red-500/10 text-red-800"
                    ]}>
                      <span class="w-10 select-none text-right text-sr-muted">{line["old_line"] || ""}</span>
                      <span class="w-10 select-none text-right text-sr-muted">{line["new_line"] || ""}</span>
                      <span class="flex-1"><.diff_line_text line={line} /></span>
                    </div>
                  <% end %>
                <% end %>
              </div>
          <% end %>
          <%= if is_binary(@diff_result["unified_patch"]) do %>
            <details class="text-xs">
              <summary class="cursor-pointer font-medium text-sr-ink">Unified Patch</summary>
              <pre class="mt-2 overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas p-3 font-mono text-xs">{@diff_result["unified_patch"]}</pre>
            </details>
          <% end %>
        </div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".NcmCopyPatch">
          export default {
            mounted() {
              this.onClick = async () => {
                const patch = this.el.dataset.patch || ""
                const label = this.el.querySelector("[data-copy-label]")
                try {
                  await navigator.clipboard.writeText(patch)
                  if (label) {
                    const prev = label.textContent
                    label.textContent = "Copied"
                    setTimeout(() => { label.textContent = prev }, 1500)
                  }
                } catch (_) {
                  if (label) label.textContent = "Copy failed"
                }
              }
              this.el.addEventListener("click", this.onClick)
            },
            destroyed() {
              if (this.onClick) this.el.removeEventListener("click", this.onClick)
            }
          }
        </script>
      <% end %>
    </div>
    """
  end

  defp diff_line_text(%{line: nil} = assigns), do: ~H""

  defp diff_line_text(assigns) do
    ~H"""
    <%= if (@line["word_spans"] || []) != [] do %>
      <%= for span <- @line["word_spans"] do %>
        <span class={[
          span["kind"] == "added" && "rounded bg-emerald-500/25 font-semibold",
          span["kind"] == "removed" && "rounded bg-red-500/25 font-semibold"
        ]}>{span["text"]}</span>
      <% end %>
    <% else %>
      {@line["text"]}
    <% end %>
    """
  end

  @doc false
  def side_by_side_rows(lines) when is_list(lines), do: pair_diff_lines(lines, [])

  defp pair_diff_lines([], acc), do: Enum.reverse(acc)

  defp pair_diff_lines([%{"kind" => "removed"} | _] = lines, acc) do
    {removed, rest} = Enum.split_while(lines, &(&1["kind"] == "removed"))
    {added, tail} = Enum.split_while(rest, &(&1["kind"] == "added"))
    pair_diff_lines(tail, Enum.reverse(zip_pad(removed, added), acc))
  end

  defp pair_diff_lines([%{"kind" => "added"} = line | rest], acc) do
    pair_diff_lines(rest, [{nil, line} | acc])
  end

  defp pair_diff_lines([line | rest], acc) do
    pair_diff_lines(rest, [{line, line} | acc])
  end

  defp zip_pad([], []), do: []
  defp zip_pad([l | ls], [r | rs]), do: [{l, r} | zip_pad(ls, rs)]
  defp zip_pad([l | ls], []), do: [{l, nil} | zip_pad(ls, [])]
  defp zip_pad([], [r | rs]), do: [{nil, r} | zip_pad([], rs)]

  defp revision_picker_options(revisions) do
    [
      {"Select a revision...", ""}
      | Enum.map(revisions, fn r ->
          {"#{r.device_uid} (#{r.config_kind} / #{String.slice(r.content_hash, 0, 8)})", r.id}
        end)
    ]
  end
end
