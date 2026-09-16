# ChatGPT Web Skill Consumer — General

This repository maps one-to-one to `Skill-General` and records **Web selection and host-specific validation only for that source repository**. It must not aggregate Skills from `Skill-Code-Collaboration`, `Skill-Knowledge-Content` or `Skill-Atlassian-Ecosystem`. `Skill-General/skills/<id>/**` remains the sole maintained Skill package source. `SyuanTsai-AI-Instructions` Standard, Catalog, source pins and Lock remain the sole source of selection, compatibility, source commits and release policy. This repository contains no `SKILL.md`, source package, copied policy or independently editable source pin.

The fixed group allowlist is declared in `catalog/group-selection.json`:

- `plan-production-change`
- `verify-data-access-performance`
- `investigate-datadog-logs`
- `manage-notion-ai-memory`

No other Skill may be added implicitly. In particular, `capture-private-course-knowledge`, `review-agent-skills`, Atlassian Skills and Darktide Skills are outside this repository's scope. The group selection also records the immutable central production snapshot separately from the unmerged SYP-221 exploration candidate. Only a later approved, merged central full SHA may be promoted; the candidate never overrides the production Lock.

The first actual Web install exposed a necessary projection check. ChatGPT Web lists `plan-production-change` as installed under Skill ID `6aa9f3522254819192e2c2b21d3f80c4`, and a [Work plan](https://chatgpt.com/c/6aa9f4ba-d3f8-83e9-af92-1d9d23753a44) selected that ID and read the authorized GitHub repository at fixed refs. A Web download preserved the canonical `SKILL.md` raw SHA-256, but its `agents/openai.yaml` differs from source and its export adds `assets/icon.svg`. The transfer/import/edit steps were not directly observed, so the cause of the difference is unproven. Source package bytes and installed export bytes are **not identical**. A Web-specific validation layer is warranted; merely reading a fixed GitHub ref or looking at the installed UI cannot establish full package Pin consistency.

`catalog/web-selection.candidate.json` references one **local, unmerged** central Catalog/Lock candidate and the observed Web Skill ID. It is an exploratory selection, not a production Pin. Central production remains at its current v1 Lock; SYP-221 must wait for SYP-155–159 source migration, gates and approvals. A publishable selection must be rebuilt from a later approved **merged** central full SHA and the source revisions resolved by that Lock. This repository must not turn `117fa5c` into a release authority.

`scripts/verify-web-skill-export.ps1` audits the local candidate artifacts, source package and downloaded Web export without extracting or maintaining a second Skill file. It recomputes central artifact hashes and the Lock's selected Skill content inventory, then compares every source resource to the installed export. `-ForRelease` fails closed on a candidate-only selection, stale artifact or resource mismatch. The verifier does not replace the central Standard v1 generator, Security Gate, source archive validation or Human Approval.

Current deployment access is the human ChatGPT Web **Skills → Create → Upload from your computer** path. `@GitHub` provides on-demand fixed-ref repository reads, not a durable Skill update. SYP-165 needs a tested host installer/importer/API, installed-resource integrity receipt or export, reload/compatibility check and rollback signal before an automatic Web Pin proposal or release can be claimed. The workspace-admin GitHub marketplace importer is documented but was not available on the tested Pro account.
