defmodule ServiceRadarWebNGWeb.PasskeyComponents do
  @moduledoc """
  Browser ceremony and controls backed by the same interactive API as Settings.
  No password, challenge or credential travels through LiveView.
  """
  use ServiceRadarWebNGWeb, :html

  attr :origin, :string, required: true

  def sign_in(assigns) do
    ~H"""
    <div
      id="passkey-login"
      phx-hook="Passkeys"
      phx-update="ignore"
      data-mode="login"
      data-origin={@origin}
      data-url={~p"/auth/passkeys/options"}
      hidden
    >
      <.ui_button type="button" data-login variant="outline" class="w-full">
        <.icon name="hero-key" class="size-4" /> Sign in with a passkey
      </.ui_button>
      <.status />
    </div>
    """
  end

  attr :timezone, :string, default: "Etc/UTC"

  def profile(assigns) do
    ~H"""
    <section
      id="profile-passkeys"
      phx-hook="Passkeys"
      phx-update="ignore"
      class="sr-ui-card border border-sr-line bg-sr-surface"
      data-mode="profile"
      data-timezone={@timezone || "Etc/UTC"}
      data-url={~p"/api/v1/user/passkeys"}
      aria-labelledby="profile-passkeys-title"
      hidden
    >
      <div class="sr-ui-card-body space-y-3">
        <h2 id="profile-passkeys-title" class="text-sm font-semibold">Passkeys</h2>
        <p class="text-sm text-sr-muted">
          A passkey can sync across devices. Removing it prevents future sign-ins.
          To sign out a lost phone, revoke its session in <.link
            navigate={~p"/settings/mobile-devices"}
            class="text-sr-brand underline"
          >Mobile Devices</.link>.
        </p>
        <ul data-list class="divide-y divide-sr-line"></ul>
        <template>
          <li class="py-3">
            <form method="post" data-rename class="flex flex-wrap items-end gap-2">
              <label class="grow text-xs">
                Passkey name
                <input
                  type="text"
                  name="label"
                  required
                  maxlength="80"
                  class={ui_field_class(class: "w-full")}
                />
              </label>
              <.ui_button type="submit" size="sm" variant="outline">Rename</.ui_button>
              <.ui_button type="button" data-remove size="sm" variant="ghost">Remove</.ui_button>
            </form>
            <p data-used class="mt-1 text-xs text-sr-muted"></p>
          </li>
        </template>
        <p data-unsupported hidden class="text-sm text-sr-muted">
          Open this page at the configured server address in a browser that supports passkeys.
        </p>
        <form method="post" data-enroll hidden>
          <div class="flex flex-wrap items-end gap-3">
            <label class="grow text-sm">
              New passkey name
              <input
                type="text"
                name="label"
                required
                maxlength="80"
                placeholder="Work phone"
                class={ui_field_class(class: "w-full")}
              />
            </label>
            <label class="grow text-sm">
              Current password
              <input
                type="password"
                name="password"
                autocomplete="current-password"
                required
                class={ui_field_class(class: "w-full")}
              />
            </label>
            <.ui_button type="submit" size="sm" variant="primary">Add passkey</.ui_button>
          </div>
        </form>
        <.status />
      </div>
    </section>
    """
  end

  def policy(assigns) do
    ~H"""
    <section
      class="mt-6 sr-ui-card border border-sr-line bg-sr-surface"
      id="passkey-policy"
      phx-hook="Passkeys"
      phx-update="ignore"
      data-mode="policy"
      data-url={~p"/api/v1/auth/passkey-policy"}
      aria-labelledby="passkey-policy-title"
    >
      <div class="sr-ui-card-body">
        <label class="flex items-center justify-between gap-3">
          <span class="text-sm font-semibold" id="passkey-policy-title">
            Allow passkeys for local accounts
          </span>
          <input data-policy class={ui_toggle_class()} type="checkbox" disabled />
        </label>
        <p class="text-sm text-sr-muted">
          Changes take effect immediately. Eligible users can add a passkey in Profile by confirming
          their password. Disabling passkeys retains saved credentials.
        </p>
        <p data-origin-info class="text-sm text-sr-muted"></p>
        <.status />
      </div>
    </section>
    """
  end

  attr :user_id, :string, required: true

  def admin_clear(assigns) do
    ~H"""
    <div
      id={"clear-passkeys-#{@user_id}"}
      phx-hook="Passkeys"
      phx-update="ignore"
      data-mode="clear"
      data-url={~p"/api/v1/users/#{@user_id}/passkeys"}
    >
      <div class="flex items-center justify-between gap-3">
        <div>
          <div class="text-sm font-semibold">Passkeys</div>
          <p class="text-xs opacity-60">Prevent future sign-ins with this user's saved passkeys.</p>
        </div>
        <.ui_button data-clear type="button" size="sm" variant="outline">Remove all passkeys</.ui_button>
      </div>
      <.status />
    </div>
    """
  end

  defp status(assigns) do
    ~H"""
    <p data-status role="status" aria-live="polite" class="text-sm empty:hidden"></p>
    """
  end
end
