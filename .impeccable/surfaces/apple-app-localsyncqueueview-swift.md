---
version: 1
slug: "apple-app-localsyncqueueview-swift"
primary_target: "Apple/App/LocalSyncQueueView.swift"
related_targets: []
---

Mode: Operate. Platform: native SwiftUI iPhone / Apple Silicon Mac. Local extension of the existing Settings hierarchy. Code-led; no new visual identity or raster asset.

## Direction contract

THESIS: Make retained local sync records understandable by separating library leases from transport records; avoid a fabricated combined pending total.
OWN-WORLD: Inherit DESIGN.md: semantic grouped forms, SF typography and symbols, existing teal tint, native navigation and glass chrome.
STORY: The user checks frozen capacity, opens a space, reads provenance and counts, and refreshes; incomplete reads stay explicit.
FIRST VIEWPORT: Native title and refresh toolbar, short explanation, frozen-slot count and read time, then space navigation rows. Detail uses labeled values and explanatory footers.
FORM: Existing settings grouped form, fixed by the narrow task; no concept seed applies to this local extension.
FINISH: unreviewed and undocumented is unfinished; this build ends with the finish review, the verdict, DESIGN.md, and every shipping raster carrying its provenance

Constraints: actual local data; no CKContainer/key-vault access or queue advancement. Empty/error/partial/loading states. Dynamic Type unrestricted. iPhone visual evidence and two themes required; Mac visual remains unverified if capture unavailable. No clearing action until a separately verified preservation/restore protocol exists.
