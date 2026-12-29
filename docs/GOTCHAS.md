# Gotchas — Andrew Rich

Situational traps moved out of the always-loaded `CLAUDE.md`. Each one bit a
real session. Read the section that matches the task at hand.

## PATH-shim wrappers — reload the shell before testing

After symlinking a script into `~/.local/bin` that shadows a system binary
(ssh, gh, claude), bash's per-session hash table still points at the old
location, so plain `cmd` silently runs the old binary.

**Why it hides:** `command -v` and `type` read that same hash table and report
the stale path too. Only `which <cmd>` (fresh PATH scan) and `hash -t <cmd>`
(shows what is cached) reveal it.

**How to apply:** have the user run `hash -r` before any functional check, and
debug a "wrapper not running" report by asking for `which` and `hash` output —
never `command -v`.

## Submodules

Never run `git submodule update --remote --merge` with a branch checked out
inside the submodule. It merges `origin/main` into that branch, creating a
commit on no remote; the parent then commits a dirty gitlink that no fresh
clone can resolve.

## `git commit --amend` stray branch

After `git commit --amend`, the pre-commit hook may create a stray branch;
clean up with `git branch -D <stray-branch>` and
`git reset --hard <amended-commit>`.

## `gh pr create` says "must first push"

Wait for the background push task to complete before retrying.

## EnterWorktree inside the sandbox

