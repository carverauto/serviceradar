# Change: Run approved playbooks from Devices

## Why

An operator selecting hosts to patch should never have to reconstruct AWX settings, copy a digest or keep renewing a template. When a task stalls they need to see where, whether it started, and what can safely happen next.

## What Changes

- Add **Run playbook** to a device row and the selection toolbar on `/devices`. Show compatible playbooks by name. Pin **Upgrade Linux packages** for eligible Linux devices. A group or playbook shortcut fills in the choices it already knows.
- Show one screen with selected names grouped by site, eligibility, machine account name, expected changes, reboot policy, and the exact scope. **Check** previews effects. **Run on N devices** applies changes. Never silently drop a device or expand a page selection to every search result.
- Let a permitted administrator approve a discovered configuration once, across inventories, with no typed fields. Other operators see **Request approval** when needed. Reuse the approval while its scope and evidence remain valid. Keep run and schedule permissions separate.
- Show per-device AWX task progress, queued time, last observation, failure category and recovery instructions in the operation, with equivalent CLI status. Explicitly distinguish an interrupted update from a confirmed failure before any work.
- Preserve the existing advanced configuration, declarative provisioning and immutable approval history. No automatic execution, reboot, credential provisioning or changes to AWX by discovery.

## Impact

Touches Devices, Ansible operations, provisioning, the controller bridge, API and CLI. Extends the targeting, review and weekly delegation changes. Existing expiring approvals keep their original terms. A new durable approval requires explicit opt-in by an authorized administrator.
