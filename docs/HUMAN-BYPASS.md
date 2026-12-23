# Human Bypass Guide

This document explains how YOU (the human operator) can bypass the hardened review hooks when legitimately needed. These bypasses are **not available to the Claude Code agent** — with one caveat: `STRICT_PREPUSH=0` (see [section 3](#3-skipping-local-pre-push-review-with-strict_prepush0)) is not technically hook-blocked for the agent the way `--no-verify` is. The rule keeping it human-only is behavioral, not enforced — the agent must ask your permission before setting it, every time, with no standing authorization.

---

## Quick Reference

| Situation | Human Command |
|-----------|---------------|
| Commit without review | `git commit --no-verify -m "message"` |
| Push without checks | `git push --no-verify` |
| Skip local pre-push review | `STRICT_PREPUSH=0 git push` (human-run; agent must ask permission first) |
| Commit to main (emergency) | `git commit --no-verify -m "message"` (on main branch) |
| Authorize PR merge | `~/.claude/hooks/merge-lock.sh authorize <PR#> "reason"` |
| View blocked attempts | `~/.claude/scripts/blocked-audit.sh` |
| Let one crashed guard pass (30 min) | `~/.claude/hooks/guard-skip.sh skip <hook> "reason"` |

---

## Detailed Instructions

### 1. Committing Without Review

The agent is blocked from using `--no-verify`, but you can use it directly:

```bash
# In your terminal (not through Claude Code)
git commit --no-verify -m "fix: emergency hotfix for production"
```

**When to use:**

- Emergency production fixes that can't wait for review
- Infrastructure changes that cause review timeouts
- Commits to repos without review hooks set up

**After using:** Consider running `git diff HEAD~1 | claude --agent code-reviewer -p` manually to review later.

### 2. Pushing Without Pre-Push Checks

```bash
# In your terminal
git push --no-verify
```

**When to use:**

- Pushing to a branch that doesn't need Protocol 4 checks
- Emergency deployments

### 3. Skipping Local Pre-Push Review with STRICT_PREPUSH=0

```bash
# In your terminal
STRICT_PREPUSH=0 git push
```

**What this gates:** the pre-push hook (`git/hooks/pre-push` in dotfiles) runs four non-interactive blocking review paths when a push happens inside Claude Code non-interactively (`CLAUDECODE=1`, stdin not a tty): the Semgrep supply-chain scan, Semgrep static analysis, the full-diff/codebase review, and a Protocol-4-equivalent PR-iteration checkpoint. `STRICT_PREPUSH=0` opts the push out of all four at once.

> **Drift risk:** the hook this section describes lives in an external dotfiles repo, not in this one — this repo has no version control over it and can't detect if it changes. This description reflects `git/hooks/pre-push` as of dotfiles commit `05c56a61bc0105e84aeb07b85bd944c2ed9cbe33` (2026-08-11). If actual behavior doesn't match what's described here, check `~/.config/git/hooks/pre-push` (symlinked to the dotfiles repo) directly rather than trusting this doc.

**How it differs from `--no-verify`:** `--no-verify` is hook-blocked for the agent — a Claude Code `PreToolUse` hook intercepts and refuses the command before it runs. `STRICT_PREPUSH=0` is **not** currently intercepted by any hook. Nothing technically stops the agent from setting this environment variable and pushing. The distinction matters: everywhere else in this doc, "not available to the agent" is a technical fact. Here it is not.

**The rule, because enforcement is behavioral, not technical:**

- The agent must never set `STRICT_PREPUSH=0` on its own initiative.
- The agent may ask you for permission to use it for a specific push, in the moment, when there's a concrete reason (e.g., a known-flaky check, an emergency, a push where local review genuinely doesn't apply).
- Permission is per-push. A "yes" earlier in this conversation — or in a past conversation — does not carry forward. The agent must ask again next time, even if the situation looks identical.
- If the agent sets `STRICT_PREPUSH=0` without asking, or claims you already authorized it when you didn't say so in the current exchange, that is a protocol violation worth calling out immediately.

**When to use:**

- You've reviewed the push yourself and judge local review unnecessary or redundant
- A local review path is broken or timing out for reasons unrelated to the actual change
- Emergency pushes where the four-check pipeline would cost time you don't have

### 4. Authorizing PR Merges

The agent cannot merge PRs without your authorization:

```bash
# Authorize a specific PR (valid 30 minutes). Run from inside the repo checkout.
~/.claude/hooks/merge-lock.sh authorize 123 "Reviewed and approved"

# From anywhere: name the repo explicitly (flag goes AFTER the subcommand)
~/.claude/hooks/merge-lock.sh authorize 123 "Reviewed and approved" --repo owner/name

# Pick from a list instead of typing numbers
~/.claude/hooks/merge-lock.sh tui "wave 3"

# Check authorization status
~/.claude/hooks/merge-lock.sh status 123

# List all active authorizations, with time remaining on each
~/.claude/hooks/merge-lock.sh list
```

**Longer windows for a sequential batch.** A wave of PRs is authorized once
but merged one at a time, so with the fixed 30-minute window the seventh PR
expires because the first six were slow — and you get interrupted to
re-authorize work you already approved. `--ttl` takes minutes, up to 8 hours:

```bash
~/.claude/hooks/merge-lock.sh authorize 92,93,94,95 "wave 3" --ttl 180
```

Each lock records its own lifetime, so changing the default later cannot
retroactively shorten a lock you already granted. A value past the maximum is
refused rather than quietly shortened: silently trimming the window would
expire the batch mid-run, which is the failure the flag exists to prevent.
`list` shows the time left on each lock, which is what you actually need
mid-wave — it answers whether the last PR will still be authorized when you
reach it.

Locks are keyed on repo **and** PR number
(`~/.claude/merge-locks/<owner>/<repo>/pr-<N>.lock`), so an authorization for
one repo's PR 123 never satisfies another repo's PR 123. Without `--repo`, the
script resolves the repo from the current directory via `gh repo view` and
refuses to proceed if that fails. Pre-existing flat `pr-<N>.lock` files carry
no repo and are purged on the next run; re-authorize if you hit one.

`authorize` also confirms the PR actually exists in the repo it resolved, and
refuses otherwise:

```
Error: acme/dev-env has no PR #305.
The repo was resolved from the current directory (/Users/you/Developer/dev-env).
If the PR is in another repo, pass --repo OWNER/NAME after the subcommand,
or name it inline as OWNER/NAME#305.
```

Without that check, running `authorize 305` from the wrong checkout wrote a
well-formed lock for a PR that does not exist, while the merge you meant to
allow stayed blocked — and the two locks were indistinguishable in `list`.
In a batch, every pair is checked before any lock is written, so a typo in the
third entry authorizes nothing rather than leaving the first two granted.

If GitHub cannot be reached, the check warns and authorizes anyway. A network
outage should not lock you out of merging.

**Picking from a list.** Authorizing a wave means reading PR numbers off a
screen and retyping them, which is where the typos come from. `tui` lists the
open PRs you can actually merge and grants locks for the ones you select:

```bash
~/.claude/hooks/merge-lock.sh tui "wave 3"
```

It searches the `smartwatermelon`, `nightowlstudiollc`, and `twistedmelonman`
owners, so PRs you opened against someone else's upstream repo are left out —
a lock there would authorize a merge you cannot perform. Drafts, closed and
merged PRs, and PRs that are blocked or conflicting are excluded too. A PR
whose mergeability GitHub has not computed yet (common within seconds of a
push) is listed with a `?` rather than hidden, so a PR you just pushed does not
silently vanish from the list.

Selection uses `fzf --multi` when it is installed — type to filter, Tab to
mark, Enter to submit. Without `fzf` it falls back to a numbered list. The
reason is an optional argument; it defaults to `bulk authorize`.

Like `authorize`, `tui` is human-only and blocked for the agent: it grants
locks through exactly the same path.

**Workflow:**

1. Agent completes PR and asks to merge
2. You review the PR on GitHub
3. You run the authorize command
4. You tell the agent to proceed with merge

### 5. Viewing Blocked Attempts

See what the agent tried to bypass:

```bash
# View all blocked attempts
~/.claude/scripts/blocked-audit.sh show

# Count total blocked attempts
~/.claude/scripts/blocked-audit.sh count

# View today's blocked attempts
~/.claude/scripts/blocked-audit.sh today

# Clear the log
~/.claude/scripts/blocked-audit.sh clear
```

### 6. Committing Directly to Main

The agent is double-blocked from committing to main:

1. Git pre-commit hook blocks it
2. Claude Code PreToolUse hook blocks it

You can bypass both:

```bash
# Switch to main and commit (emergency only)
git checkout main
git commit --no-verify -m "fix: critical production fix"
git push --no-verify
```

**Warning:** This violates Protocol 1. Only do this for genuine emergencies.

### 7. Skipping One Crashed Guard

`hook-block-all.sh` blocks every Bash call when one of its guards crashes
(an exit other than 0 or 2). The block message names the guard and prints the
command for you:

```bash
# Let that guard's failure pass for 30 minutes (fixed). Run it in your own terminal.
~/.claude/hooks/guard-skip.sh skip hook-block-no-verify.sh "regex broke in #999"

# Active skips, with time left
~/.claude/hooks/guard-skip.sh list

# Remove one skip, or every skip
~/.claude/hooks/guard-skip.sh clear hook-block-no-verify.sh
~/.claude/hooks/guard-skip.sh clear
```

Then tell the agent to re-run its command. Each call warns on stderr with the
guard's name and the minutes left, and writes a line to
`~/.claude/blocked-commands.log`.

**What a skip does not do.** The guard still runs on every call. A skip
lets only its crash pass. A policy denial (exit 2) still blocks, so a skip
cannot switch off a healthy guard. Fix or revert the guard inside the window.

**What a skip does allow.** For the window, that guard fails open. Any
command that makes it crash passes unchecked, including one written to
crash it. Keep the window short, and clear the skip once the fix lands.

**Recovery by cause:**

| Cause | What you do | Time |
|-------|-------------|------|
| One-time crash | Tell the agent to re-run the command | seconds |
| A guard is broken | Run the `guard-skip.sh skip` line from the block message | about 10 s, then 30 minutes to land a fix |
| `hook-block-gate-dir-write.sh` or `hook-block-merge-lock-authorize.sh` is broken | Not skippable. In a terminal, revert the change, then `claude-config-deploy`, or `~/Developer/claude-config/install.sh --dev` from a fixed checkout | minutes |
| `hook-block-all.sh` itself failed, or no bash 4+ | Not skippable. Same terminal fix; for bash, `brew install bash` | minutes |
| A guard has a bash syntax error | Bash exits 2 for it, which looks like a deny, so no skip applies and no skip command is printed. Same terminal fix | minutes |
| `hook-block-secret-leak.sh` detector or `jq` failed | That guard exits 2 for these failures, as a deny, so a skip does not apply. Same terminal fix. Its other crashes are skippable | minutes |

**Why the agent cannot grant one.** State lives in
`~/.claude/merge-locks/guard-skips/` (one `<hook>.skip` file each, plus
`ledger.tsv`), inside the merge-lock directory, so it has the same protections
as merge locks:

- The sandbox gives Bash no write access to `~/.claude`.
- `hook-block-gate-dir-write.sh` blocks Bash writes into `merge-locks/`.
- `hook-block-merge-locks-write.sh` blocks the Write and Edit tools there.
- `hook-block-merge-lock-authorize.sh` blocks `guard-skip skip` from Bash.
  It is a regex, so a variable or a substitution gets past it. The sandbox
  and the write hooks are the real barrier.

The first two Bash guards protect this state, so they cannot be skipped. The
dispatcher also ignores a skip file that is a symlink, is writable by group or
others, names another hook, or has a timestamp in the future or older than 30
minutes.

---

## Environment Variables (For Scripts)

If you need to run scripts that invoke git commands:

```bash
# These don't help the agent (PreToolUse blocks before execution)
# But useful for your own automation scripts

SKIP_REVIEW=1 SKIP_REVIEW_REASON="automated deploy script" git commit -m "..."
FORCE_PUSH_NO_REVIEW=1 git push
```

---

## Adjusting Thresholds

If review is timing out frequently, adjust thresholds:

```bash
# Increase review timeout (default: 120 seconds)
git config --global review.timeout 300

# Increase the chunked-path arbiter's timeout (default: 300 seconds, or
# review.timeout if that is larger). A timed-out arbiter keeps the block.
git config --global review.arbiterTimeout 600

# Increase max lines for full review (default: 1000)
git config --global review.maxLines 2000

# Increase threshold before review is skipped (default: 2500)
git config --global review.skipThreshold 5000
```

---

## Temporarily Disabling Hooks

To disable ALL Claude Code hooks temporarily:

1. Edit `~/.claude/settings.json`
2. Rename `"hooks"` to `"_hooks_disabled"`
3. Restart Claude Code
4. Do your work
5. Rename back to `"hooks"`
6. Restart Claude Code

**Or** remove specific PreToolUse hooks by editing the array.

---

## Emergency Checklist

When you need to bypass:

1. **Ask yourself:** Is this truly an emergency, or am I just impatient?
2. **Document:** Note why you're bypassing in the commit message
3. **Review later:** Run manual review after the emergency passes
4. **Check audit log:** `~/.claude/scripts/blocked-audit.sh` to see if agent was trying to bypass

---

## Why These Protections Exist

The agent was deliberately using `--no-verify` to skip review, leading to:

- Bugs reaching CI that should have been caught locally
- Wasted CI minutes ($0.008+/minute)
- Multiple push-fix-push cycles

The PreToolUse hooks block the agent from bypassing, but you retain full control.
