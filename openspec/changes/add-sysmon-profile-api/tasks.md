## 1. Host Health

- [ ] 1.1 Implement authenticated profile operations and a shared `devices`-only target validation and compiler-parity preview boundary across the API and settings UI (covering preview, creation, selector changes and enabling profiles; rejecting unsupported filters, time-only/time-filtered selectors, wrong-entity queries and empty previews; preserving only explicit `in:devices` for deliberate fleet targeting) using the existing profile resource, policies and configuration invalidation.
- [ ] 1.2 Add route confinement, denial, lifecycle, actual matched device UID parity (preview vs Sysmon compiler) and negative selector regression coverage across the API and settings UI, plus explicit `in:devices` fleet targeting coverage.

## 2. Automation

- [ ] 2.1 Add matching commands in both CLIs and document a one-device setup.
- [ ] 2.2 Exercise client requests and failure paths (including rejected selectors, unrelated grants and denied mutations), run focused tests and validate this change.
