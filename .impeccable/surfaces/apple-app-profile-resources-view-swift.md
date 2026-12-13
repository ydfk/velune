---
version: 1
slug: "apple-app-profile-resources-view-swift"
primary_target: "Apple/App/ProfileResourcesView.swift"
related_targets: ["Apple/App/ProfileResourceDetailView.swift"]
---

Mode: Operate. Prescribed narrow extension of existing profile detail and grouped forms. Code-led; preserve SF semantics, jade tint and system glass navigation. No new identity, seed, comp or product raster assets.

## Direction contract

THESIS: Let the user inspect and refresh this source version's prepared provider resources, while making clear they are for the next connection.
OWN-WORLD: Quiet native grouped sections, source categories, preparation/read timestamps, actual counts and file checksums; same navigation as the existing profile detail.
STORY: Open configuration resources, inspect provider metadata and frozen-file evidence, manually refresh all required resources, retain and label last-read information on failure, and reopen to see the published cache.
FIRST VIEWPORT: Preparation scope first, explicit next-connection boundary, prepared/read times and resource count, direct refresh and read-only reload actions. At large Dynamic Type normal native scrolling remains unrestricted.
FORM: Profile-detail NavigationLink to list then snapshot detail, standard search and buttons, visible update/cancel/error/empty states. No global tab or custom chrome.
FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance

Truth boundaries: provider names/source kinds/formats/counts only; no URL, headers, auth or local source paths in metadata. Counts are declared/frozen content counts, not runtime match statistics or expanded-member browsing. Refresh rebuilds/validates the whole preparation and atomically publishes its cache; raw source, sync membership and current runtime snapshot are unchanged. Cache source revision is checked; late operations cannot populate another profile/version or exited view. Failed or unconfirmed operation does not mean cache is unchanged; old UI is explicitly last-read and can be reloaded. Inline resources need no separate file. Local attachments now use the existing per-source file workflow. External domain/ipcidr MRS is boundedly decoded and frozen into the existing cache/member reader; format labels reflect the source declaration (MRS, text, YAML), not the compiled YAML. Geo DAT/MMDB now uses the same preparation/cache transaction and displays database status, actual format/size/digest without member counts; external classical dependencies appear after preparation. File-backed large rule sets, and download routing beyond the current preparer remain explicit limitations. iPhone light/dark maximum-type, real cache success/failure/reopen and no-cache states required; Mac build only, visual acceptance unverified. Tests use synthetic source/fetcher with real cache/compiler, not mocked successful service outcomes.

Finish record (2026-12-12): fresh reviewer `resources_finish_reviewer` returned `ship` for the bounded iPhone scope, 25 unchanged native viewports; five-section record at `docs/evidence/v030-finish-review.md`. `resources_documenter` added one built-pattern paragraph to existing `DESIGN.md`; no new product raster assets. All stated unverified gates remain open.

Finish record (2026-12-13, v0.42): MRS source-format correction preserves the incumbent code-led form. Two complete iPhone journeys passed together after a test-only scroll correction; 18 unchanged confirmation captures and independent mrs_finish_reviewer disposition ship are recorded in docs/evidence/v042-finish-review.md. Scope is this iPhone path only; no new product raster assets/tokens, and Mac visual/system TUN/CloudKit/full accessibility gates remain open.

Finish record (2026-12-13, v0.43): Geo database categories/status and DAT/MMDB metadata preserve the incumbent form. Independent geo_finish_reviewer disposition ship covers the 32 unchanged iPhone captures in docs/evidence/v043-accepted-screenshots.json; review at docs/evidence/v043-finish-review.md. First functional batch 2/0, screenshot confirmation 1/1 followed by the failed light helper scenario 1/0; final set uses individually passing dark/light scenarios. No new product raster/tokens. Mac visual, real TUN/CloudKit and full accessibility/localization gates remain open.
