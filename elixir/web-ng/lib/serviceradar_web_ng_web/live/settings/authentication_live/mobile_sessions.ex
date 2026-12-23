defmodule ServiceRadarWebNGWeb.Settings.AuthenticationLive.MobileSessions do
  @moduledoc "The mobile sign-in limits on the authentication settings page."

  use ServiceRadarWebNGWeb, :html

  @fields [:mobile_idle_days, :mobile_absolute_days, :mobile_unverified_sso_hours]

  @doc "Form values for the saved limits, keyed as the page's form expects."
  @spec form_data(map()) :: map()
  def form_data(settings), do: Map.new(@fields, &{Atom.to_string(&1), Map.get(settings, &1)})

  @doc "The submitted limits, for `AuthSettings`. A blank field keeps the saved value."
  @spec update_params(map()) :: map()
  def update_params(params) do
    for field <- @fields, value = params[Atom.to_string(field)], value != "", into: %{}, do: {field, value}
  end

  @doc "Form errors for the limits that `AuthSettings` refused."
  @spec form_errors(term()) :: keyword()
  def form_errors(%Ash.Error.Invalid{errors: errors}) do
    for %{field: field, message: message} <- errors, field in @fields, is_binary(message), do: {field, {message, []}}
  end

  def form_errors(_error), do: []

  attr :form, :any, required: true

  def mobile_sessions_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">Mobile Sign-In</div>
          <p class="text-xs text-sr-muted">
            How long the ServiceRadar app stays signed in. A shorter limit also applies to
            phones that are already signed in, within the hour. See and end sign-ins under <.link
              navigate={~p"/settings/mobile-devices"}
              class="text-sr-brand hover:underline"
            >Mobile Devices</.link>.
          </p>
        </div>
      </:header>

      <div class="grid gap-4 md:grid-cols-3">
        <.limit
          field={@form[:mobile_idle_days]}
          label="Unused for (days)"
          help="A phone that does not use ServiceRadar for this long must sign in again."
        />
        <.limit
          field={@form[:mobile_absolute_days]}
          label="In total (days)"
          help="Every phone must sign in again after this long, even when it is in use."
        />
        <.limit
          field={@form[:mobile_unverified_sso_hours]}
          label="SSO without offline access (hours)"
          help="Used when the identity provider issues no refresh token, so ServiceRadar cannot check later that the account is still allowed."
        />
      </div>
    </.ui_panel>
    """
  end

  attr :field, :any, required: true
  attr :label, :string, required: true
  attr :help, :string, required: true

  defp limit(assigns) do
    ~H"""
    <div class="flex flex-col gap-1.5">
      <label for={@field.id} class="text-sm font-medium text-sr-ink">{@label}</label>
      <input
        type="number"
        min="1"
        step="1"
        id={@field.id}
        name={@field.name}
        value={@field.value}
        aria-describedby={"#{@field.id}-help"}
        class={ui_field_class(class: "w-full")}
      />
      <p :for={{message, _opts} <- @field.errors} class="text-xs text-error" role="alert">
        {@label} {message}.
      </p>
      <p id={"#{@field.id}-help"} class="text-xs text-sr-muted">{@help}</p>
    </div>
    """
  end
end
