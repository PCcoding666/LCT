# Repository Guidelines

## Project scope and layout

LCT's default branch (`master`) is the macOS project. Production Swift code is
under `macos/LCTMac/`, tests under `macos/Tests/LCTMacTests/`, and helper scripts
under `macos/Scripts/`. User documentation lives in `docs/` and `macos/`;
translation benchmark tooling and fixtures live in `benchmark/`.

Windows is archived at the `windows-archive-2026-11-04` tag. See
`docs/WINDOWS_ARCHIVE.md` for the source, release, and restoration references.
Do not reintroduce Windows code or its CI into the active branch as part of
routine macOS work.

## Build, run, and test

- `cd macos && swift build`: debug build.
- `cd macos && ./Scripts/dev-run.sh`: build, sign, and launch locally. Never
  use `swift run` or the raw `.build/.../LCTMac` executable to launch the app;
  macOS privacy permissions depend on the packaged app's signing identity.
- `cd macos && ./Scripts/run_tests.sh`: debug, release, warnings-as-errors,
  and XCTest validation; run before macOS PRs.
- `cd macos && ./package-app.sh`: package the app.
- `python3 benchmark/run_benchmark.py --models qwen3.5:4b-mlx`: translation
  benchmarks; requires Ollama at `http://localhost:11434`.

## Conventions and validation

Use 4-space indentation, PascalCase types, and lowerCamelCase properties and
methods. Keep files near their feature area (`Views`, `ViewModels`, `Services`,
`Models`, `Utils`). Prefer `@MainActor` for views and view models updating UI.
Use deterministic XCTest fixtures and names such as
`test<Feature>_<Scenario>_<ExpectedResult>()`.

Use scoped Conventional Commits, for example `fix(macos): ...` or
`refactor(repo): ...`. PRs should explain the resulting behavior, link an issue
when available, report validation, and include screenshots or recordings for
visible UI changes. State any required OS, permission, or Ollama setup.
Build and unit-test results do not establish live audio or GUI E2E acceptance.

## Delivery and local data

macOS CI builds and tests automatically; signing, notarization, and DMG upload
run only through the manual delivery job. Merging is not releasing.
Do not commit build outputs, logs, secrets, or machine-specific agent settings.
Treat captions, transcripts, and benchmark outputs as potentially sensitive.
Keep endpoints configurable and never hard-code credentials.


## Issue 流程

沿用 SEL 的 issue→方案复核→开工→CI→审查→合并节奏。本仓库默认分支是 `master`。已有 issue 模板（缺陷 / 功能 / 求助）继续使用，不必重复新建。

1. **方案与复核**（`plan-proposed`）。方案写在 issue 正文。`issues: opened` 触发 `.github/workflows/issue-notify.yml` 通知 Grok Bot（secrets：`GROKBOT_ISSUE_WEBHOOK_URL`、`GROKBOT_ISSUE_WEBHOOK_AUTH`）。复核评论以 `<!-- grokbot:plan-review v1 verdict=… -->` 开头。指令见 `docs/agents/grok-bot-prompt.md`。
2. **开工**（`in-progress`）。维护者回复「开工」后，从最新 `origin/master` 开分支，跑 `cd macos && ./Scripts/run_tests.sh`，向 `master` 开 PR（`Closes #<n>`）。
3. **审查**（`in-review`）。看「macOS Build and Release」与独立审查。
4. **合并**（`ready-to-merge`）。维护者确认后 squash 合并。合并不是发布；签名/公证/DMG 只走手动 delivery。`master` 上 push 触发的构建结束后 `deploy-notify.yml` 通知 Grok Bot 只读跟进（`<!-- grokbot:deploy v1 status=… -->`）。

阶段标签：`plan-proposed`、`in-progress`、`in-review`、`ready-to-merge`。
