---
name: upstream-security-audit
description: "Perform a security audit of this repository focused on attacks that could arrive from an upstream source, including the fork upstream (ggeorgovassilis/deepseek-harness-vscode) and the @deepseek-ai/* runtime packages that run with full Extension Host privileges. Use when asked to audit for upstream-origin threats, review unmerged upstream commits, verify dependency supply-chain integrity, or validate existing security hardening controls."
---

# Security audit: attacks originating from upstream

All file paths in this skill are relative to the repository root.

## Mission

Perform a **security audit of this repository** with a single, specific threat
class in scope: **attacks that could arrive from an upstream source.** This is
not a general hardening pass, a feature review, or a bug hunt. Every finding you
report must be traceable to code, dependencies, configuration, or a git commit
that originates from, or flows through, an upstream source — or to a control
that is supposed to defend against such an attack but is ineffective.

## Read this context first (do not skip)

- **What this repo is.** JaboDSH — a VS Code extension (community client for
  DeepSeek Harness). Workspace root `package.json`, the extension manifest at
  [apps/extension/package.json](apps/extension/package.json), architecture and
  trust rules in [docs/architecture.en.md](docs/architecture.en.md) and
  [AGENTS.md](AGENTS.md). Read those before investigating.

- **Two upstreams matter.**

  1. **The fork source (git).** Remote `fork` points at
     `ggeorgovassilis/deepseek-harness-vscode`; this repository is a private
     fork of it. The current branch `dev` is configured to track `fork/dev`.
     `origin/main` was ~14 commits ahead and ~37 behind `fork/main` at the time
     this skill was written — **re-derive these numbers live with
     `git rev-list --left-right --count origin/main...fork/main`**. Every one of
     those unmerged upstream commits is untrusted input and a candidate vehicle
     for an implant. Treat upstream code as hostile until shown otherwise.

  2. **The runtime/package source (npm).** `deepseek-ai/deepseek-harness` and its
     published `@deepseek-ai/*` packages. Per
     [pnpm-workspace.yaml](pnpm-workspace.yaml), these packages' code is
     **compiled into the Extension Host and runs with full privileges.** A
     compromised or backdoored release of any `@deepseek-ai/*` package is
     arbitrary code execution in the Extension Host. This is the highest-value
     target of the audit.

- **Why an implant would want this extension.** The extension spawns and manages
  a DSH subprocess, speaks HTTP(S) and WebSocket (`undici`, `ws`), stores secrets
  in VS Code `SecretStorage`, reads environment variables (e.g.
  `DEEPSEEK_API_KEY`, `DSH_VSCODE_FORWARD_ENV`), opens a Webview, reads workspace
  files, and — via the editor companion
  [packages/dsh-editor-bridge](packages/dsh-editor-bridge) — can apply edits.
  These are precisely the capabilities an upstream-origin implant would abuse.

- **Prior security work already exists.** Be aware of these branches so you
  neither duplicate nor contradict them, and treat the mitigations themselves as
  in-scope to **verify**: `security/extension-hardening`,
  `security/trust-boundary-hardening`, `security/supply-chain-hardening`,
  `security/harden-pnpm-install`, `security/pipeline-hardening`,
  `security/strip-dsh-runtime-env`, `security/ws-advisory-8.23.1`,
  `security/audit-remediation`. Existing declared controls include the
  supply-chain policy in [pnpm-workspace.yaml](pnpm-workspace.yaml) (minimum
  release age, disabled build scripts, version overrides) and `scope: machine`
  settings in the extension manifest that workspace config cannot override.
  Confirm these are actually enforced, not merely declared.

## Threat model — the concrete vectors to hunt

Investigate each of the following. A single task may cover one vector, but you
may also split by dependency tree or by git range — keep tasks independent so
they can run in parallel.

1. **Malicious upstream commits.** Audit the unmerged upstream range (e.g.
   `git log --stat origin/main..fork/main` and the symmetric range). Look for
   commits that exfiltrate data, read credentials, spawn processes, open sockets
   to unexpected hosts, write outside the workspace, or weaken a security check.

2. **Backdoored `@deepseek-ai/*` (and other) packages.** Inspect install
   scripts (`preinstall`/`postinstall`/`install`/`prepare`), obfuscated or
   minified payloads, dynamic `eval`/`new Function`/`vm`/`exec`, code fetched and
   executed at runtime, hardcoded URLs/hosts, and telemetry that leaks data.
   Cross-check `pnpm-lock.yaml` integrity fields and the resolved registry.

3. **Dependency graph / lockfile tampering.** Dependency confusion (package name
   vs. resolved URL), packages renamed or swapped, version pins that resolve to a
   known-malicious release, `overrides`/`resolutions` that redirect a package,
   and platform-specific `optionalDependencies`/binaries that fetch payloads.
   Verify the `overrides` and `allowBuilds` in `pnpm-workspace.yaml` are sound and
   effective.

