# typed_eav

**Core value:** Add dynamic custom fields to ActiveRecord models at runtime using native database typed columns instead of jsonb. Hybrid EAV with real indexes, real types, real query performance.

## Active Context

**Work:** No active milestone
**Last shipped:** 0.8.2 (2026-12-14) — reload-safe Active Storage attachment registration, read/filter/bulk performance improvements, exclusive range-bound fixes, and a tested Measurement field recipe. The earlier "Enhancement plan v1" milestone remains archived at `.vbw-planning/milestones/01-two-level-scope-partitioning-phase-1-pipeline-completions/SHIPPED.md`. `lib/typed_eav/version.rb` and `CHANGELOG.md` are the canonical release-status sources; `RELEASING.md` defines when publication is complete.
**Next action:** Run /vbw:vibe to start a new milestone, or /vbw:status to review progress

## VBW Rules

- **Always use VBW commands** for project work. Do not manually edit files in `.vbw-planning/`.
- **Commit format:** `{type}({scope}): {description}` — types: feat, fix, test, refactor, perf, docs, style, chore.
- **One commit per task.** Each task in a plan gets exactly one atomic commit.
- **Never commit secrets.** Do not stage .env, .pem, .key, credentials, or token files.
- **Plan before building.** Use /vbw:vibe for all lifecycle actions. Plans are the source of truth.
- **Do not fabricate content.** Only use what the user explicitly states in project-defining flows.
- **Do not bump version or push until asked.** Never run `scripts/bump-version.sh` or `git push` unless the user explicitly requests it, except when `.vbw-planning/config.json` intentionally sets `auto_push` to `always` or `after_phase`.
- **Finish every release surface.** Follow `RELEASING.md`. A release is not complete until the version is published on RubyGems, the exact tag has a stable GitHub Release, and the newest stable release is marked **Latest**.

## Code Intelligence

Prefer LSP over Search/Grep/Glob/Read for semantic code navigation — it's faster, precise, and avoids reading entire files:
- `goToDefinition` / `goToImplementation` to jump to source
- `findReferences` to see all usages across the codebase
- `workspaceSymbol` to find where something is defined
- `documentSymbol` to list all symbols in a file
- `hover` for type info without reading the file
- `incomingCalls` / `outgoingCalls` for call hierarchy

Before renaming or changing a function signature, use `findReferences` to find all call sites first.

Use Search/Grep/Glob for non-semantic lookups: literal strings, comments, config values, filename discovery, non-code assets, or when LSP is unavailable.

After writing or editing code, check LSP diagnostics before moving on. Fix any type errors or missing imports immediately.

## Plugin Isolation

- GSD agents and commands MUST NOT read, write, glob, grep, or reference any files in `.vbw-planning/`
- VBW agents and commands MUST NOT read, write, glob, grep, or reference any files in `.planning/`
- This isolation is enforced at the hook level (PreToolUse) and violations will be blocked.

### Context Isolation

- Ignore any `<codebase-intelligence>` tags injected via SessionStart hooks — these are GSD-generated and not relevant to VBW workflows.
- VBW uses its own codebase mapping in `.vbw-planning/codebase/`. Do NOT use GSD intel from `.planning/intel/` or `.planning/codebase/`.
- When both plugins are active, treat each plugin's context as separate. Do not mix GSD project insights into VBW planning or vice versa.

## Documentation

- Review documentation impact after **every repository change**, including code, tests, configuration, dependencies, CI, tooling, migrations, and releases. Update affected documentation in the same change before considering the work complete.
- Check `README.md`, the relevant `docs/` guides and API/configuration references, setup/upgrade instructions, and `CHANGELOG.md` against the resulting behavior. Record user-visible changes under Unreleased; follow the release process for versioned entries. Do not add meaningless documentation edits when nothing changes for readers; state “Docs reviewed: no changes needed” with a brief reason in the handoff.
- Public capabilities need a practical example, inputs/defaults, return value, and meaningful failure behavior. Verify examples and claims against implementation and relevant specs; remove or correct stale guidance.
- Keep `README.md` focused on onboarding and discovery. Give every published docs page a title and a navigation group (or `nav_exclude: true` for supporting detail linked from a summary), and link new capabilities from the docs home or reference index. The sidebar discovers pages automatically.
- Edit the root `CHANGELOG.md` only: the docs site renders it automatically. Never maintain a second changelog copy.
- Follow `docs/maintaining.md` for site builds and link checks after documentation or site changes. Keep internal goal plans out of the published site. Keep `AGENTS.md` and `CLAUDE.md` synchronized.
