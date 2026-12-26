# GitHub Alerts

Open Inbound webhooks at `/settings/integrations/webhooks` and configure a
signed GitHub endpoint.
Subscribe to Deployment statuses and Workflow runs in GitHub and ServiceRadar.
Confirm the ping and check Events. Install this pack and enable the desired
rules in Rules. Both start paused and cover every verified GitHub endpoint.

A deployment failure or error opens an incident per endpoint, repository and
environment. A failed or timed out workflow opens one per endpoint, repository,
workflow and branch. A later success in the same group resolves the incident.
Cancellation and pending states are neutral. Configure notifications separately.
