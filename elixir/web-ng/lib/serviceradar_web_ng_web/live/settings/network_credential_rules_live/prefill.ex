defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.Prefill do
  @moduledoc """
  Builds, parses, sanitizes, and renders catalog-to-credentials prefill context
  for `/settings/networks/credentials/new`.
  """

  use ServiceRadarWebNGWeb, :html

  @credentials_new_path "/settings/networks/credentials/new"
  @max_name_len 120
  @max_pack_len 120
  @max_purpose_len 200
  @slug_pattern ~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/

  @doc """
  Builds a prefill URL to create a credential for a Solution Pack slot.
  """
  @spec build_create_url(map(), map()) :: String.t()
  def build_create_url(pack, slot) when is_map(pack) and is_map(slot) do
    pack_label = first_present([pack["name"], pack["id"]])
    slot_name = normalize_text(slot["slot"])
    provider = normalize_text(slot["provider"])
    purpose = slot["purpose"] |> normalize_text() |> truncate(@max_purpose_len)
    name = suggested_name(pack_label, provider, slot_name)
    return_to = catalog_return_path(pack["slug"])

    query =
      [
        {"provider", provider},
        {"slot", slot_name},
        {"pack", truncate(pack_label, @max_pack_len)},
        {"name", name},
        {"purpose", purpose},
        {"return_to", return_to}
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> URI.encode_query()

    @credentials_new_path <> "?" <> query
  end

  @doc """
  Parses prefill query params against loaded integration profiles.

  Returns `nil` when no catalog prefill context (`pack`, `slot`, `purpose`,
  `name`, or safe `return_to`) is present so existing `/new` flows stay intact.
  """
  @spec from_params(map(), map()) :: map() | nil
  def from_params(params, integration_profiles) when is_map(params) and is_map(integration_profiles) do
    pack = params |> Map.get("pack") |> normalize_text() |> truncate(@max_pack_len)
    slot = params |> Map.get("slot") |> normalize_text() |> truncate(@max_name_len)
    purpose = params |> Map.get("purpose") |> normalize_text() |> truncate(@max_purpose_len)
    name = params |> Map.get("name") |> normalize_text() |> truncate(@max_name_len)
    requested_provider = params |> Map.get("provider") |> normalize_text()
    return_to = params |> Map.get("return_to") |> sanitize_return_to()

    banner? = Enum.any?([pack, slot, purpose, return_to], &is_binary/1)

    if banner? or is_binary(name) do
      profile = match_profile(requested_provider, integration_profiles)
      descriptor = default_descriptor(profile)

      %{
        pack: pack,
        slot: slot,
        purpose: purpose,
        name: name,
        requested_provider: requested_provider,
        provider: profile && profile["provider"],
        descriptor: descriptor,
        return_to: return_to,
        banner?: banner?,
        unmatched_provider?: is_binary(requested_provider) and is_nil(profile)
      }
    end
  end

  def from_params(_params, _integration_profiles), do: nil

  @doc """
  Returns the matched provider when it is available for rule creation.
  """
  @spec rule_provider(map() | nil, map()) :: String.t() | nil
  def rule_provider(%{provider: provider}, integration_profiles)
      when is_binary(provider) and is_map(integration_profiles) do
    case Map.get(integration_profiles, provider) do
      %{} = profile ->
        if Map.get(profile, "supports_rules", true), do: provider

      _ ->
        nil
    end
  end

  def rule_provider(_context, _integration_profiles), do: nil

  @doc """
  Applies prefilled `name` and `description` defaults to a rule form params map.
  """
  @spec apply_to_rule_defaults(map(), map() | nil) :: map()
  def apply_to_rule_defaults(defaults, nil), do: defaults

  def apply_to_rule_defaults(defaults, context) when is_map(defaults) and is_map(context) do
    defaults
    |> maybe_put_if_present("name", context[:name])
    |> maybe_put_if_present("description", context[:purpose])
  end

  @doc """
  Returns non-secret defaults (`name`, `description`) for the secret creation form.
  """
  @spec secret_defaults(map() | nil) :: map()
  def secret_defaults(nil), do: %{}

  def secret_defaults(context) when is_map(context) do
    %{}
    |> maybe_put_if_present("name", context[:name])
    |> maybe_put_if_present("description", context[:purpose])
  end

  @doc """
  Matches a requested provider string against `integration_profiles` using exact,
  case-insensitive, separator-normalized (`_` <-> `-`), and label matching.
  """
  @spec match_profile(String.t() | nil, map()) :: map() | nil
  def match_profile(nil, _profiles), do: nil
  def match_profile("", _profiles), do: nil

  def match_profile(requested, profiles) when is_binary(requested) and is_map(profiles) do
    trimmed = String.trim(requested)
    normalized = normalize_provider_key(trimmed)
    downcased = String.downcase(trimmed)
    entries = Map.values(profiles)

    Map.get(profiles, trimmed) ||
      Enum.find(entries, &(String.downcase(to_string(&1["provider"])) == downcased)) ||
      Enum.find(entries, &(normalize_provider_key(&1["provider"]) == normalized)) ||
      Enum.find(entries, &(String.downcase(to_string(&1["label"] || "")) == downcased))
  end

  def match_profile(_requested, _profiles), do: nil

  @doc """
  Allows only safe internal paths under `/catalog` (exact `/catalog` or
  `/catalog/...`), rejecting schemes, hosts, protocol-relative URLs, backslashes,
  control characters, and dot-segments.
  """
  @spec sanitize_return_to(any()) :: String.t() | nil
  def sanitize_return_to(value) when is_binary(value) do
    trimmed = String.trim(value)

    with false <- trimmed == "",
         false <- String.contains?(trimmed, ["\\", "\r", "\n", "\0"]),
         false <- String.starts_with?(trimmed, "//"),
         %URI{scheme: nil, host: nil, port: nil, path: path} <- URI.parse(trimmed),
         true <- valid_catalog_path?(path) do
      trimmed
    else
      _ -> nil
    end
  end

  def sanitize_return_to(_value), do: nil

  attr :context, :map, default: nil
  attr :id, :string, default: "credential-prefill-banner"
  attr :show_provider_warning?, :boolean, default: false

  def context_banner(%{context: %{banner?: true} = context} = assigns) do
    assigns = assign(assigns, :context, context)

    ~H"""
    <div
      id={@id}
      data-role="credential-prefill-banner"
      class="mb-4 rounded-lg border border-sr-brand/30 bg-sr-brand/5 p-3.5 text-sm text-sr-ink"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0 space-y-1">
          <p class="font-medium">
            Creating credential
            <span :if={@context.pack}>
              for <span class="font-semibold">{@context.pack}</span>
            </span>
            <span :if={@context.slot}>
              · slot
              <code class="rounded bg-sr-subtle px-1 py-0.5 font-mono text-xs">{@context.slot}</code>
            </span>
          </p>
          <p :if={@context.purpose} class="text-xs text-sr-muted">{@context.purpose}</p>
          <p class="text-xs text-sr-muted">
            Fill in the credential fields below and save, then return to the Solution Packs Catalog
            to bind it.
          </p>
          <p
            :if={@show_provider_warning? and @context.unmatched_provider?}
            data-role="credential-prefill-provider-warning"
            class="text-xs text-amber-700 dark:text-amber-300"
          >
            No approved integration profile matched <code class="rounded bg-sr-subtle px-1 py-0.5 font-mono">{@context.requested_provider}</code>;
            select a provider below.
          </p>
        </div>
        <.link
          :if={@context.return_to}
          id={"#{@id}-return-link"}
          navigate={@context.return_to}
          class={[
            "inline-flex shrink-0 items-center gap-1 rounded-sr-control border border-sr-line",
            "bg-sr-control px-2.5 py-1.5 text-xs font-medium text-sr-brand hover:bg-sr-subtle"
          ]}
        >
          <.icon name="hero-arrow-left" class="size-3.5" /> Back to Catalog
        </.link>
      </div>
    </div>
    """
  end

  def context_banner(assigns), do: ~H""

  defp default_descriptor(nil), do: nil

  defp default_descriptor(profile) when is_map(profile) do
    methods = Map.get(profile, "auth_methods", [])
    preferred_id = get_in(profile, ["rule_defaults", "auth_method"])

    method =
      Enum.find(methods, &(&1["id"] == preferred_id)) ||
        List.first(methods)

    if is_map(method) do
      %{provider: profile["provider"], profile: profile, method: method}
    end
  end

  defp catalog_return_path(slug) when is_binary(slug) do
    trimmed = String.trim(slug)
    if Regex.match?(@slug_pattern, trimmed), do: "/catalog/#{trimmed}", else: "/catalog"
  end

  defp catalog_return_path(_slug), do: "/catalog"

  defp suggested_name(pack_label, provider, slot_name) do
    raw =
      cond do
        is_binary(pack_label) and is_binary(slot_name) -> "#{pack_label} (#{slot_name})"
        is_binary(provider) and is_binary(slot_name) -> "#{provider} - #{slot_name}"
        true -> first_present([slot_name, pack_label, provider])
      end

    truncate(raw, @max_name_len)
  end

  defp valid_catalog_path?(path) when is_binary(path) do
    (path == "/catalog" or String.starts_with?(path, "/catalog/")) and
      not Enum.any?(String.split(path, "/"), &(&1 in [".", ".."]))
  end

  defp valid_catalog_path?(_path), do: false

  defp normalize_provider_key(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.replace("_", "-")
  end

  defp normalize_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_text(value) when not is_nil(value), do: value |> to_string() |> normalize_text()
  defp normalize_text(_value), do: nil

  defp first_present(values) do
    Enum.find_value(values, &normalize_text/1)
  end

  defp truncate(nil, _max), do: nil

  defp truncate(value, max) when is_binary(value) and is_integer(max) and max > 0 do
    if String.length(value) > max do
      value |> String.slice(0, max - 1) |> String.trim_trailing() |> Kernel.<>("…")
    else
      value
    end
  end

  defp maybe_put_if_present(map, _key, nil), do: map
  defp maybe_put_if_present(map, _key, ""), do: map
  defp maybe_put_if_present(map, key, value), do: Map.put(map, key, value)
end
