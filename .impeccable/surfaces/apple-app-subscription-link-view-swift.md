---
version: 1
slug: "apple-app-subscription-link-view-swift"
primary_target: "Apple/App/SubscriptionLinkView.swift"
related_targets: ["Apple/App/ProfileDetailView.swift", "Apple/App/SubscriptionLinkShareItem.swift"]
---

Mode: Operate. Local profile-detail extension, code-led; inherit semantic SF typography, jade tint, system glass navigation and grouped Form. No new visual world, comp, seed, tokens or decorative raster.

THESIS: Explicitly copy or share a complete saved subscription address without refreshing or changing the profile.
OWN-WORLD: Existing native grouped Form and system ShareLink; functional black-and-white QR with white quiet zone.
STORY: Open a subscription, read its address privately, explicitly reveal/copy/share or generate a QR, dismiss with no delivery claim.
FIRST VIEWPORT: Explain what is shared and its token sensitivity; show read-time metadata and a reveal control; full address and QR remain hidden until requested. Natural scrolling at maximum Dynamic Type.
FORM: Subscription-only NavigationLink in profile export section. Copy, text share and QR generation have distinct actions; QR shares PNG, long addresses keep full text alternatives.
FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance

Truth: one actor read binds subscription identity and credential; no network refresh or mutation. Clipboard writes only from explicit copy; no clipboard reads or delayed overwrite. Closing/background discards view-owned plaintext/QR and fences late replies. Native screenshots use synthetic addresses. This stage generates QR, but QR receiving/scanning, protocol URI import, external delivery and Mac visual remain pending.

Finish record (2026-12-13, v0.45): independent retry returned recapture for one obscured recovery sentence; same-path full recapture and targeted dark/long journeys pass 2/0/0. Full review then ship over all17 raw PNGs in docs/evidence/v045-screenshots.json; review at docs/evidence/v045-finish-review.md. Light passes in confirmation (group2/1); dark and long pass in targeted2/0; no whole-group3/0 claim. Initial reviewer service usage-limit failure produced no verdict and was disclosed. Mac Vision cross-checks two screen images and two actual Transferable PNGs; not camera or iPhone Vision proof.
