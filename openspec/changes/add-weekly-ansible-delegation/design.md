## Decisions
A user with schedule management, device read and launch authority delegates only their own current rights. Store a digest of the canonical resolution, owner, group, playbook and weekly time. Limit the lifetime to the binding approval and a finite deployment ceiling. No bearer or raw variables persist. Claim due work once, pause on failure or unknown outcome, and never replay missed weeks. Only a successful previous operation permits another run. A new reviewed delegation replaces revoked or stale authority.

## Rollout
Migrate before starting the evaluator. Disable by revoking delegations. Existing schedule rows cannot enter this path.
