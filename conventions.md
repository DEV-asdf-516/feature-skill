# Conventions

Follow these when changing code, smokes, or docs in this repository. Smoke runner usage and authoring principles are in [docs/testing.md](docs/testing.md); directory layout is in [docs/structure.md](docs/structure.md).

## Single responsibility

A file, a function, a smoke case, and a commit each have exactly one reason to change.

- Before editing a file, state what it is responsible for in one sentence without "and". If the behavior you are adding does not fit that sentence, put it in a new file.
- A source file (`*.sh`, `*.rs`, `*.py`, `*.mjs`, `*.js`, `*.ts`, `*.tsx`, `*.jq`) stays at or under 1,000 lines. Split by responsibility, not by line count: create a module under `.claude/skills/feature/scripts/lib/<area>/`, a submodule of the Rust crate, or a sibling smoke file with a shared fixture, and leave only the call in the original file. Vendored and fixture trees (`tests/reference-js/`, `tests/reviewer-cases/`) are excluded.
- `feature-run.sh` only connects stages. Decisions, state transitions, and record formats inside a stage belong to that stage's module.
- A function does one of: decide, change state, or print. If its name needs two verbs, split it.
- A smoke file verifies one entry point. Setup shared by several smokes lives in `tests/*-fixture.sh` and is sourced.
- A fact is written in one document and linked from the others. `pitfalls.md` holds pitfalls only; `docs/design.md` holds design rationale only.
- A commit carries one reason for change. Refactoring that moves a responsibility and a behavior change go in separate commits.

## Smoke run time

A smoke job uses at most 300 seconds of CPU time. The clock is the per-job user plus system CPU time the runner records in `run.json`; wall time is not used because it varies several-fold with machine load. A job is one file; for a file split into case shards, a job is one shard.

- If a job exceeds 300 seconds, shorten it in the same change. Move setup into a shared fixture first; if it still exceeds, split it with `# smoke-shards:`.
- Do not add cases to a job that already exceeds 300 seconds. Split it first, then add.
- Use the runtime the runner staged once. Do not build or install per case.
- Wait for another process by polling its state with a deadline or by injecting a clock. Do not use a bare `sleep` as the wait. `sleep` is fine as the interval inside a polling loop and as a stand-in long-running process.
- Use an end-to-end smoke only to verify the connection between stages. Verify a single stage's decision with a case that calls that stage's entry point directly.
- Do not drop failure checks or isolation between cases to save time.

## Enforcement

`bash tests/lint-conventions.sh` checks the line cap. `tests/run-smokes.sh` runs it before the smokes and checks the 300-second limit after them. A violation fails the run.

- Violations that predate the lint are listed in `tests/lint-conventions.exempt`. A listed file must not grow past its recorded line count.
- When you bring a listed file or job within the limit, delete its line from the list in the same commit. Do not add lines to the list.
- Single responsibility and the `sleep` rule are not linted. Reviewers check them.