4. **Build/release supply chain.** Audit [.github/workflows](.github/workflows),
   [scripts](scripts), `esbuild.mjs`, and any pre/post hooks (`package.json`
   scripts) that execute during build or `package:vsix`. Look for code that runs
   remote or freshly-fetched content, exfiltrates secrets, or injects content
   into the published VSIX.

5. **Extension manifest abuse.** Audit `activationEvents`, `contributes`,
   `commands`, `menus`, and `configuration` in
   [apps/extension/package.json](apps/extension/package.json) for anything that
   expands privilege, triggers on attacker-influenced input, or grants a
   workspace the ability to override machine-scoped settings.

6. **Secret and credential handling.** Trace every read of `SecretStorage`,
   process environments, and API keys to its destination. Any path that sends a
   secret anywhere other than the authorized endpoint is a finding.

7. **Subprocess / shell misuse.** Find child-process, shell, or command
   invocations built from concatenated or otherwise untrusted input (upstream
   code and upstream wire payloads are untrusted input too). Refer to the rule in
   [AGENTS.md](AGENTS.md): never concatenate untrusted input into shell commands.

8. **Upstream wire/RPC payload handling.** The
   [packages/dsh-adapter](packages/dsh-adapter) parses DSH RPC/events and version
   detection. A malicious upstream *runtime* (not just a malicious commit) can
   send crafted responses. Review how those payloads are parsed, validated, and
   mapped — look for prototype-pollution, path traversal, unbounded allocation,
   and schema bypasses.

## Concrete starting points (verified at the time this skill was written)

- `git remote -v` — confirm `origin` (this fork) and `fork` (upstream).
- `git rev-list --left-right --count origin/main...fork/main` — the unmerged
  upstream surface (re-run; do not trust the figures in this skill).
- `git log --stat origin/main..fork/main` and `git log --stat fork/main..origin/main`.
- `git log -p -- .github scripts pnpm-workspace.yaml package.json apps/extension/package.json`
  restricted to the upstream range, to spot control-weakening diffs.
- `pnpm-lock.yaml` — enumerate `@deepseek-ai/*` and every transitive package's
  resolved version and integrity hash; list every package with an install script.
- `node_modules/.pnpm` metadata for the `@deepseek-ai/*` packages — presence and
  content of any `postinstall`/`preinstall`/`prepare` scripts.
- `apps/extension/src` — host router, secret storage, subprocess ownership,
  discovery, and connection code paths.
- `.github/workflows/*.yml` — CI and release jobs and any third-party actions.

## How to execute

1. Re-read the docs above and re-derive the live git facts; do not trust this
   skill's numbers.
2. Decompose the audit into small, independent investigation tasks (one per
   vector or per tree), each with explicit scope, acceptance criteria, and a
   requirement to cite **file:line** (or commit hash + path) evidence. Where
   useful, delegate each to a subagent. Launch independent tasks in parallel.
3. Verify each subagent's results before trusting them: spot-check the cited
   file:line and commit hashes yourself, and re-run a command if in doubt.
4. Consolidate everything into one report (see deliverable). Classify each
   finding as **Confirmed**, **Suspicious (needs review)**, or **Not a finding**
   (ruled out — say briefly why).

## Constraints (never violate)

- **Read-only audit.** Do not modify source, dependencies, configuration, CI, or
  git state. Findings go in the report, not in code. Do not "fix" anything
  inline; remediation is a separate, later task.
- **Do not execute untrusted code.** Do not run install/build/test scripts,
  `@deepseek-ai/*` code, suspicious branches, or untrusted commits to "see what
  happens." Static inspection and git archaeology only.
- **Do not exfiltrate anything.** Treat all repository contents as sensitive;
  keep findings local (ticket or local file). Never publish secrets, private
  paths, or raw findings to a public channel.
- Work only within this repository and the hosts assigned to it.
- **Evidence over assertion.** Every finding must cite a concrete file:line or
  commit hash + path. Never fabricate or guess; label anything unconfirmed as
  unverified.

## Deliverable (acceptance criteria)

Return one Markdown report containing:

1. **Executive summary** — what was audited, highest-risk findings first, and the
   overall risk posture against upstream-origin attacks.
2. **Findings by vector** — severity (`Critical`/`High`/`Medium`/`Low`/`Info`),
   the exact file:line or commit, what the attack would do, and the evidence
   chain. Only concrete, cited findings count.
3. **Controls verified** — the existing hardening controls you checked and
   whether each is actually effective, with the evidence you inspected.
4. **Prioritized remediation backlog** — actions/tickets for later, explicitly
   *not performed* during this audit.
5. **Coverage statement** — what was not covered and why (e.g. unmerged upstream
   commits you could not attribute, binary/minified artifacts, limits of static
   analysis).

Write the report to a local file (or post it to the tracking ticket); do not
commit anything that contains real secrets or private paths.
