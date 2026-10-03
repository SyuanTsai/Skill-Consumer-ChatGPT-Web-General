# ChatGPT Web Skill Consumer: General

This consumer selects four Skills from the General source repository. Skill package content remains maintained in Skill-General; the central merged Catalog and Lock are the authority for source commits, package hashes, and selection policy.

## Fixed selection and authority

The allowlist in catalog/group-selection.json contains plan-production-change, verify-data-access-performance, investigate-datadog-logs, and manage-notion-ai-memory. The selection is pinned to central commit b632881a827eacea12d46178f89dd0841956915e. The builder reads the Catalog, source pins, and Lock from that Git commit and checks the central origin, source repository, source commit, archive hash, and each selected package content hash.

Do not add Skills from another source repository to this consumer. A selection change must follow an approved central Catalog and Lock update before this consumer is changed.

## Local package and readback

Run scripts/build-general-web-packages.ps1 with the central repository checkout, an output directory that does not already exist, and the codeload ZIP whose SHA-256 matches the selected central Lock. The command creates one deterministic upload ZIP and package manifest per Skill, plus a group manifest. Each ZIP is installed into a temporary local filesystem directory using create-new writes. The builder inventories the installed files from disk, compares their bytes and hashes with the pinned source package, writes a deterministic readback ZIP, then removes the temporary install tree.

The projection contract in catalog/local-projection-contract.json describes this local filesystem roundtrip. The group manifest records liveWebUploadExportVerified as false. A successful local build proves the pinned local package and disk readback; it does not prove a live ChatGPT Web upload, host transformation, UI state, or export. Those host checks require a separate human-mediated Web receipt tied to the same central and source revisions.

## Historical Web evidence

The earlier single-Skill pilot recorded a supported Web update and Git-authoritative rollback. It also observed that the tested host export transformed agents/openai.yaml and generated an icon. Those SYP-166 and SYP-222 records remain in the historical rollout branch. They do not establish a current live Web upload or replace this consumer's merged-Lock local package check.

catalog/web-selection.candidate.json and scripts/verify-web-skill-export.ps1 remain in this repository as supporting artifacts; they do not provide release authority. The General group builder uses the central merged Catalog and Lock for release authority and reads catalog/local-projection-contract.json for local readback validation.
