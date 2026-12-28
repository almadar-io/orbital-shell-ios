<!-- Gap ledger for this repo: the source of truth for its open gaps. -->
# orbital-shell-ios — open gaps

Every open gap this repo owns lives here. This file is the source of truth; the monorepo's `docs/Almadar_Gaps.md` only rolls it up.

- **One entry per gap:** `- **<code>** — <what is wrong and where>. <owning package> [mechanical|architectural] — <evidence, prevention rung>`.
- **Codes:** new gaps use this repo's prefix `G-ORBITAL-SHELL-IOS-`. Take the "Next code" below, then bump it in the same edit. Codes are never reused or renamed.
- **Close by deleting.** Remove the entry in the same commit as the fix.

Next code: `G-ORBITAL-SHELL-IOS-010`

- **G-ORBITAL-SHELL-IOS-006** — The sign-in adapter reports an outcome it did not get, or none. orbital-shell-ios [mechanical] — Occurrences in `renderers/native/template/OrbitalSignIn.m`: :79-84 `signOut:nil` throws the error away and sign-out always answers success, so a person told they are signed out may still hold a session that the token listener (:30) brings back; :22-24 a failed token fetch is dropped without a log and the old bearer stays in use (no route tells the program about an identity failure nobody asked for). Reproduction: by reading; make the keychain refuse the sign-out. Fix note: orbital-shell-rust `renderers/dioxus/src/mobile_sign_in.rs` `kind_of` turns `failed` into `unavailable`. Prevention rung: (3) verifiers, a sign-out walk on the native host.
  Pillar: 3. Severity: high.
  Root cause: OK2.
  Evidence: finding.
  Validate-preventable: no.

- **G-ORBITAL-SHELL-IOS-007** — A build without a Firebase config refuses every sign-in at run time and answers sign-out as done, while the host-ask table says iOS answers both. orbital-shell-ios [owner-decision] — `renderers/native/template/OrbitalSignInOff.m:8-15`, `renderers/native/host-asks.json:11-12`: a program with a sign-in button compiles cleanly and can never sign in. No table row or `.lolo` line states a per-build answer. The Android twin is G-ORBITAL-SHELL-ANDROID-005. Reproduction: by reading; compile a program that signs in without `firebaseConfig`. Prevention rung: (2) a compile-time refusal that names the missing option.
  Pillar: 3. Severity: medium.
  Root cause: one-off.
  Evidence: finding.
  Validate-preventable: no.

- **G-ORBITAL-SHELL-IOS-008** — The device bench host answers for the kernel and the server. orbital-shell-ios [mechanical] — `tests/device-bench/main.swift:46`, `:72`, `:82-83`, `:92-94`: it makes up a `404 ""` registration answer, sends INIT to `bootTraits`, drives its own clock and finds failures by substring. It ships in no app; a bench number can come from a path no app takes. Reproduction: by reading. Prevention rung: none in validate; use the kernel's `boot_mounts` and `next_wake_in_ms`.
  Pillar: none. Severity: low.
  Root cause: one-off.
  Evidence: finding.
  Validate-preventable: no.
- **G-ORBITAL-SHELL-IOS-009** [mechanical] — The iPhone app ignores the two screen settings a page's canvas declares (`orientation`, `systemBars`; `std-rasm-surface` knobs of the same names, 2026-12-28): the renderer reads them (`orbital-shell-rust/renderers/dioxus/src/game/screen.rs`), and only Android hands them to the platform. The iOS template allows portrait only (`renderers/native/template/project.yml` `UISupportedInterfaceOrientations`), so a landscape game stays upright. Needs a `platform` module for iOS there (winit's `set_valid_orientations`, `set_prefers_status_bar_hidden`, `set_prefers_home_indicator_hidden`) and the template's list of orientations widened. Owner: orbital-shell-rust dioxus renderer and the iOS template. Reproduction: compile `game/duel/organisms/saif-side.lolo` with `--shell ios --renderer native-gpu` and open it. Prevention rung: (3) a verifier twin of the two phone hosts. Pillar: none. Severity: medium. Root cause: one-off.
  Evidence: finding.
  Validate-preventable: no.
