---
name: plan
description: Reconstruct intent and write a concrete, ordered implementation plan before editing code. Use when starting multi-phase work, finishing a partial implementation left by another agent or engineer, or whenever the user says "plan first" or "what are you going to do next".
---

# Plan First

Produce a written plan *before* making code changes. The plan is a contract you
will execute against, not a status update. Prefer evidence from the repository
over assumptions.

## 1. Establish the current state

Run these read-only checks (use `--no-pager`, and prefer
`git --no-optional-locks status`):

- `git --no-pager log --oneline -20` — recent history and intent.
- `git --no-optional-locks status` — staged, unstaged, and untracked work.
- `git --no-pager diff` and `git --no-pager diff --stat` — what is in flight.
- List the tree and read the docs (`README.md`, `ROADMAP.md`, `AGENTS.md`, any
  `PLAN`/`SPEC`/design files).

If work was left mid-way by someone else, separate:

- **Committed** work (the baseline).
- **Uncommitted** changes (in-progress intent). Read *every* diff hunk and untracked
  file; they encode the direction the previous author was heading.
- **Referenced-but-missing** pieces (types, paths, config keys, package targets,
  framework links) that only make sense once their consumers exist. These name the
  next steps.

## 2. Reconstruct the goal

Map observed changes to the spec. For each phase the user named, list the
deliverables verbatim from the roadmap, then mark each as one of:

- `done` — implemented and reachable from a public entry point.
- `partial` — code exists but is not wired into an entry point (daemon verb, CLI
  verb, test, etc.).
- `missing` — no code yet.

Watch for dead-end signals that reveal intended design: new config fields no one
reads, new error enum cases no one throws, new directories that are created but
unused, framework linker settings with no importer. Treat them as TODOs the
previous author scheduled.

## 3. Write the plan

Write it to `PLAN.md` at the repo root (or append under a dated heading if it
already exists). Structure it as:

1. **Goal** — one sentence.
2. **What exists** — committed + uncommitted, with file paths.
3. **Inferred intent** — why the partial pieces exist and what completes them.
4. **Work breakdown** — ordered tasks. Each task names the files it touches and a
   one-line acceptance check. Order by dependency: protocol → core → daemon →
   CLI → tests → docs.
5. **Validation** — exact commands (`swift build`, `swift test`, cargo, etc.) that
   prove each layer works.
6. **Risks / open questions** — anything ambiguous; call out assumptions.

Keep it terse and checklist-shaped:

```
- [ ] Beam read verb: daemon `read` + CLI `read`, wired through TorchSession
      - files: Daemon.swift, CLI.swift, CommandTable.swift
      - check: `bt read <id> --format text` prints block text
```

## 4. Execute against the plan

- Work top-down. After each task, tick the checkbox in `PLAN.md`.
- Build/test as you go, starting with the narrowest target that covers the change.
- If reality contradicts the plan, update `PLAN.md` and say why before diverging.
- Do not silently skip a task; mark it deferred with a reason.

## 5. Close out

- Re-read the plan and confirm every box is checked or explicitly deferred.
- Report what changed (file paths), what validation actually ran, and any
  follow-ups the user may want. Never claim a check passed unless you ran it.
