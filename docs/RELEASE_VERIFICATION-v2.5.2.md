# v2.5.2 updater target-check boundary

This note preserves the design-boundary reference cited in
`src/updater.rs` (`confirm_update_target`).

- `--apply-update` verifies that the target matches the installation either by
  the parent process image path or by matching the helper executable's bytes.
- This narrows the helper's target shape so it cannot be used as a general
  "replace and launch arbitrary path" step, but it does **not** prove that the
  target process started the helper and crosses no privilege boundary.
- That accepted limit and the full set of updater invariants are maintained in
  [`INVARIANTS.md`](INVARIANTS.md).
