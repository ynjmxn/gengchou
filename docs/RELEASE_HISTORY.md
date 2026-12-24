# Release history and comparison anchors

Published tags are immutable. During the v2.3 identity migration, the `main`
history was reconstructed without moving already published tags. As a result,
tags `v2.3.2` through `v2.4.0` are not ancestors of current `main`, even though
each published tree has an identical main-line counterpart.

| Published tag | Tag commit | Identical tree on current `main` |
| --- | --- | --- |
| `v2.3.2` | `f2484a2` | `bfaf353` |
| `v2.3.3` | `e8992ce` | `b39e0c7` |
| `v2.3.4` | `576d94a` | `d5fb42a` |
| `v2.4.0` | `e43c80e` | `4a90d60` |
| `v2.4.1` | `159fecf` | `159fecf` (normal ancestry restored) |

The mappings above were verified by comparing Git tree object IDs. No released
content was lost; the discontinuity affects only ancestry-based history and
delta commands.

For a `v2.4.0`-to-`v2.4.1` source comparison, use the main-line anchor:

```powershell
git diff 4a90d60..v2.4.1
```

Do not use `git log v2.4.0..v2.4.1` as the release commit list: it crosses the
recorded discontinuity and includes reconstructed copies of older work.

From `v2.4.1` onward, every release must preserve normal ancestry. The release
workflow verifies that the immediately preceding semantic-version tag is an
ancestor of the new tagged commit. If the gate fails, fix the branch topology;
never move an old tag or rewrite published history.

## Public release notes and historical milestones

Exact published release notes and assets live on GitHub Releases. The
repository keeps only the pending release draft at
`.github/release-notes/next.md` for automation.

| Version | Tag commit | Summary and compatibility notes |
| --- | --- | --- |
| `v2.2.4` / `v2.3.0` | `219adab` / `87ae3ab` | Controlled identity bridge (`v2.2.4`) and retirement (`v2.3.0`). Installs older than `v2.2.4` must run `v2.2.4` twice before upgrading to `v2.3.0+`. |
| `v2.4.2` | `badb412` | Reliability hardening: bounded 4 MiB JSON responses, independent settings/cache revisions, runtime diagnostic log rotation, and release ancestry gates. |
| `v2.5.0` | `0b478f1` | Added Grok provider and fixed WSL probe execution (`-e`). Settings written by `v2.5.0+` with unknown providers are rejected by `v2.4.2` and earlier. |
| `v2.5.1` | `3c123f2` | Provider permission scoping fixes, `LegacyNeedsReview` three-way dialog (`Decide later` default), WSL probe classification, and routine notification styling. |
| `v2.5.2` | `a855962` | Exclusive `instance.lock` single-instance guard, corrupt settings rescue (`settings.json.corrupt`), job-object process-tree timeout, and updater target/version/staging checks. Tagged enum variants tolerant from `v2.5.2+`; `v2.5.1` and earlier reject unknown variants. |
| `v2.5.3` | `f0fd239` | Remembered update state, clickable update notification and detail-popup footer offer. |
| `v2.5.4` | `14e23c0` | Restored Grok Cursor unified session and Antigravity unified Credential Manager quota reads, with redacted Grok/Antigravity error diagnostics. WinGet published (`microsoft/winget-pkgs#515275`). |