- The name form (`EnterWorktree(name=...)`) makes the worktree through the
  `WorktreeCreate` hook, `hook-worktree-create.sh` (#947). The hook runs
  outside the sandbox. It makes `<repo>/.claude/worktrees/<name>` on branch
  `claude/<name>-<first 8 of the session id>`, from `origin/HEAD`. Sandboxed
  `git add`, commit and push work there (verified 2026-12-22 on ASIAGO, in a
  main session).
- Since Claude Code 2.1.323 the sandbox blocks commits in a launch-repo
  worktree the session was not started in or given. Other repos' worktrees
  commit without it (verified 2026-11-16 in claude-config). The path form
  gives the session that worktree, so sandboxed `git add` and `git commit`
  work there (verified 2026-11-15 in the launch repo). The hook allows it only
  for a worktree at `<repo>/.claude/worktrees/<name>` of that same repo.
- While inside, a guard refuses compound Bash commands (`source`, heredocs,
  some pipes) and any command whose cwd is the shared checkout. Run a script
  from the scratchpad with `bash <script>`, or split the command.
- Leave with `ExitWorktree(action="keep")`. Never `remove`: post-merge cleanup
  is the `gh pr merge` cleanup and `worktree-reap.sh`, both below.
- Raw `git worktree add` and `git worktree remove` fail in the sandbox, which
  makes `.git/worktrees` read-only. Do not use them. Make worktrees with the
  name form, as Protocol 1 says.
- For a repo that is not the launch repo, `cd /abs/clone` in an earlier Bash
  call. The name form makes the worktree in the repo of the session's cwd.
  The hook does not fetch: run `git -C /abs/clone fetch origin` first. The
  slug rule and the allowed owners are in `scripts/lib-worktree.sh`.
- To use a worktree that another session or agent made, `cd` to its clone,
  then call the path form. Sandboxed merge, commit and push worked there
  (verified 2026-12-22 on ASIAGO).
- A subagent can work in a worktree that the main session made with the name
  form and then left with `keep`. Use `git -C <literal path>`. Sandboxed
  `git add` and `git commit`, with the reviewers, worked (verified 2026-12-22
  on ASIAGO).
- Agent `isolation: "worktree"` makes
  `<launch repo>/.claude/worktrees/agent-<id>` on `claude/agent-<id>-<sid8>`
  through the same hook. Sandboxed git writes worked there (verified
  2026-12-22 on ASIAGO). It targets only the launch repo.
- Claude Code did not remove that `agent-<id>` worktree after the agent
  finished. `worktree-reap.sh` refuses a worktree with no merged PR. An unused
  one has no sandbox-safe cleanup yet: ask Andrew.
- Seen 2026-12: while the main session is inside a worktree, running
  subagents' Bash calls stall. Enter, do the work, and exit while agents are
  idle.
- MIMOLETTE: `~/Developer` is a symlink, and the hook judges a repo by its
  real path. The hook made a claude-config worktree there (verified
  2026-12-28). The `iterm-home` `clean` key must hold the real path, not the
  `~/Developer` one.
- One clone may be outside `~/Developer`: `smartwatermelon/dotfiles` at the
  real path of `~/.dotfiles`, where MIMOLETTE keeps it. A `~/Developer/<link>`
  to any other place is refused: the sandbox can write `~/Developer`, so a
  link there proves nothing.
- Not verified on TILSIT.

## `gh pr merge` removes the PR's worktree

- After a `--delete-branch` merge run inside a clone, `gh` itself removes the
  head branch's linked worktree, then the local branch. With `-R owner/repo`
  it does no local cleanup.
- Run the merge as one bare Bash command, after a `cd` to the clone in an
  earlier call: `gh pr merge <N> --squash --delete-branch`. Its
  `sandbox.excludedCommands` entry is `gh pr merge *`.
- The form `cd <clone> && gh pr merge ...` ran sandboxed on 2026-12-22. There
  the removal failed part-way and deleted tracked files from the worktree.
  Restore them with `git -C <worktree> restore <files>`, then run the reaper.

## Removing a merged worktree (`worktree-reap.sh`)

- Claude Code does not remove worktrees that subagents or earlier sessions
  made, and a sandboxed `git worktree remove` cannot write the launch repo's
  `.git/worktrees`. The reaper removes one such worktree outside the sandbox.
- Run it as one bare Bash command, with absolute paths and nothing else:
  `/Users/<you>/.claude/scripts/worktree-reap.sh /Users/<you>/Developer/<repo> <name>`.
  Its `sandbox.excludedCommands` entry is `${HOME}/.claude/scripts/worktree-reap.sh *`,
  with `${HOME}` written out by the build. A `~` form, a pipe, `cd`, `$(...)`
  or a redirect may keep it sandboxed, and then it fails.
- It removes `<repo>/.claude/worktrees/<name>` with `git worktree remove
  --force`, then deletes its branch with `git update-ref -d` at the checked
  tip. It does not pull: run `git -C <repo> pull --ff-only` after it.
- It refuses, with `🛑 BLOCKED`, a Rule and a Fix, unless all of these hold:
  - the repo is a primary checkout directly under `~/Developer` (or
    `smartwatermelon/dotfiles` at `~/.dotfiles`) with a real `.git`
    directory and an allowed origin owner (the create hook's rules);
  - the repo's own config (and `config.worktree`) has no `filter.*` and no
    `include`, since those could run code outside the sandbox. One exception,
    decided 2026-12-16: claude-config's `iterm-home` filter is allowed by exact
    name and value, all three keys (`clean` = `<repo>/scripts/normalize-iterm-home.sh`,
    `smudge` = `cat`, `required` = `true`). Andrew accepts that its script is
    agent-writable;
  - the worktree is a registered, unlocked, linked worktree on a `claude/`
    branch (`arich/` for beacon-biosignals), not origin's default branch,
    and its `.git` file and `.git/worktrees/<name>` point at each other;
  - it has no modified, staged or untracked files, and every submodule folder
    is empty. Ignored files (build output, `node_modules`, `.env`) are deleted
    with it;
  - `origin/HEAD` is set, and the branch is not the one it names;
  - nothing is lost, by one of two proofs. First: a merged PR of this repo had
    exactly this tip as its head. A PR merged before more local commits is refused.
  - Second, checked only when no merged PR matches: the tip has no commits of
    its own. GitHub's compare must show it on the default branch.
  - GitHub's default branch must also be the one `origin/HEAD` names.
- The second proof covers a worktree that Agent `isolation: "worktree"` made
  and the agent never used. Make sure no running agent still uses it.
- Both checks read GitHub as the read-only checks App
  (`hooks/lib-app-token.sh`). If 1Password is locked or the App is not on that
  owner, it refuses.

## pnpm in the sandbox: operation lock

- `ERR_PNPM_STORE_DIR_OPEN_OPERATION_LOCK ... Operation not permitted` comes
  from pnpm's operation lock in `/tmp`, not from the store.
- Give pnpm a runtime folder under `$TMPDIR`:

  ```bash
  mkdir -p -m 700 "$TMPDIR/pnpm-rt"
  XDG_RUNTIME_DIR="$TMPDIR/pnpm-rt" npx --yes pnpm@<ver> install --lockfile-only --ignore-scripts --dir /abs/workspace
  ```

- Verified 2026-12-22 on ASIAGO.

## Read-only ssh to MIMOLETTE and TILSIT

- For read-only work on those Macs, use `ssh mimolette-ro <cmd>` or
  `ssh tilsit-ro <cmd>`. They log in as `agentro`, which cannot write or read
  credentials (dev-env `docs/runbooks/agent-ro.md`).
- On ASIAGO these run with no prompt and no classifier check. Only two forms
  match: `ssh <alias> <cmd>` and
  `ssh -o BatchMode=yes -o ConnectTimeout=10 <alias> <cmd>`.
  Other option sets are not covered: the classifier judges them.
- Put no option after the alias. A deny rule refuses it, because ssh still
  reads `-l`, `-i` and `-o` there.
- Make the whole Bash command one plain foreground ssh call. A local `>`
  redirect, `$(...)` or `run_in_background` breaks the sandbox exclusion.
- Only those two forms, plus one ASIAGO entry, are in `sandbox.excludedCommands`,
  start-anchored. ASIAGO also excludes `ssh dsadmin@romano.local *`, for the
  read-only settings checks its auto-mode rule allows. Every other ssh, and
  all rsync and scp, runs sandboxed: no SSH keys, and `.local` names do not resolve.
- Never use the owner logins (`mimolette.local`, `tilsit.local`) for
  read-only work.
- Never use `agentro@<host>.local`. The ssh wrapper's host block catches the
  `.local` name and logs in as the owner, so the `agentro` user is ignored.

## Simulator and emulator tools on MIMOLETTE

- `machine-settings/hosts/MIMOLETTE.json` lists `xcrun simctl *`, `maestro *`,
  `adb *`, `npm run ios:simulator*`, `npm run ios:screenshots*` and the other
  mobile scripts in `sandbox.excludedCommands`. Inside the sandbox,
  `xcrun simctl` cannot reach CoreSimulatorService ("connection became
  invalid", "Connection refused").
- An entry matches the command text, and every command in the Bash call must
  match one. Checked 2026-12-08 with Claude Code 2.1.340:
  - Runs unsandboxed: `xcrun simctl list devices`,
    `xcrun simctl list devices 2>&1`.
  - Stays sandboxed: `xcrun simctl list devices | grep Booted`,
    `FOO=1 xcrun simctl list devices`, `/usr/bin/xcrun simctl list devices`.
  - The docs say a `cd`, a redirect to a file or a `$(...)` also keeps the
    whole call sandboxed, so `cd mobile && npm run ios:simulator` fails.
- Make the call one bare command. To run an npm script from another folder,
  use `npm run ios:simulator --prefix <abs path to mobile>`; npm runs the
  script in that folder. Filter output in a second call, not a pipe.
- Do not add `grep`, `head` or other general commands to the list to make a
  pipe match: that takes them out of the sandbox everywhere.

## Repository layout detail (claude-config)

- **Deploy clone** at `~/.local/share/claude-config` is kept on `origin/main`
  by a LaunchAgent (`com.smartwatermelon.claude-config-deploy`, every 10
  minutes; a crontab entry on a host with no GUI login).
- **Deploy now:** `claude-config-deploy`, in a terminal (outside Claude Code).
  The old `~/Developer/claude-config/install.sh --sync` now just runs that
  deploy (only `--dev` links the working checkout).
- **Dev mode:** `~/Developer/claude-config/install.sh --dev` links `~/.claude`
  to the working checkout. The status line shows `[DEV hooks]` and
  SessionStart says so. The LaunchAgent leaves it for 12 hours, then redeploys
  main. `claude-config-deploy` ends it at once.
- **Deploy health:** a refused deploy shows `[DEPLOY: <key>]` in red in the
  status line; no good run in 2 hours shows `[DEPLOY stale <age>]`.
  SessionStart prints the same notice. Next step: `claude-config-deploy status`
  in a terminal.
- This repo tracks no submodules. Plugin marketplaces under
  `~/.claude/plugins/marketplaces/` are cloned and kept current by Claude Code
  itself — runtime state, not repo content. Do not re-add one to track a
  marketplace.
- `docs/plans/` exists for design/planning docs and should be committed.
- Key scripts: `install.sh` (symlink bootstrap),
  `scripts/claude-config-deploy.sh` (deploy job, bootstrap, LaunchAgent),
  `scripts/update-tools.sh` (symlink repair + `~/.claude` audit),
  `scripts/post-push-status.sh <PR#>` (CI status polling).

## Return to Main Documentation

[CLAUDE.md](../CLAUDE.md)
