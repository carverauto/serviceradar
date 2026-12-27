# GitHub Alerts

Open Inbound webhooks at `/settings/integrations/webhooks` and configure a
signed GitHub endpoint.
Subscribe to Deployment statuses and Workflow runs in GitHub and ServiceRadar.
Confirm the ping and check Events. Install this pack and enable the desired
rules in Rules. Both start paused and cover every verified GitHub endpoint.

A deployment failure or error opens an incident per endpoint, repository and
environment. A failed or timed out workflow opens one per endpoint, repository,
workflow and branch. A later success in the same group resolves the incident.
Cancellation and pending states are neutral. Repeated failures keep the same
incident open: the 30 day cooldown is the gap before a new failure starts a new
incident.

Installing or enabling the pack never sends notifications. To route these
alerts, open Settings > Notifications with notification permissions. On
Channels, select or create a channel and use Send test. On Routes and
Escalation, pick or create an escalation policy that notifies the channel, then
add a route whose matcher is `alert.title` matches
`^GitHub (deployment|workflow) failed$`. Check the Delivery Log after the next
failure.
