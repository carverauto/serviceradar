# Change: Delegate weekly maintenance of a reviewed group

## Why
Operators need recurring package updates without leaving a human bearer credential on a worker.

## What Changes
Introduce an owner-only weekly UTC delegation for one exact group subtree and approved, input-free playbook. Keep legacy schedules disabled. Require fresh review after drift.

## Impact
Extends the configuration API, CLI and core schedule evaluator. Adds durable state and retains existing AWX preflight and actor checks.
