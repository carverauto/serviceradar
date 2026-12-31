defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Providers do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload

  def providers_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Providers</div>
            <p class="text-xs text-sr-muted">
              Three tiers are authorable - native, declarative, and Wasm plugin. Stream is a
              built-in provider type, not a tier: an operator cannot author one.
            </p>
          </div>
          <.ui_button
            :if={@can_manage}
            size="sm"
            variant="primary"
            phx-click="new_provider_upload"
          >
            <.icon name="hero-arrow-up-tray" class="size-4" /> Upload definition
          </.ui_button>
        </:header>

        <Shared.loading_skeleton loading={@loading} />

        <div :if={not @loading} class="overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th scope="col">Provider</th>
                <th scope="col">Type</th>
                <th scope="col">Provenance</th>
                <th scope="col">Status</th>
                <th scope="col">Capabilities</th>
                <th scope="col">Routes / formats</th>
                <th scope="col" class="text-right">Actions</th>
              </tr>
            </thead>
            <tbody id="notification-providers" phx-update="stream">
              <tr :for={{dom_id, provider} <- @streams.providers} id={dom_id}>
                <td>
                  <div class="font-medium text-sr-ink">{provider.display_name}</div>
                  <div class="font-mono text-xs text-sr-muted">{provider.provider_key}</div>
                </td>
                <td class="text-xs">
                  <div>{Presentation.provider_type_label(provider.provider_type)}</div>
                  <Shared.state_badge
                    :if={Presentation.builtin_type?(provider.provider_type)}
                    label="Built-in type"
                    variant="info"
                  />
                  <div class="text-sr-muted">
                    {Presentation.provider_type_explanation(provider.provider_type)}
                  </div>
                </td>
                <td class="text-xs">
                  <Shared.state_badge
                    label={Presentation.provider_source_label(provider.source)}
                    variant={Presentation.provider_source_variant(provider.source)}
                  />
                  <div :if={provider.managed} class="mt-1 text-sr-muted">
                    Managed: template {provider.template_version || "-"} is reconciled on upgrade
                    while its fingerprint still matches. Your edits to non-managed fields are
                    preserved.
                  </div>
                </td>
                <td>
                  <Shared.state_badge
                    label={Presentation.provider_status_label(provider.status)}
                    variant={Presentation.provider_status_variant(provider.status)}
                  />
                  <div class="text-xs text-sr-muted">v{provider.definition_version}</div>
                </td>
                <td class="text-xs text-sr-muted">
                  {Enum.map_join(provider.capabilities || [], ", ", &to_string/1)}
                </td>
                <td class="text-xs text-sr-muted">
                  <div>{Enum.map_join(provider.supported_routes || [], ", ", &to_string/1)}</div>
                  <div>{Enum.map_join(provider.payload_formats || [], ", ", &to_string/1)}</div>
                </td>
                <td class="text-right">
                  <div class="inline-flex gap-1">
                    <.ui_button
                      :if={@can_manage and provider.provider_type == :declarative}
                      size="xs"
                      variant="ghost"
                      phx-click="show_provider_versions"
                      phx-value-id={provider.id}
                    >
                      Versions
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and provider.provider_type == :declarative}
                      size="xs"
                      variant="ghost"
                      phx-click="replace_provider_definition"
                      phx-value-id={provider.id}
                    >
                      New version
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and provider.status != :disabled}
                      size="xs"
                      variant="ghost"
                      phx-click="confirm_disable_provider"
                      phx-value-id={provider.id}
                    >
                      Disable
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and provider.status != :active}
                      size="xs"
                      variant="ghost"
                      phx-click="enable_provider"
                      phx-value-id={provider.id}
                    >
                      Activate
                    </.ui_button>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.ui_panel>

      <.provider_upload_editor :if={@upload} form={@upload} />

      <.provider_versions_panel
        :if={@versions}
        versions={@versions}
        can_manage={@can_manage}
        timezone={@timezone}
      />

      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Add a provider without a release</div>
          </div>
        </:header>
        <p class="text-sm text-sr-ink/80">
          Uploading a declarative definition adds a destination with no code and no release. The
          only authorable tier here is {Enum.map_join(
            Presentation.authorable_tiers(),
            ", ",
            &Presentation.provider_type_label/1
          )},
          because a native provider is resolved from a compile-time allowlist and a Wasm provider
          ships as a signed package.
        </p>
        <p class="mt-2 text-xs text-sr-muted">
          A definition is data: YAML or JSON describing one HTTP request. It carries no markup and
          no code, its templates address the published variable catalog plus the config and secrets
          fields it declares itself, and every resolved URL still passes the outbound policy at
          request time.
        </p>
        <p class="mt-2 text-xs text-sr-muted">
          The stream provider publishes the canonical envelope to an RBAC-scoped firehose gated by
          notifications.stream.subscribe. A suppressed dispatch publishes nothing there: the
          Delivery Log, not the stream, is where a withheld notification is answerable.
        </p>
      </.ui_panel>
    </div>
    """
  end

  attr :form, :map, required: true

  @doc """
  The declarative definition editor.

  Two properties are the point of this component. Validation feedback names the
  offending PATH and repeats the validator's own sentence - a generic "invalid
  document" would leave an operator bisecting their own YAML - and the rendered
  preview shows the request the document would issue, with every substitution
  point marked, so a template that landed in the wrong field is visible before
  the provider is saved rather than during an incident.

  Nothing here is rendered through `raw/1`. A definition is operator-supplied
  input and is echoed back to the page in full, so every part of it - error
  paths, error messages, the preview, the document itself - is interpolated as
  text and escaped by the template.
  """
  def provider_upload_editor(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            {if @form.mode == :replace,
              do: "New version of " <> to_string(@form.provider_key),
              else: "Upload a provider definition"}
          </div>
          <p class="text-xs text-sr-muted">
            YAML or JSON, up to {ProviderUpload.max_document_bytes()} bytes. Nothing is written
            until the document validates, and saving never rewrites an existing version: it
            writes the next one, so deliveries already recorded keep naming the version that
            rendered them.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_provider_upload">
          Close
        </.ui_button>
      </:header>

      <form
        id="provider-upload-form"
        phx-change="validate_provider_upload"
        phx-submit="save_provider_upload"
        class="space-y-4"
      >
        <div :if={@form[:error]} class={ui_alert_class(variant: "error")}>{@form.error}</div>

        <label class="block space-y-1">
          <span class="text-sm font-medium text-sr-ink">Definition document</span>
          <textarea
            name="provider[document]"
            rows="16"
            spellcheck="false"
            phx-debounce="500"
            aria-describedby="provider-document-help"
            class={ui_field_class(class: "w-full font-mono text-xs")}
          >{@form.params["document"]}</textarea>
          <span id="provider-document-help" class="text-xs text-sr-muted">
            YAML anchors and aliases are not resolved by the decoder, so write values out or
            supply JSON. The preview below is where an alias that silently collapsed becomes
            visible.
          </span>
        </label>

        <div :if={@form.errors != []} class={ui_alert_class(variant: "error")} role="alert">
          <div>
            <div class="font-medium">
              This document was not accepted: {length(@form.errors)} {if length(@form.errors) == 1,
                do: "problem",
                else: "problems"}
            </div>
            <ul class="mt-2 space-y-1 text-xs">
              <li :for={error <- @form.errors} class="flex flex-col gap-0.5 md:flex-row md:gap-2">
                <span class="font-mono font-medium text-sr-ink">{error.path}</span>
                <span>{error.message}</span>
              </li>
            </ul>
          </div>
        </div>

        <.provider_request_preview :if={@form.preview} preview={@form.preview} />

        <.ui_button
          type="submit"
          size="sm"
          variant="primary"
          disabled={is_nil(@form.definition)}
        >
          Save definition
        </.ui_button>
      </form>
    </.ui_panel>
    """
  end

  attr :preview, :map, required: true

  @doc """
  The request a definition would issue, with placeholders where values go.

  The markers (`<alert.title>`, `<config.webhook_url>`, `<secrets.token>`) are
  written by
  `ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload`; no channel
  configuration and no credential is resolved to render this. A preview that
  showed a plausible value where a secret goes would teach an operator to expect
  one.
  """
  def provider_request_preview(assigns) do
    ~H"""
    <div class="rounded-sr-surface border border-sr-line p-3">
      <div class="text-sm font-semibold">Rendered request</div>
      <p class="mt-1 text-xs text-sr-muted">
        Substitution points are shown as markers naming the value that will replace them. No
        channel configuration and no credential is read to build this preview.
      </p>

      <dl class="mt-3 space-y-2 text-xs">
        <div class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">Request</dt>
          <dd class="font-mono break-all">{@preview.method} {@preview.url}</dd>
        </div>
        <div :if={@preview.headers != []} class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">Headers</dt>
          <dd class="font-mono break-all">
            <div :for={{name, value} <- @preview.headers}>{name}: {value}</div>
          </dd>
        </div>
        <div class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">
            Body ({@preview.body_format})
          </dt>
          <dd class="min-w-0 grow">
            <pre class="overflow-x-auto rounded-sr-control bg-sr-subtle p-2 font-mono text-xs">{@preview.body}</pre>
          </dd>
        </div>
        <div class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">Outcome</dt>
          <dd>
            Success on {@preview.success}; retried on {@preview.retryable}. Anything else is a
            terminal failure.
          </dd>
        </div>
        <div :if={@preview.fields != []} class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">Channel form</dt>
          <dd>
            <div :for={field <- @preview.fields}>
              <span class="font-mono">{field.name}</span>
              <span class="text-sr-muted">
                {field.title}{if field.required?, do: " (required)", else: ""}{if field.secret?,
                  do: " - stored as a credential reference",
                  else: ""}
              </span>
            </div>
          </dd>
        </div>
        <div :if={@preview.unresolved != []} class="flex flex-col gap-1 md:flex-row md:gap-2">
          <dt class="w-28 shrink-0 font-medium text-sr-ink">Renders empty</dt>
          <dd class="text-sr-muted">
            <span class="font-mono">{Enum.join(@preview.unresolved, ", ")}</span>
            - these are free-form namespaces, so they resolve only when the alert carries them.
          </dd>
        </div>
      </dl>
    </div>
    """
  end

  attr :versions, :map, required: true
  attr :can_manage, :boolean, default: false
  attr :timezone, :string, default: "Etc/UTC"

  @doc """
  A declarative provider's definition history, and what binds to it.

  Rolling back writes the older document as a NEW version rather than editing an
  old one, because `NotificationDelivery.provider_version` names the version that
  rendered each delivery and rewriting it would falsify the delivery log. Each
  row therefore links to the deliveries recorded against it.
  """
  def provider_versions_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            Definition versions - {@versions.provider.display_name}
          </div>
          <p class="text-xs text-sr-muted">
            Rolling back re-uploads an older document as the next version. Deliveries already
            recorded keep naming the version that rendered them, so the audit trail stays true and
            a rollback can itself be rolled back.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="close_provider_versions">
          Close
        </.ui_button>
      </:header>

      <div class="rounded-sr-surface border border-sr-line p-3 text-xs">
        <div class="font-medium text-sr-ink">
          Channels bound to this provider render at v{@versions.provider.definition_version}
        </div>
        <Shared.empty_state :if={@versions.channels == []} message="No channel is bound to it yet." />
        <ul :if={@versions.channels != []} class="mt-1 list-disc space-y-1 pl-5 text-sr-muted">
          <li :for={channel <- @versions.channels}>
            {channel.name} - {if channel.enabled, do: "enabled", else: "disabled"}
          </li>
        </ul>
      </div>

      <Shared.empty_state
        :if={@versions.entries == []}
        message="No definition version has been recorded for this provider yet."
      />

      <div :if={@versions.entries != []} class="mt-3 space-y-3">
        <div
          :for={entry <- @versions.entries}
          class="rounded-sr-surface border border-sr-line p-3"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-2">
              <span class="text-sm font-semibold">Version {entry.number}</span>
              <Shared.state_badge :if={entry.current?} label="Current" variant="success" />
              <span class="text-xs text-sr-muted">
                <.user_time
                  id={"notification-provider-#{@versions.provider.id}-version-#{entry.number}-recorded-at"}
                  value={entry.recorded_at}
                  timezone={@timezone}
                  style={:full}
                  fallback="-"
                /> - {entry.action}
              </span>
            </div>
            <div class="inline-flex gap-1">
              <.link
                class="text-xs underline"
                navigate={
                  ~p"/settings/notifications/deliveries?#{%{"provider_version" => entry.number}}"
                }
              >
                Deliveries at v{entry.number}
              </.link>
              <.ui_button
                :if={@can_manage and not entry.current?}
                size="xs"
                variant="ghost"
                phx-click="confirm_rollback_provider"
                phx-value-id={@versions.provider.id}
                phx-value-version={entry.number}
              >
                Roll back to v{entry.number}
              </.ui_button>
            </div>
          </div>

          <details class="mt-2">
            <summary class="cursor-pointer text-xs text-sr-muted">Show the document</summary>
            <pre class="mt-2 overflow-x-auto rounded-sr-control bg-sr-subtle p-2 font-mono text-xs">{Presentation.truncate(ProviderUpload.document_text(entry.definition), 4000)}</pre>
          </details>
        </div>
      </div>
    </.ui_panel>
    """
  end
end
