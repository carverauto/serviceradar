# Design

## Operator flow

Select rows -> Run playbook -> Upgrade Linux packages -> Check or Run on N devices. The review is a persistent panel, accessible by keyboard on a small screen. Show human-readable device and site names. If an inventory is ambiguous, offer only authorized named alternatives to the administrator. Show one actionable explanation per blocked device. Return to the same selection after a fix. The operator can explicitly remove blocked rows and review the resulting exact set.

## Discovery and approval

Use existing authorized catalog and membership reads. Partition selected immutable device IDs by uniquely matching controller, inventory and template. Deduplicate by canonical identity. Never resolve an ambiguous identity by hostname, guess a key, or try multiple credentials. Only approved mappings with verified endpoints qualify. Group approval uses the reviewed membership snapshot including any requested descendants. New members require review. Existing approved scope can serve any unchanged subset.

Resolve the signed or trusted repository source at the controller-observed immutable revision using the configured repository access. Verify repository identity, playbook path and exact bytes using existing safe repository handling. Include execution dependencies, template settings, environment, credential versions, target identities and endpoints in the evidence. Unverifiable or mutable execution inputs block unattended reuse. Calculate hashes and generate a review record server-side. No ticket, TTL, hashes, IDs, secrets or JSON from the operator. A single approval covers the displayed inventory partitions, with individual immutable versions and no partial grants on error. Discovery cannot grant membership or launch rights.

Record an independently revocable, versioned approval through Ash with RBAC, actor, scope and audit history. Revalidate live evidence and current authority before issuing short-lived execution authority. Never extend an expired binding or mint a replacement by impersonating its owner. Revocation, changed evidence, missing permissions, retired devices, holds or unavailable authority block dispatch. Show an exact diff for reapproval. No grandfathering. Preserve existing API confirmation, lease and overlap protections, including weekly reapproval and owner checks. A schedule is a separate action.

## Execution and observability

Use one parent operation with exact per-inventory child plans. Recheck all children before starting. Run serially with explicit failure boundaries. Stop subsequent work on a failed or uncertain mutation. Report partial completion truthfully. Key confirmation and deduplication to actor and immutable preview. A stale preview must never dispatch a replacement plan.

Reuse the AWX event command and safe projections where appropriate. Tie each event to a verified job, controller, dispatch marker and target. Reject unmatched host events. Use a bounded per-job cursor, idempotent writes and backoff. Never accept arbitrary job IDs, raw stdout, arguments, environment, host variables or secret-bearing task text. Render trusted static task labels or a generic stage for unknown content. Retain no_log suppression. Do not infer activity from polling or infer success from silence. Keep optional progress polling independent of enforcement. Recheck read access on refresh, reconnect and CLI follow. An unproven mutation stays held pending separately authorized reconciliation.

Roll out behind a feature toggle. Keep prior paths available and audit decisions without logging secrets. Disabling the UI must preserve existing holds, revocations and history. Roll back by disabling new approvals and launches while retaining evidence and enforcing existing restrictions.
