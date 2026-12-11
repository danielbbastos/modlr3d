---
name: crpp-gemini
description: The house workflow for any code change in modlr3d (Gemini / Antigravity), from brief to pull request — delegate coding to a `flash` subagent, verify (unit tests + Release build), polish with approval, sync docs, commit, run a 2-reviewer local review loop (`hydrogen` medium), and open the PR on `origin` (`danielbbastos/modlr3d`).
---

# Shipping a change in modlr3d (Gemini)

Usage: `/crpp-gemini [in branch <branch-name>]`

Every code change goes through these steps in order. Skipping one needs the user's say-so.

## 1. Plan, branch, and brief

- Read the relevant code, `docs/STATUS_AND_NEXT_STEPS.md`, and any active internal plan file in `.plans/` (such as `.plans/KERNEL_SPEED_PLAN.md`).
- **Verify Correct Branch** before any commit operations:
  - If `in branch <branch-name>` was passed, switch to it (creating it off `origin/main` or `main` if it does not exist).
  - Otherwise check `git branch --show-current`: confirm it is a feature/fix/chore branch (`feat/…`, `fix/…`, or `chore/…`) matching the current task.
  - **Never commit on `main`.** If on `main` or if the current branch does not match the task, stop and ask the user to confirm before switching or creating a branch.

## 2. Code — with a `flash` coder subagent

Delegate the implementation to a lower-tier coder subagent (`invoke_subagent` with `TypeName: "self"`, `Model: "flash"`, `Role: "Coder"`) — or implement in the main session if subagents are unavailable — with a self-contained brief specifying:

- the goal and exact behavior;
- the files, types, and functions involved, plus the chosen approach;
- the unit tests (and benchmarks if applicable) to add or update, and what "done" looks like;
- rules: geometry through `KernelOps`/`OCCTKernel`, mutations through `DocumentCommand`, editor state through `EditorViewModel`, pure-value unit tests (never `DocumentSession` or `ModelContainer`), reset `DEBUG` switches in `tearDown`/`defer`, and what it must NOT touch (`modlr3d.xcodeproj/project.pbxproj`, `modlr3d/Localizable.xcstrings`, `modlr3d.xcodeproj/xcshareddata/`, `.plans/` vs `docs/`, git commit/push, and the no-third-party-material rule in Step 6, or AI attribution).

Independent pieces may go to parallel `flash` subagents as long as no two touch the same files. Do not write the bulk of the code in the main session when subagents are available; small fixes found during verification (Step 3) and polish (Step 4) are fine inline.

## 3. Verify

Never take the subagent's report on trust.

- Inspect all tracked (`git diff`), staged (`git diff --cached`), and untracked (`git status --short` + read new files) changes against the brief.
- Build and run the **unit test suite ONLY** (UI tests run only once per release, not per PR):
  - `-only-testing:modlr3dTests -parallel-testing-enabled NO`
  - `IPHONEOS_DEPLOYMENT_TARGET=26.0`
  - Target a non-booted unique simulator by name or ID, e.g. `platform=iOS Simulator,name=iPad Air 11-inch (M2),OS=26.0.1` — never reinstall or relaunch over a booted simulator the user may be using.
