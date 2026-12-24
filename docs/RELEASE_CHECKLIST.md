# Release checklist

Use this checklist before creating a version tag. Read
[`INVARIANTS.md`](INVARIANTS.md) before changing a release candidate. If a
comparison crosses `v2.3.2`–`v2.4.0`, use the anchors in
[`RELEASE_HISTORY.md`](RELEASE_HISTORY.md).

## 1. Automated gates

Run all checks against the final candidate commit before tagging:

- `cargo fmt --all -- --check`
- `cargo clippy --all-targets --locked -- -D warnings`
- `cargo test --locked`
- `cargo audit` (with `.cargo/audit.toml` denying warnings). CI and Release
  download the pinned `cargo-audit` 0.22.2 Windows binary from the official
  RustSec release, verify its SHA-256, and fail on the real `cargo-audit`
  exit code. Do not compile `cargo-audit` with the repository `rustc 1.86.0`
  toolchain: `0.22.2` and `0.23.0` declare MSRV 1.88.
- `.\tools\check-retired-identity.ps1`
- `cargo build --locked` (debug build required for updater E2E harness)
- `.\tests\update_ready_inbound_e2e.ps1`
- `.\tests\updater_e2e.ps1 -Scenario Success`
- `.\tests\updater_e2e.ps1 -Scenario ChildExit`
- Build the release binary with both static CRT and path remapping. Setting
  `RUSTFLAGS` or `CARGO_ENCODED_RUSTFLAGS` replaces the
  `.cargo/config.toml` rustflags, so the override must include
  `-C target-feature=+crt-static` together with `--remap-path-prefix` entries
  for the user home directory, the repository root, and the Cargo registry
  source directory. Supply both `\` and `/` forms. Compute those prefixes from
  the build environment; do not commit machine-specific paths. Prefer
  `CARGO_ENCODED_RUSTFLAGS` (`0x1f`-separated) so prefixes may contain spaces.
  Remap broader prefixes first: when several remaps match, `rustc` applies the
  last match.
- `cargo build --release --locked`
- `.\tools\check-portable-runtime.ps1` (rejects external MSVC/UCRT imports and
  absolute repository, home, and Cargo registry source prefixes; success and
  failure output must not print those absolute paths)
- `.\tools\generate-dependency-licenses.ps1 -OutputPath tmp\DEPENDENCY_LICENSES.md`
- Verify the immediately preceding official `vX.Y.Z` tag is an ancestor of `HEAD`
- Inspect `target\release\gengchou.exe` PE properties (`ProductName = Gengchou`,
  `FileVersion` / `ProductVersion` matching the tag, retained upstream copyright,
  and unchanged application icon). The release workflow checks `ProductName`,
  `FileVersion`, `ProductVersion`, numeric version fields, and `LegalCopyright`
  before packaging.

### Additional release-candidate hygiene

- Every new regression test asserts on the production path and is
  mutation-checked (reverting the guarded behavior causes the test to fail).
- For minor releases (`vX.Y.0`), review the pinned Rust toolchain
  (`rust-toolchain.toml`) and principal dependencies; between minor releases,
  update dependencies only for advisories, EOS notices, or reproduced bugs.
- If the release adds a provider or a new `#[serde(tag = ...)]` settings
  variant, document the downgrade consequence in the release notes (see
  `RELEASE_HISTORY.md` for `v2.4.2` and `v2.5.1` compatibility boundaries).
- Before tagging, complete an independent read-only review of the candidate.

## 2. Targeted visual and manual smoke checks

Run the rows applicable to what changed in this release:

- **Compact-surface fixtures**: run `cargo run --locked -- --dump-widget tmp/compact-release-check`
  and inspect theme, warning/error, High Contrast, tooltip, and digit-alignment
  outputs.
- **README previews**: after visible UI or version changes, run
  `.\tools\render-readme-images.ps1`, commit updated `.github/readme/*.png`,
  and verify both READMEs, alt text, and footer version strings match the
  release.
- **Core surfaces and controls**: single-instance hand-off, taskbar widget,
  floating window, provider tray icons (and neutral app-icon fallback), detail
  popup (refresh, pin, position lock, close, keyboard focus), Explorer restart,
  and lock/unlock or RDP recovery.
- **Permission and credential paths**: first-run default-deny prompt,
  per-provider revocation, `LegacyNeedsReview` (`Decide later` default),
  running-only WSL probes, and verification that settings, cache, and
  diagnostics contain no tokens or raw credentials.
- **Localization and branding**: verify `更筹` (zh-CN), `更籌` (zh-TW), and
  `Gengchou` (other locales), and confirm Chinese polling text has no stray
  space after `每`.
- **Update safety**: verify hash verification, version check, target check,
  rollback backup handling, and modal non-blocking behavior on the taskbar.

## 3. Release notes and publishing

- Update `.github/release-notes/next.md` with bilingual (**English** and
  **简体中文**) user-visible release notes and remove `RELEASE_NOTES_TODO`.
- Confirm both READMEs disclose local credential access and provider-only HTTPS
  transmission next to installation, with working links to Data & privacy.
- Confirm the annotated tag `vX.Y.Z` matches `[package].version` in
  `Cargo.toml` and push the tag only after explicit maintainer approval.
- Confirm the release workflow produces 6 assets (`gengchou.exe`,
  `gengchou-windows-x64.zip`, `LICENSE`, `THIRD_PARTY_NOTICES.md`,
  `DEPENDENCY_LICENSES.md`, `SHA256SUMS`), verifies `SHA256SUMS` and GitHub
  artifact attestations on both EXE and ZIP, and publishes the release.
- After publishing, reset `.github/release-notes/next.md` to the template
  placeholder (`RELEASE_NOTES_TODO`) for the next cycle.

## 4. Post-release WinGet hand-off

- Re-download the **public** GitHub release and verify `SHA256SUMS` and
  attestations before preparing manifests; never use a draft or local build.
- Generate the update from the public `gengchou-windows-x64.zip` URL:

  ```powershell
  wingetcreate update ynjmxn.Gengchou --version <version> --urls <public-zip-url> --out manifests
  ```

  Do not use `--submit`. Set `Author` in the locale manifest to
  `ynjmxn, lvfeinan and contributors`, keep `Publisher` unchanged, and ensure
  `Copyright` matches `LegalCopyright` in `Cargo.toml`
  (`Copyright (C) 2025 Craig Constable; modifications Copyright (C) 2026 ynjmxn`).
  Validate the manifests, inspect the full diff, and submit only after approval.
- After merge, confirm `manifests/y/ynjmxn/Gengchou/<version>` exists in the
  public WinGet registry.

Release verification relies on the public ZIP and its published SHA-256, GitHub
attestations, and the WinGet validation pipeline. Clean-profile installation
and a multi-machine physical upgrade matrix are outside the release gate.
