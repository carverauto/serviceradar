defmodule ServiceRadarWebNGWeb.Auth.NarrowScopes do
  @moduledoc """
  The authoritative answer to "what may a narrow-scoped bearer token reach".

  Two unrelated scope vocabularies, and the apps' `mobile` scope, flow through `Plugs.ApiAuth`:

    * **Coarse** scopes minted for OAuth2 client-credential integrations --
      `read`, `write`, `admin`, `mcp` (`ServiceRadar.Identity.OAuthClient`
      `:scopes`). These describe a breadth of access, not a single operation,
      and every machine integration holds one.

    * **Narrow** scopes approved by a signed-in CLI user in a browser.
      `AuthorizationSettings` controls which scopes the deployment allows.
      `ServiceRadarWebNGWeb.CliPkce` excludes device-only scopes from web login.

  `ApiAuth` records the granted scope string on `:oauth_token_scope` but does
  not enforce it; enforcement lived only on the two routes that mounted
  `Plugs.RequireOauthScope`. A narrow token was therefore accepted anywhere in
  `/api/v1` that its user's RBAC permitted -- a `dashboard.publish` token could
  stage a plugin package, because staging checks `plugins.stage` on the user and
  never looks at what the token was actually granted for.

  This module closes that by inverting the default: a token holding *only*
  narrow scopes may reach only the routes listed here, and nothing else. New
  routes are unreachable to narrow tokens until someone adds them, which is the
  failure direction we want -- a forgotten entry denies a CLI, it does not
  silently widen a token.

  Coarse-scoped and unscoped callers (API keys, browser sessions, legacy static
  keys) are deliberately untouched: `allowed?/3` passes them through so this
  cannot regress an existing integration. `Plugs.RequireConfigurationScope`
  enforces the requested method for coarse scopes downstream, so a `read`
  grant cannot reach mutations except through its audited read-only POST
  exceptions.
  """

  @coarse_scopes ~w(read write admin mcp)

  # scope => [{method, path matcher}]. Path matchers are compiled regexes so a
  # UUID segment cannot be used to reach a sibling route. Keep these anchored.
  @uuid_segment "[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}"
  @device_uid_segment "[A-Za-z0-9](?:[A-Za-z0-9:._-]|%3[Aa])*"
  @interface_uid_segment "[A-Za-z0-9](?:[A-Za-z0-9:._~-]|%[0-9A-Fa-f]{2})*"
  @routes %{
    # No controller, repository, template, membership approval or grant management.
    # These routes still require the caller's own RBAC permissions.
    "ansible.operate" => [
      {"POST", ~r{\A/api/query\z}},
      {"GET", ~r{\A/api/admin/ansible-operations\z}},
      {"GET", ~r{\A/api/admin/ansible-operations/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/ansible-operations/prepare\z}},
      {"POST", ~r{\A/api/admin/ansible-operations\z}},
      {"GET", ~r{\A/api/admin/ansible-groups/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/ansible-agent-targets\z}},
      {"GET", ~r{\A/api/admin/ansible-weekly\z}},
      {"POST", ~r{\A/api/admin/ansible-weekly/prepare\z}},
      {"POST", ~r{\A/api/admin/ansible-weekly\z}},
      {"DELETE", ~r{\A/api/admin/ansible-weekly/#{@uuid_segment}\z}}
    ],
    "dashboard.publish" => [
      {"POST", ~r{^/api/v1/dashboard-packages$}},
      {"POST", ~r{^/api/v1/dashboard-packages/[^/]+/enable$}},
      {"POST", ~r{^/api/v1/dashboard-packages/[^/]+/disable$}}
    ],
    "snmp.read" => [
      {"GET", ~r{\A/api/devices/[A-Za-z0-9](?:[A-Za-z0-9:._-]|%3[Aa])*/snmp\z}}
    ],
    "devices.location" => [
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/location\z}},
      {"PATCH", ~r{\A/api/v1/devices/#{@device_uid_segment}/location\z}},
      {"DELETE", ~r{\A/api/v1/devices/#{@device_uid_segment}/location\z}}
    ],
    "topology.read" => [
      {"GET", ~r{\A/api/v1/topology/replay\z}}
    ],
    "visibility.read" => [
      {"GET", ~r{\A/api/v1/visibility/summary\z}},
      {"GET", ~r{\A/api/v1/visibility/protocols\z}},
      {"GET", ~r{\A/api/v1/visibility/classification\z}},
      {"GET", ~r{\A/api/v1/visibility/fingerprints\z}},
      {"GET", ~r{\A/api/v1/visibility/sensors\z}},
      {"GET", ~r{\A/api/v1/visibility/changes\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/visibility\z}}
    ],
    "optical.read" => [
      {"GET", ~r{\A/api/v1/transceivers\z}},
      {"GET", ~r{\A/api/v1/optical-health\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/optical-health\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/hardware-health\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/sensors\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/hardware-entities\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/hardware-resources\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/availability-heatmap\z}}
    ],
    "accounting.read" => [
      {"GET", ~r{\A/api/v1/billing/accounts\z}},
      {"GET", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}/periods\z}},
      {"GET", ~r{\A/api/v1/billing/periods/#{@uuid_segment}/statement\.pdf\z}},
      {"GET", ~r{\A/api/v1/accounting/backbone-groups\z}},
      {"GET", ~r{\A/api/v1/accounting/backbone-groups/#{@uuid_segment}/series\z}},
      {"GET", ~r{\A/api/v1/accounting/interfaces/#{@interface_uid_segment}/dual-axis\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/power\z}},
      {"GET", ~r{\A/api/v1/power/topology\z}},
      {"GET", ~r{\A/api/v1/power/topology/edges\z}},
      {"GET", ~r{\A/api/v1/power/accounts\z}},
      {"GET", ~r{\A/api/v1/power/billing-accounts\z}},
      {"GET", ~r{\A/api/v1/power/billing-accounts/#{@uuid_segment}/periods\z}},
      {"GET", ~r{\A/api/v1/power/billing-periods/#{@uuid_segment}/statement\.pdf\z}}
    ],
    "accounting.manage" => [
      {"GET", ~r{\A/api/v1/billing/accounts\z}},
      {"POST", ~r{\A/api/v1/billing/accounts\z}},
      {"GET", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}/ports\z}},
      {"DELETE", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}/ports/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}/periods\z}},
      {"POST", ~r{\A/api/v1/billing/accounts/#{@uuid_segment}/periods/finalize\z}},
      {"GET", ~r{\A/api/v1/billing/periods/#{@uuid_segment}/statement\.pdf\z}},
      {"POST", ~r{\A/api/v1/billing/periods/#{@uuid_segment}/send\z}},
      {"GET", ~r{\A/api/v1/accounting/backbone-groups\z}},
      {"POST", ~r{\A/api/v1/accounting/backbone-groups\z}},
      {"GET", ~r{\A/api/v1/accounting/backbone-groups/#{@uuid_segment}/series\z}},
      {"GET", ~r{\A/api/v1/accounting/interfaces/#{@interface_uid_segment}/dual-axis\z}},
      {"POST", ~r{\A/api/v1/accounting/billing-periods/#{@uuid_segment}/email-statement\z}},
      {"GET", ~r{\A/api/v1/devices/#{@device_uid_segment}/power\z}},
      {"GET", ~r{\A/api/v1/power/topology\z}},
      {"GET", ~r{\A/api/v1/power/topology/edges\z}},
      {"POST", ~r{\A/api/v1/power/topology/edges\z}},
      {"PATCH", ~r{\A/api/v1/power/topology/edges/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/v1/power/topology/edges/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/power/accounts\z}},
      {"POST", ~r{\A/api/v1/power/accounts\z}},
      {"PATCH", ~r{\A/api/v1/power/accounts/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/power/billing-accounts\z}},
      {"POST", ~r{\A/api/v1/power/billing-accounts\z}},
      {"PATCH", ~r{\A/api/v1/power/billing-accounts/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/power/billing-accounts/#{@uuid_segment}/periods\z}},
      {"POST", ~r{\A/api/v1/power/billing-accounts/#{@uuid_segment}/periods/finalize\z}},
      {"GET", ~r{\A/api/v1/power/billing-periods/#{@uuid_segment}/statement\.pdf\z}},
      {"POST", ~r{\A/api/v1/power/billing-periods/#{@uuid_segment}/send\z}}
    ],
    "routing.read" => [
      {"GET", ~r{\A/api/v1/routing/bgp\z}},
      {"GET", ~r{\A/api/v1/routing/igp\z}},
      {"GET", ~r{\A/api/v1/routing/bfd\z}},
      {"GET", ~r{\A/api/v1/routing/l2vpn\z}}
    ],
    "l2.read" => [
      {"GET", ~r{\A/api/v1/l2/vlans\z}},
      {"GET", ~r{\A/api/v1/l2/stp\z}},
      {"GET", ~r{\A/api/v1/l2/arp\z}},
      {"GET", ~r{\A/api/v1/l2/fdb\z}},
      {"GET", ~r{\A/api/v1/l2/lags\z}},
      {"GET", ~r{\A/api/v1/ipam/subnets\z}},
      {"GET", ~r{\A/api/v1/subnets/explore\z}}
    ],
    "snmp.walk" => [
      {"POST", ~r{\A/api/v1/snmp/walk\z}},
      {"GET", ~r{\A/api/v1/snmp/walk/#{@uuid_segment}\z}}
    ],
    "gnmi.probe" => [
      {"POST", ~r{\A/api/v1/gnmi/capabilities/probe\z}}
    ],
    "ncm.read" => [
      {"GET", ~r{\A/api/v1/ncm/profiles\z}},
      {"GET", ~r{\A/api/v1/ncm/revisions\z}},
      {"GET", ~r{\A/api/v1/ncm/revisions/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/ncm/captures\z}},
      {"GET", ~r{\A/api/v1/ncm/stanzas\z}},
      {"GET", ~r{\A/api/v1/ncm/diff\z}},
      {"GET", ~r{\A/api/v1/ncm/search\z}},
      {"POST", ~r{\A/api/v1/ncm/search\z}},
      {"GET", ~r{\A/api/v1/ncm/scripts\z}},
      {"POST", ~r{\A/api/v1/ncm/scripts/#{@uuid_segment}/preview\z}},
      {"GET", ~r{\A/api/v1/ncm/capabilities\z}},
      {"GET", ~r{\A/api/v1/ncm/diagnostics\z}},
      {"POST", ~r{\A/api/v1/ncm/diagnostics/#{@uuid_segment}/preview\z}},
      {"GET", ~r{\A/api/v1/ncm/executions\z}},
      {"GET", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/v1/ncm/compliance/packs\z}},
      {"GET", ~r{\A/api/v1/ncm/compliance/results\z}},
      {"GET", ~r{\A/api/v1/ncm/devices/[^/]+/effective-credential\z}}
    ],
    "ncm.operate" => [
      {"POST", ~r{\A/api/v1/ncm/capture\z}},
      {"POST", ~r{\A/api/v1/ncm/capabilities\z}},
      {"POST", ~r{\A/api/v1/ncm/profiles\z}},
      {"PATCH", ~r{\A/api/v1/ncm/profiles/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/v1/ncm/scripts\z}},
      {"POST", ~r{\A/api/v1/ncm/diagnostics\z}},
      {"POST", ~r{\A/api/v1/ncm/executions\z}},
      {"GET", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}/pause\z}},
      {"POST", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}/resume\z}},
      {"POST", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}/cancel\z}},
      {"POST", ~r{\A/api/v1/ncm/devices/[^/]+/test-access\z}}
    ],
    "ncm.restore" => [
      {"PATCH", ~r{\A/api/v1/ncm/capabilities\z}},
      {"POST", ~r{\A/api/v1/ncm/executions/#{@uuid_segment}/approve\z}},
      {"POST", ~r{\A/api/v1/ncm/restore\z}},
      {"POST", ~r{\A/api/v1/ncm/compliance/packs\z}},
      {"POST", ~r{\A/api/v1/ncm/devices/[^/]+/credential-override\z}}
    ],
    "sysmon.manage" => [
      {"GET", ~r{\A/api/admin/sysmon-profiles\z}},
      {"POST", ~r{\A/api/admin/sysmon-profiles\z}},
      {"POST", ~r{\A/api/admin/sysmon-profiles/preview\z}},
      {"GET", ~r{\A/api/admin/sysmon-profiles/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/sysmon-profiles/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/sysmon-profiles/#{@uuid_segment}\z}}
    ],
    "gnmi.manage" => [
      {"GET", ~r{\A/api/admin/gnmi-profiles\z}},
      {"POST", ~r{\A/api/admin/gnmi-profiles\z}},
      {"POST", ~r{\A/api/admin/gnmi-profiles/sync\z}},
      {"POST", ~r{\A/api/admin/gnmi-profiles/preview\z}},
      {"GET", ~r{\A/api/admin/gnmi-profiles/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/gnmi-profiles/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/gnmi-profiles/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/admin/gnmi-assignments\z}},
      {"GET", ~r{\A/api/admin/gnmi-assignments/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/devices/#{@device_uid_segment}/gnmi/collection\z}},
      {"PUT", ~r{\A/api/devices/#{@device_uid_segment}/gnmi/collection\z}},
      {"DELETE", ~r{\A/api/devices/#{@device_uid_segment}/gnmi/collection\z}},
      {"PUT", ~r{\A/api/devices/#{@device_uid_segment}/interfaces/#{@interface_uid_segment}/gnmi\z}},
      {"POST", ~r{\A/api/devices/#{@device_uid_segment}/interfaces/gnmi/bulk\z}},
      {"POST", ~r{\A/api/v1/gnmi/capabilities/probe\z}},
      {"GET", ~r{\A/api/admin/network-credential-rules\z}},
      {"GET", ~r{\A/api/admin/network-credential-secrets\z}}
    ],
    # The bundle upload itself (`PUT /api/plugin-packages/:id/blob`) is absent on
    # purpose: it runs on the `:api` pipeline and is gated by the short-TTL
    # storage token minted by `upload-url`, never by a user bearer token, so it
    # never reaches this plug.
    "plugin.publish" => [
      {"GET", ~r{^/api/admin/plugin-packages/[^/]+$}},
      {"POST", ~r{^/api/admin/plugin-packages$}},
      {"POST", ~r{^/api/admin/plugin-packages/[^/]+/upload-url$}}
    ],
    # Edge onboarding from the CLI: agent edge packages, collectors, the NATS
    # account view, edge sites (NATS leaf servers) and a read-only agent list.
    # Package/collector `download` and `bundle` run on token-gated pipelines
    # (download token, not a user bearer) and never reach this plug.
    "edge.manage" => [
      {"GET", ~r{^/api/admin/edge-packages$}},
      {"POST", ~r{^/api/admin/edge-packages$}},
      {"GET", ~r{^/api/admin/edge-packages/defaults$}},
      {"GET", ~r{^/api/admin/edge-packages/[^/]+$}},
      {"DELETE", ~r{^/api/admin/edge-packages/[^/]+$}},
      {"POST", ~r{^/api/admin/edge-packages/[^/]+/revoke$}},
      {"GET", ~r{^/api/admin/collectors$}},
      {"POST", ~r{^/api/admin/collectors$}},
      {"GET", ~r{^/api/admin/collectors/grants$}},
      {"GET", ~r{^/api/admin/collectors/[^/]+$}},
      {"GET", ~r{^/api/admin/collectors/[^/]+/instances$}},
      {"POST", ~r{^/api/admin/collectors/[^/]+/revoke$}},
      {"POST", ~r{^/api/admin/collectors/[^/]+/reenroll$}},
      {"POST", ~r{^/api/admin/collectors/[^/]+/instances/[^/]+/revoke$}},
      {"GET", ~r{^/api/admin/nats/account$}},
      {"GET", ~r{^/api/admin/nats/credentials$}},
      {"GET", ~r{^/api/admin/managed-components/[^/]+$}},
      {"POST", ~r{^/api/admin/managed-components$}},
      {"POST", ~r{^/api/admin/managed-components/[^/]+/rotate$}},
      {"GET", ~r{^/api/admin/edge-sites$}},
      {"POST", ~r{^/api/admin/edge-sites$}},
      {"GET", ~r{^/api/admin/edge-sites/[^/]+$}},
      {"DELETE", ~r{^/api/admin/edge-sites/[^/]+$}},
      {"POST", ~r{^/api/admin/edge-sites/[^/]+/bundle$}},
      {"POST", ~r{^/api/admin/edge-sites/[^/]+/nats-leaf-addon$}},
      {"GET", ~r{^/api/admin/agents$}},
      {"GET", ~r{^/api/admin/agents/edge-pipeline-readiness$}},
      {"POST", ~r{^/api/admin/agents/[^/]+/retire$}},
      {"DELETE", ~r{^/api/admin/agents/[^/]+$}},
      {"GET", ~r{^/api/admin/version$}}
    ],
    "plugins.manage" => [
      {"GET", ~r{^/api/admin/plugins$}},
      {"GET", ~r{^/api/admin/plugins/[^/]+$}},
      {"GET", ~r{^/api/admin/plugin-packages$}},
      {"GET", ~r{^/api/admin/plugin-packages/[^/]+$}},
      {"GET", ~r{^/api/admin/plugin-assignments$}},
      {"POST", ~r{^/api/admin/plugin-assignments$}},
      {"GET", ~r{^/api/admin/plugin-assignments/[^/]+$}},
      {"PATCH", ~r{^/api/admin/plugin-assignments/[^/]+$}},
      {"DELETE", ~r{^/api/admin/plugin-assignments/[^/]+$}},
      {"GET", ~r{^/api/admin/network-credential-secrets$}},
      {"POST", ~r{^/api/admin/network-credential-secrets$}},
      {"GET", ~r{^/api/admin/network-credential-secrets/[^/]+$}},
      {"PATCH", ~r{^/api/admin/network-credential-secrets/[^/]+$}},
      {"POST", ~r{^/api/admin/network-credential-secrets/[^/]+/rotate$}},
      {"GET", ~r{^/api/admin/network-credential-rules$}},
      {"POST", ~r{^/api/admin/network-credential-rules$}},
      {"GET", ~r{^/api/admin/network-credential-rules/[^/]+$}},
      {"PATCH", ~r{^/api/admin/network-credential-rules/[^/]+$}},
      {"POST", ~r{^/api/admin/network-credential-rules/[^/]+/enable$}},
      {"POST", ~r{^/api/admin/network-credential-rules/[^/]+/disable$}},
      {"GET", ~r{^/api/admin/ansible-controllers$}},
      {"POST", ~r{^/api/admin/ansible-controllers$}},
      {"GET", ~r{^/api/admin/ansible-controllers/[^/]+$}},
      {"PATCH", ~r{^/api/admin/ansible-controllers/[^/]+$}},
      {"POST", ~r{^/api/admin/ansible-controllers/[^/]+/enable$}},
      {"POST", ~r{^/api/admin/ansible-controllers/[^/]+/disable$}}
    ],
    # The notifications admin API (/api/admin/notifications/**) is reachable by a
    # browser session or user API key (read for GET, write or admin to mutate) and
    # by a CLI token granted this scope, which an administrator must first add to
    # AuthorizationSettings.cli_allowed_scopes. The mobile and mcp grants are
    # deliberately not admitted: mobile is confined to /api/mobile/** and mcp
    # tools reach notifications through the shared services behind /mcp. Every
    # route still requires the caller's own notifications RBAC permission.
    "notifications.manage" => [
      {"GET", ~r{\A/api/admin/notifications/channels\z}},
      {"POST", ~r{\A/api/admin/notifications/channels\z}},
      {"POST", ~r{\A/api/admin/notifications/channels/test-send\z}},
      {"GET", ~r{\A/api/admin/notifications/channels/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/notifications/channels/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/notifications/channels/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/notifications/channels/#{@uuid_segment}/(enable|disable|test-send)\z}},
      {"GET", ~r{\A/api/admin/notifications/silences\z}},
      {"POST", ~r{\A/api/admin/notifications/silences\z}},
      {"GET", ~r{\A/api/admin/notifications/silences/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/notifications/silences/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/notifications/silences/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/notifications/silences/#{@uuid_segment}/cancel\z}},
      {"GET", ~r{\A/api/admin/notifications/providers\z}},
      {"POST", ~r{\A/api/admin/notifications/providers/upload\z}},
      {"GET", ~r{\A/api/admin/notifications/providers/#{@uuid_segment}(/versions)?\z}},
      {"POST", ~r{\A/api/admin/notifications/providers/#{@uuid_segment}/(enable|disable|rollback)\z}},
      {"GET", ~r{\A/api/admin/notifications/routes\z}},
      {"POST", ~r{\A/api/admin/notifications/routes\z}},
      {"POST", ~r{\A/api/admin/notifications/routes/(reorder|preview)\z}},
      {"GET", ~r{\A/api/admin/notifications/routes/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/notifications/routes/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/notifications/routes/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/notifications/routes/#{@uuid_segment}/(enable|disable)\z}},
      {"GET", ~r{\A/api/admin/notifications/escalation-policies\z}},
      {"POST", ~r{\A/api/admin/notifications/escalation-policies\z}},
      {"GET", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}\z}},
      {"PATCH", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}\z}},
      {"POST", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/(enable|disable)\z}},
      {"POST", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps(/reorder)?\z}},
      {"PATCH", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps/#{@uuid_segment}\z}},
      {"DELETE", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps/#{@uuid_segment}/channels\z}},
      {"POST", ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps/#{@uuid_segment}/channels\z}},
      {"DELETE",
       ~r{\A/api/admin/notifications/escalation-policies/#{@uuid_segment}/steps/#{@uuid_segment}/channels/#{@uuid_segment}\z}},
      {"GET", ~r{\A/api/admin/notifications/deliveries\z}},
      {"GET", ~r{\A/api/admin/notifications/deliveries/#{@uuid_segment}\z}}
    ],
    # The iOS and Android apps, signed in as a user through /oauth/authorize.
    # Lists each route an app calls, so a stolen phone token never reaches
    # administration however privileged its user is.
    "mobile" => [
      {"GET", ~r{^/api/mobile/v1/bootstrap$}},
      {"GET", ~r{^/api/mobile/v1/dashboards$}},
      {"GET", ~r{^/api/mobile/v1/dashboards/search$}},
      {"POST", ~r{^/api/mobile/v1/dashboards/favorite$}},
      {"GET", ~r{^/api/mobile/v1/dashboards/authored/[^/]+$}},
      {"POST", ~r{^/api/mobile/v1/dashboards/authored/[^/]+/panels/[^/]+/data$}},
      {"GET", ~r{^/api/mobile/v1/dashboards/package/[^/]+$}},
      {"POST", ~r{^/api/mobile/v1/dashboards/package/[^/]+/panels/[^/]+/data$}},
      {"POST", ~r{^/api/mobile/v1/dashboards/package/[^/]+/panels/[^/]+/layers/[^/]+/data$}},
      {"POST", ~r{^/api/mobile/v1/alerts/(?!bulk/)[^/]+/(acknowledge|snooze|unsnooze|resolve)$}},
      {"POST", ~r{^/api/mobile/v1/alerts/bulk/(acknowledge|snooze|unsnooze)$}},
      {"POST", ~r{^/api/mobile/v1/diagnostics/mtr$}},
      {"POST", ~r{^/api/mobile/v1/diagnostics/mtr/bulk$}},
      {"POST", ~r{^/api/mobile/v1/cameras/[^/]+/playback$}},
      {"GET", ~r{^/api/mobile/v1/cameras/[^/]+/ptz$}},
      {"POST", ~r{^/api/mobile/v1/cameras/[^/]+/ptz/(move|hold|stop|preset|release)$}},
      {"POST", ~r{^/api/query$}},
      {"GET", ~r{^/api/srql/catalog$}},
      {"GET", ~r{^/api/devices/[^/]+/classification$}},
      {"GET", ~r{^/api/cameras/search$}},
      {"GET", ~r{^/api/cameras/[^/]+/snapshot$}},
      {"GET", ~r{^/api/cameras/[^/]+/timeline$}},
      {"GET", ~r{^/api/cameras/[^/]+/timeline/clips$}},
      {"GET", ~r{^/api/cameras/[^/]+/timeline/overlays$}},
      {"GET", ~r{^/api/cameras/[^/]+/timeline/thumbnails/block/[^/]+$}},
      {"POST", ~r{^/api/camera-relay-sessions$}},
      {"GET", ~r{^/api/camera-relay-sessions/[^/]+$}},
      {"POST", ~r{^/api/camera-relay-sessions/[^/]+/close$}},
      {"POST", ~r{^/api/camera-relay-sessions/[^/]+/webrtc/session$}},
      {"GET", ~r{^/api/camera-relay-sessions/[^/]+/webrtc/session/[^/]+$}},
      {"DELETE", ~r{^/api/camera-relay-sessions/[^/]+/webrtc/session/[^/]+$}},
      {"POST", ~r{^/api/camera-relay-sessions/[^/]+/webrtc/session/[^/]+/(answer|candidates)$}}
    ],
    # Short-lived bearer tokens minted over the private control-plane runtime
    # listener for declarative Terraform settings restore after cluster rebuild.
    # Strictly confined to the four terraform-provider-serviceradar resource
    # families (never secret rotation, playbook execution, plugins, or users).
    "settings.restore" => [
      {"GET", ~r{^/api/admin/network-credential-secrets$}},
      {"POST", ~r{^/api/admin/network-credential-secrets$}},
      {"GET", ~r{^/api/admin/network-credential-secrets/[^/]+$}},
      {"PATCH", ~r{^/api/admin/network-credential-secrets/[^/]+$}},
      {"DELETE", ~r{^/api/admin/network-credential-secrets/[^/]+$}},
      {"GET", ~r{^/api/admin/network-credential-rules$}},
      {"POST", ~r{^/api/admin/network-credential-rules$}},
      {"GET", ~r{^/api/admin/network-credential-rules/[^/]+$}},
      {"PATCH", ~r{^/api/admin/network-credential-rules/[^/]+$}},
      {"DELETE", ~r{^/api/admin/network-credential-rules/[^/]+$}},
      {"POST", ~r{^/api/admin/network-credential-rules/[^/]+/enable$}},
      {"POST", ~r{^/api/admin/network-credential-rules/[^/]+/disable$}},
      {"GET", ~r{^/api/admin/ansible-controllers$}},
      {"POST", ~r{^/api/admin/ansible-controllers$}},
      {"GET", ~r{^/api/admin/ansible-controllers/[^/]+$}},
      {"PATCH", ~r{^/api/admin/ansible-controllers/[^/]+$}},
      {"DELETE", ~r{^/api/admin/ansible-controllers/[^/]+$}},
      {"POST", ~r{^/api/admin/ansible-controllers/[^/]+/enable$}},
      {"POST", ~r{^/api/admin/ansible-controllers/[^/]+/disable$}},
      {"GET", ~r{^/api/admin/ansible-repositories$}},
      {"POST", ~r{^/api/admin/ansible-repositories$}},
      {"GET", ~r{^/api/admin/ansible-repositories/[^/]+$}},
      {"PATCH", ~r{^/api/admin/ansible-repositories/[^/]+$}},
      {"DELETE", ~r{^/api/admin/ansible-repositories/[^/]+$}}
    ]
  }

  @doc "Every narrow scope this deployment knows how to enforce."
  @spec known() :: [String.t()]
  def known, do: Map.keys(@routes)

  @doc """
  The narrow scopes a CLI authorization policy may allow: every known scope
  except the apps' `mobile` and the control-plane-minted `settings.restore`.
  """
  @spec cli() :: [String.t()]
  def cli, do: known() -- ["mobile", "settings.restore"]

  @doc "The coarse client-credential scopes, which this module does not constrain."
  @spec coarse() :: [String.t()]
  def coarse, do: @coarse_scopes

  @doc """
  Routes reachable by `scope`, as `{method, regex}` pairs. Used by tests to
  assert that the routes mounting `RequireOauthScope` and the entries here have
  not drifted apart.
  """
  @spec routes(String.t()) :: [{String.t(), Regex.t()}]
  def routes(scope) when is_binary(scope), do: Map.get(@routes, scope, [])

  @doc """
  True when a token granted `scopes` may reach `method` `path`.

  Passes through anything that is not a narrow-only token: an empty scope set
  (API key, session, or a token with no scopes claim) and any set holding a
  coarse scope. Narrow-only sets must match an allowlisted route.
  """
  @spec allowed?([String.t()], String.t(), String.t()) :: boolean()
  def allowed?(scopes, method, path) when is_list(scopes) and is_binary(method) and is_binary(path) do
    cond do
      scopes == [] -> true
      Enum.any?(scopes, &(&1 in @coarse_scopes)) -> true
      true -> Enum.any?(scopes, &scope_allows?(&1, method, path))
    end
  end

  def allowed?(_scopes, _method, _path), do: false

  @doc "Splits a space-separated scope claim into a list."
  @spec parse(String.t() | nil) :: [String.t()]
  def parse(nil), do: []

  def parse(value) when is_binary(value), do: String.split(value, ~r/\s+/, trim: true)

  def parse(_value), do: []

  defp scope_allows?(scope, method, path) do
    scope
    |> routes()
    |> Enum.any?(fn {allowed_method, matcher} ->
      allowed_method == method and Regex.match?(matcher, path)
    end)
  end
end