- Run a Release build check on `arm64` simulator (`ONLY_ACTIVE_ARCH=YES` — `ThirdParty/OCCT.xcframework`'s simulator slice is `arm64`-only) to verify `#if !DEBUG` / Release parity.

## 4. Polish (with approval gate)

Stage the intended code/test files by name (never `modlr3d.xcodeproj/project.pbxproj`, `modlr3d/Localizable.xcstrings`, `modlr3d.xcodeproj/xcshareddata/`, or `.plans/`), then review the staged Swift and Obj-C++ diff:

- Check for simplification opportunities (`guard let` early returns, keypath shorthand where clearer, deduplicated validation/branching), dead code, leftover debug prints, `#if DEBUG`-only declarations leaking into Release, missing `tearDown`/`defer` resets for `DEBUG` toggles, and non-obvious "why" comments.
- Confirm architecture seams were respected (`KernelOps`/`OCCTKernel`, `DocumentCommand`, `EditorViewModel`, pure-value unit tests).
- **If none found**: auto-proceed to Step 5.
- **If found**: present the findings and wait for the user's explicit approval before making changes. If approved, apply, re-run affected unit tests AND the `Release` `arm64` simulator build after any Swift, `#if DEBUG`, or Obj-C++ fix, and re-stage. If declined, keep as-is and proceed.

## 5. Update Docs — in the same commit

Every PR that adds or changes behaviour keeps docs in sync in the same commit as the code. Check every claim against the actual code, not the plan:

- `docs/STATUS_AND_NEXT_STEPS.md`: add a concise mission-log entry at the top (date, what changed, why, how it was verified, what is left) and update the next-missions line if it moved.
- Any touched `docs/` pages (`AGENT_CONTROL.md`, `KERNEL_SPEED_PLAN.md`, `KERNEL_DEBUG_TOOLING.md`, etc.).
- Any local internal plan doc in `.plans/` (gitignored — keep updated locally; never add or commit plans under `docs/`).
- **Skip `docs/`** only for changes with no behaviour or structure change (pure refactor with identical behaviour, test-only, lint, version bump), and note `Docs: no change needed — <reason>` in the PR body.
- Stage updated `docs/` files **by name**.

## 6. Commit

- Recheck `git branch --show-current` before committing: if on `main` or if the branch does not match the task, stop and ask the user to confirm (same rule as Step 1).
- Double-check `git diff --cached --name-only` contains only the intended files (never `modlr3d.xcodeproj/project.pbxproj`, `modlr3d/Localizable.xcstrings`, `modlr3d.xcodeproj/xcshareddata/`, or `.plans/`).
- Run `bash scripts/check_content_policy.sh` and fix every hit before committing. **No third-party material:** never commit screenshots, video frames, strings, assets or files taken from other software, models rebuilt from someone else's design, or published problem sets; never name other CAD or design software or describe inspecting another app, in code, comments, docs, tests, fixtures, commit messages, branch names or PR titles/bodies (the navigation-preset names are the only exception). Reference material lives in the gitignored `local-reference/` folder. `scripts/check_content_policy.sh` must pass.
- Commit with a concise descriptive message. **Never add AI attribution** ("Generated with Claude Code", "Co-Authored-By: Claude", etc.) to commit messages, PR descriptions, or comments.

## 7. Local Code Review Loop (2 reviewers)

Before pushing, review `git diff origin/main...HEAD` with two reviewers: this session plus **one freshly spawned read-only `reviewer` subagent** (`invoke_subagent` with `TypeName: "research"`, `Role: "Code Reviewer"`, configured on Gemini `hydrogen` at `medium` effort — or `inherit` when the session runs on `hydrogen`/`medium`), running in parallel with your own review.

- **Agent prompt**: include the diff range (`git diff origin/main...HEAD`), a one-line summary of what the change does, (from round 2 on) the findings already decided by the user (fixed, skipped, or flagged as false positives), and the checklist below so the reviewer is self-contained:
  1. Correctness & edge cases (nil/empty/zero/NaN, concurrency, clean fallback resets).
  2. OCCT invariants (`Modify = Standard_False`, `SetNonDestructive(true)`, `M3DHealAndValidate`, sign/witness/volume checks, `M3DCollectMakerHistory`, `TShape` sharing).
  3. Debug vs. Release parity (`#if DEBUG` / `#ifdef DEBUG` symmetry, `tearDown`/`defer` resets).
  4. Architecture & test seams (`KernelOps`/`OCCTKernel`, `DocumentCommand`, `EditorViewModel`, pure-value unit tests, docs match code).
  5. Simplification, dead code, debug prints, non-obvious "why" comments, and forbidden files (`project.pbxproj`, `Localizable.xcstrings`, `xcshareddata/`, `.plans/`, AI attribution).
  - Reply format: `✅ **Approved** - No issues found` if clean, else `Blocker`/`Important`/`Nit` with `file:line` and why.
- **Each round:**
  1. Run your own review while the `reviewer` subagent runs theirs. Do not reuse reviewer agents across rounds.
  2. Merge and de-duplicate the two lists into one, checking each finding against the code yourself. Mark any you believe is a false positive and explain why, while still showing it.
  3. **If no new issues found**: auto-proceed to Step 8 (already-decided findings from earlier rounds do not count).
  4. **If any issues found**: stop and present the merged findings. Let the user decide whether to fix, skip, or flag as false positives. Never auto-amend.
  5. Apply only approved fixes (via a `flash` coder subagent, or inline if small), re-run affected unit tests AND the `Release` `arm64` simulator build after any Swift, `#if DEBUG`, or Obj-C++ fix, repeat Step 5 doc-sync checks if an approved fix changes behaviour, recheck `git branch --show-current` as in Step 1, commit the fixes as a **new commit** (staged by name, no AI attribution), and repeat with **one fresh** `reviewer` subagent until a round raises nothing new or the user says to move on.

## 8. Push and PR (only when asked)

- Always push to `origin` (`danielbbastos/modlr3d`) with tracking (`git push -u origin <branch>`).
- Open the PR against `danielbbastos/modlr3d` `main` (`gh pr create --repo danielbbastos/modlr3d --base main ...`). **Never** commit, push, or open PRs on `upstream` (`laanlabs/openshape3d`).
- PR title, body and branch name follow the no-third-party-material rule (Step 6); `scripts/check_content_policy.sh` must pass.
- PR body: concise summary of what & why, verification (exact unit test counts, benchmark numbers if applicable, Release build), **Docs** touched (or `Docs: no change needed — <reason>`), and anything left open. No AI attribution.
- Merge only when the user says so.

## 9. Watch & auto-fix (optional)

If the user asks to watch the PR for review/CI results (capped at 3 fix rounds; never auto-merge):

- Listen for review and CI events with `gh event listen --resource <pr-url> --event com.github.pull_request.review.submitted.v1,com.github.pull_request.state.changed.v1,com.github.check_run.completed.v1` (re-running after each event).
- Verify any reported issue against the current code; fix real review or CI failures via a `flash` coder subagent (or inline if small), re-run affected unit tests AND the `Release` `arm64` simulator build, update docs if behaviour changed, commit by name without AI attribution, and push updates to `origin`.
