---
version: 1
slug: "apple-app-profile-export-view-swift"
primary_target: "Apple/App/ProfileExportView.swift"
related_targets: ["Apple/App/ProfileDetailView.swift", "Apple/App/ProfileYAMLDocument.swift"]
---

Mode: Operate. Local extension of the existing profile detail and grouped forms. Code-led; inherit SF semantic typography, jade tint and system glass navigation. No new visual world, seed, comp, custom chrome, tokens or product raster.

THESIS: Save or explicitly share an exact read-time YAML copy without changing the profile or current connection.
OWN-WORLD: Existing grouped Form, semantic SF labels, selectable monospaced checksums, ordinary system export/share panels.
STORY: Open profile export, read the saved source version, inspect file name/size/read time/digest, save a YAML or choose a share recipient, retain explicit error/retry and cancellation boundaries.
FIRST VIEWPORT: Explain that YAML is plaintext and external resource files are not included; name encrypted backup as the alternative when encryption is needed. Native scrolling at maximum Dynamic Type.
FORM: Profile detail NavigationLink to grouped read-only export page; separate save and ShareLink actions; no raw-secret preview, clipboard auto-write or fabricated delivery receipt.
FINISH: Record the built result in DESIGN.md and obtain fresh independent native finish review. No new product raster provenance is required; preserve raw XCTest capture provenance.

Truth: exact original bytes including BOM/comments/newlines, never the compiled runtime YAML. Snapshot binds profile/revision/source, stale or removed identities fail; no subscription refresh, Keychain source lookup, resource preparation or library mutation. No local attachment bundle or separate subscription-link sharing in this stage. DataRepresentation uses system Core Transferable; no app-owned plaintext staging file for ShareLink. System recipients, AirDrop transfer, Mac visual and actual device behavior remain unverified until tested. Opening a share panel is not successful delivery.

Finish record (2026-12-13, v0.44): first native batch 0/2 exposed test-only panel-target assumptions; confirmation batch 2/0/0 passed with real system save/import/reopen and cancellation. Independent yaml_export_finish_reviewer disposition ship covers the 12 unchanged captures in docs/evidence/v044-screenshots.json; exact review at docs/evidence/v044-finish-review.md. No new product raster/tokens; external delivery, Mac visual, actual device and full localization/a11y remain unverified.
