---
title: Armis Integration
---

# Armis Integration

ServiceRadar ingests Armis device intelligence to enrich inventory, surface unmanaged assets, and drive risk-based alerting. The integration runs through the embedded sync runtime in the ServiceRadar agent and optionally uses the Faker generator for demos.

## Prerequisites

- Armis API client credentials with read access to your account.
- A ServiceRadar agent with outbound connectivity to the Armis API.
- Armis credentials stored in the integration config (managed through the UI or API).

## Enabling the Integration

1. Create an Armis integration source in **Integrations → New Source** and provide the API URL, client ID, and secret.
2. Ensure a sync-capable agent is connected. If running in Kubernetes, watch `kubectl logs deploy/serviceradar-agent -n <namespace>` for `armis_sync` messages confirming pagination progress.
3. Confirm imported devices in the registry via `srql`:
   `in:devices source:armis sort:risk_score:desc limit:20`.

When Armis supplies site data, sync imports the site code, name and valid
coordinates for [device location](./device-configuration.md#geo-location).

In the metadata summary of an imported device, select **Device ID** to open the
device in Armis. The ID stays plain text if it is `.` or `..`, if the sync
service ID does not match an Armis integration you can read, or if the endpoint
is not a valid URL with a host and a lowercase `https://` or `http://` prefix.
ServiceRadar omits any user name and password in the endpoint address from
the device link.

**Sync service** opens the matching integration's settings only if you have
`settings.integrations.manage`. Otherwise the ID appears as plain text.
ServiceRadar builds both links from the integration configuration and ignores
link targets in stored metadata. **All Metadata** excludes both link targets
from the list, the key count, and the output of **Copy JSON**. The device and
sync service IDs remain visible when present.

## Alerting and Enrichment

- Sync attaches Armis risk scores and device tags; combine them with SNMP status to prioritize outages.
- Use the [Service Port Map](./service-port-map.md) to overlay Armis risk data on topology diagrams.

## Query Labels

Each configured Armis search query can have a label, such as `managed` or `unmanaged`. The agent stores that value on imported inventory devices as `metadata.query_label`, alongside `metadata.integration_type:armis`.

Use SRQL metadata filters to find devices imported by a specific Armis query:

```srql
in:devices metadata.integration_type:armis metadata.query_label:managed
```

```srql
in:devices metadata.integration_type:armis metadata.query_label:unmanaged
```

To list all Armis-imported devices:

```srql
in:devices metadata.integration_type:armis
```

If a label contains spaces, quote it:

```srql
in:devices metadata.integration_type:armis metadata.query_label:"managed devices"
```

If the same device matches multiple Armis queries, `metadata.query_label` reflects the latest sync update for that device. Keep query labels mutually exclusive when you need stable segmentation.

## Troubleshooting

- Authentication failures usually mean expired client secrets—rotate them in the integration config and confirm the agent is online.
- An unreachable or unresponsive Armis API no longer holds a sync open. Each API request is bounded at 30 seconds (10 seconds to connect) and a whole sync run at 10 minutes. A transient request failure (timeout, refused or reset connection, HTTP 408/429/502/503/504) is retried up to 5 attempts with exponential backoff (1 second doubling to 15 seconds, honoring `Retry-After`) within 2 minutes per request, logging a warning per retry; other errors, including 401/403 and malformed responses, are not retried. When retries run out or the run limit is hit, the run ends as partial and the source reports a last sync result of `timeout` (or `failed` for other errors) with the error message, and the next scheduled run proceeds normally.
- Large accounts may hit rate limits; tune `page_size` and enable incremental sync by storing the `last_seen` cursor.
- For ingestion gaps, consult the [Troubleshooting Guide](./troubleshooting-guide.md#armis) and cross-check Faker vs. production statistics.
