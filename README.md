# limen-install

One script to get a machine ready for development.

It installs [hermetic](https://github.com/forkcloser/hermetic), which fetches, verifies
and runs pinned tools, and through it the machine toolset: [`limen`](https://github.com/farcloser/limen),
our project scaffolding and verification tool, [`gh`](https://github.com/cli/cli), which
limen's `github` subcommands run, and on macOS/arm64 the OpenSSH fork and taciturn.

Everything else is per-project, and once a project is scaffolded, can be done through `just`.

## Usage

```bash
./limen-install
```

The script is idempotent, and can be used for fresh install and updates.

What it does:
- **hermetic**: the pinned release's two programs, `hermetic` and the launcher that ships
  beside it, placed in the script's own directory (`~/.local/share/limen-install/bin`),
  verified against the release's `checksums.txt` whose sha256 the script pins, and against
  GitHub's build provenance where `gh` is signed in; already-present programs are
  converged to the pinned version.
- **shell config**: one line, two directories on your `PATH`, the root's `bin` and the
  script's own, appended to your shell rc only if missing. If anything changed, open a
  new shell to pick it up.
- **the manifest**: `hermetic.toml` and `hermetic.lock`, the machine's manifest and its
  lock as this repository carries them in [`toolset/`](toolset), written into the root's
  configuration directory on every run.
- **tools**: `hermetic install --global` installs the toolset into the root's store, from
  the lock and nothing else: nothing is resolved on the machine, and a lock that does not
  answer its manifest ends the run. `hermetic setup` then links every name of the toolset
  in the root's `bin`.

### On Windows

```powershell
powershell -ExecutionPolicy Bypass -File .\limen-install.ps1
```

The PowerShell script is the one entry point there. It provides Git for Windows, whose
git-bash everything else runs under, at the release the script pins, then runs
`./limen-install` under it. Which Git, on every run:

- **none on the machine**: the pinned release is installed machine-wide, with its
  installer, and marked as the script's (a `.limen-install` file in its directory).
  That takes an elevated PowerShell (Run as administrator);
- **the machine's is the script's**: upgraded when it is older than the pin, from an
  elevated PowerShell too;
- **the machine's is someone else's**: left as it is. The script keeps a Git of its own,
  the portable build, under `%LOCALAPPDATA%\limen-install\Git`, at the pin, and runs
  `./limen-install` under that one.

A Git the script installed before it left that mark reads as someone else's: an empty
`.limen-install` file in `C:\Program Files\Git` hands it over.

## The root

The root is `HERMETIC_HOME`, one directory for everything, or hermetic's defaults for the
platform: `~/Library/Application Support/hermetic` on macOS; `${XDG_DATA_HOME:-~/.local/share}/hermetic`
on Linux, with the manifest in `${XDG_CONFIG_HOME:-~/.config}/hermetic`; `%LOCALAPPDATA%\hermetic`
on Windows, with the manifest in `%APPDATA%\hermetic`. `hermetic root` names the
directories. The root's `bin` holds one link per name of the toolset, `limen`, `ssh` and
the rest, each to hermetic's launcher, which runs the tool the manifest pins under that
name. That directory is hermetic's alone, remade whole by `hermetic setup`, so the two
programs the script installs live in a directory of its own,
`${XDG_DATA_HOME:-~/.local/share}/limen-install/bin` (`%LOCALAPPDATA%\limen-install\bin` on
Windows), and both directories go on `PATH`. Nothing else of the toolset is exported into
the shell. Inside a project, a name the project's own `hermetic.toml` provides is the
project's.

A machine set up by an installer of this repository from before that layout is moved by
hand, once. hermetic refuses a root that holds an earlier hermetic's files, and says so
with the command that removes it; run that command, then `./limen-install`. The `PATH`
line the earlier installer left in the rc is not this one's, and stays until removed.
Then, where `limen-install-agent` was used: remove the sessions' root the same way
(`<agent root>/hermetic`) and run `limen-install-agent` again. Its verify step meets the
agent's refusal and prints the two commands that give the bot's key the fork's two clients
as peers by code requirement, one entry a call (below). Last, take away every `path=`
peer the key still holds: `taciturn key peers <name>` lists them and `taciturn key peers
<name> -remove '<entry>'` removes one. A path peer is whoever can put a file at that path,
and one of the earlier entries is a glob under the sessions' root, which a session writes.

## The toolset

The machine's manifest, [`toolset/hermetic.toml`](toolset/hermetic.toml), is the machine
toolset: `limen`; `gh`, so that `limen github` and the update-App steps of `limen
bootstrap` run from any directory (inside a project, the project's own `gh` answers
instead); [`gh-stack`](https://github.com/github/gh-stack), the `gh` extension a native
stack is made with, attested like the rest and never installed by `gh` itself, which pins
nothing by digest and re-signs the binary it fetches; and on macOS/arm64
[packcloser/openssh](https://github.com/packcloser/openssh) — OpenSSH with security keys
built in (`ssh`, `ssh-agent`, `ssh-add`, `ssh-keygen`, `ssh-keyscan`, `scp`, `sftp`,
`ssh-agent-install`, `sshd-install`, `sshd-uninstall`) and
[forkcloser/taciturn](https://github.com/forkcloser/taciturn), the ssh-agent for Secure
Enclave keys the sessions sign and push through; both are excluded elsewhere. Each tool
names who signs its release, and [`toolset/hermetic.lock`](toolset/hermetic.lock) holds
the digest of every file of every platform, so a machine installs from the lock without
resolving anything. Renovate moves a version in the manifest, the
`update-installer-checksum` workflow resolves the lock again on that branch (`just
toolset-lock`, with the hermetic the script pins), and a tag ships the pair to every
machine the next night. The ssh-agent
launchd agent (`org.packcloser.ssh_agent`) is part of the toolset: it runs the package by its
real path, so whenever the loaded agent is not the pinned package — none loaded, an older
one, a hand-unpacked one — the script runs the package's `ssh-agent-install`, which installs
and starts it. The server (`org.packcloser.sshd`) is yours to turn on and off with
`sshd-install` and `sshd-uninstall`: the script only moves a loaded server onto the pinned
package, and never starts or stops one. taciturn's agent (`org.forkcloser.taciturn`) is
yours to install once, `taciturn install`, with the bot's key and its policy; the script only
moves a loaded agent onto the pinned package the same way. `LIMEN_INSTALL_NO_LAUNCHD=1`
makes a run load no service — neither the agent nor the nightly job; their files are still
written — for a test in a throwaway HOME on a machine with a real agent.

## The nightly update job (macOS)

The first run installs a launchd agent, `world.farcloser.limen-install`, that re-runs the
latest release of this script every night (04:17 local; log in
`~/Library/Logs/limen-install.log`). It fetches the script, the manifest and its lock over
plain https from the release tag — no clone, no credential, no key: the trust is TLS to
github.com and the ruleset that lets only the repository's admins create a `v*` tag — and
runs it with the system's tools first on `PATH`, and a root named with `HERMETIC_HOME`
exported, since launchd sources no rc.
The job only moves forward: it records the release it ran
(`~/.local/share/limen-install/last-release`) and refuses an older one, since the release
GitHub calls latest can be pointed at an older tag by any account that may write to the
repository. Going back on purpose is removing that file.
The agent is reloaded when its plist changes, except from inside the nightly run
itself (that would kill the running job; the next login loads it). A run is bounded: each
download the script makes has a time limit, and the job gives the whole run an hour, since
launchd does not start a job again while an earlier run of it is still there, so one that
hung would be the last. One run holds the machine at a time: a hand run started while the
nightly one is at work, or the other way round, stops and names the process that holds
it, and a lock whose holder is gone is taken over. Linux and Windows get no job yet: run
the script by hand there.

A job that fails at night says so nowhere a person looks, so the runner writes down how
each run ended (`~/.local/share/limen-install/last-run`: the time, the release, the exit
code), and the script reports it:

```bash
./limen-install --status
```

`--status` writes nothing. It says whether the root holds the manifest and the lock
beside the script that was run (so, run from the latest release's checkout, whether this
machine is current), whether the nightly job is loaded, and how its last run ended, and
it ends 1 when there is something to look at: a file of the two that differs, a job that
is not loaded, a run that failed, a last run two days old or more, or no run recorded two days after the job was
installed.

## Versioning

A tag is a version of this repository, on its own line: the script, the nightly
job and the toolset it pins change at their own pace, and a tag says that
something here changed, not which limen it installs. The limen it installs is
the version in `toolset/hermetic.toml`, which Renovate moves like the others; `limen
version` on the machine is the answer to that question. Tags are signed and
cut by hand on `main`. There are no release assets: a tag's source tarball is
the release.

## Letting a coding agent contribute: limen-install-agent

A second, optional bootstrap sets a machine up so a Claude Code session can
commit and push as a **dedicated bot identity** — signed commits, over ssh,
from inside its sandbox — without ever holding a key it could read. The
reasoning and the doctrine are the "coding agents as contributors" chapter of
[limen's book](https://github.com/farcloser/limen/tree/main/book); this is
the mechanics. macOS only: the key lives in the Secure Enclave.

Before running it, three manual steps:

1. **A machine-user GitHub account** for the bot (one per person is allowed by
   GitHub's terms), with two-factor auth. Invite it as an **outside
   collaborator** with write access on the repositories it may push to —
   never as an org member, so it inherits no org-wide defaults.
2. **[taciturn](https://github.com/forkcloser/taciturn)** installed and its agent
   loaded (`taciturn install`), and a key created for the bot that signs
   without a prompt, allowed for `git@github.com` and for the `git` sshsig
   namespace (`taciturn key create` with the fork's `ssh` and `ssh-keygen` as
   its peers, each by its code requirement, `key allow`, `key sshsig`; the script
   prints the three commands with the requirements filled in when the agent does
   not serve the key) — the
   repository rulesets (pull requests, signed commits) are the veto, not a
   touch the human ends up performing blindly. Its public key,
   `taciturn key list --format ssh`, goes to a file. A machine still on
   Secretive names that agent's socket with `--socket`.
3. That public key registered on the bot's GitHub account **twice**: as an
   authentication key and as a signing key.

Then:

```bash
./limen-install-agent --org <organization> <bot-login> <bot-email> <public-key-file>
```

What it does (idempotent — re-run to converge):

- **ProxyCommand helper**: `~/.claude/bin/ssh-connect-proxy`, an authenticated
  HTTP CONNECT tunnel through the sandbox's egress proxy. The sandbox's own ssh
  wiring uses an unauthenticated `nc`, which its proxy refuses.
- **Signing wrapper**: `~/.claude/bin/ssh-keygen-agent`, the toolset's `ssh-keygen`
  (packcloser/openssh, by its real path: git execs the signer with no shell in
  between) with the agent socket pinned inside it. The sandbox rewrites
  `SSH_AUTH_SOCK` to a launchd socket it then denies — even when
  `settings.json` sets it — so the socket has to travel inside what git
  execs: this wrapper for signing, `-o IdentityAgent` in `core.sshCommand`
  for ssh.
- **farclauder**: `/Users/apostasie/.claude/bin/farclauder`, run outside the sandbox through
  `sandbox.excludedCommands`, for what the sandbox's built-in protected paths
  refuse and no setting unlocks. `farclauder worktree remove <path>` removes a
  worktree under a clone's `.claude/worktrees`, its checkout and its record in
  `.git/worktrees`, which `git worktree remove` cannot do from a session: the
  record's `commondir` and the worktree's `.claude` entries are protected. It
  is the one call a session makes to remove a worktree it has checked holds no
  work in progress; it refuses a locked worktree. It runs no git. The
  exclusion matches the call's text and names the absolute path, so a session
  runs `/Users/apostasie/.claude/bin/farclauder worktree remove <path>` as the
  whole command: the `~` form, a wrapper, a chain or a redirect stays
  sandboxed. `farclauder utm push <vm> <local file> <guest path>` and
  `farclauder utm pull <vm> <guest path> <local file>` copy one file into a
  UTM guest and out of it: `utmctl file push` reads its standard input and
  `utmctl file pull` writes its standard output, and the redirect a session
  would write takes the call out of `utmctl`'s own exclusion. The local file
  is a file of `/private/tmp/claude-<uid>/farclauder-utm` (`farclauder-utm`
  in a session's `$TMPDIR`), a directory the session makes, and of no other:
  the temporary directory itself holds paths the sandbox keeps from a
  session. The file is opened once, by a call that follows no link: a push
  reads a regular file whose only name is that one, and a pull creates its
  file, never writing over a name that exists.
- **Pinned host keys**: `~/.claude/known_hosts`, GitHub's keys from its
  published list — the sandbox is denied `~/.ssh`, and there is no
  trust-on-first-use.
- **Claude Code settings** (`~/.claude/settings.json`, merged, backed up):
  the agent socket allowed into the sandbox and its key store
  (`~/Library/Application Support/taciturn/keys`) denied to it, and one variable,
  `GIT_CONFIG_GLOBAL`, naming the sessions' git configuration.
- **The sessions' git configuration** (`~/.claude/gitconfig`, rewritten whole on every
  run, readable and not writable by a session like the gh token beside it): name,
  email, signing key, the signing wrapper as `gpg.ssh.program`, `core.sshCommand`
  running the toolset's `ssh` by real path with the agent pinned and the bot key's
  algorithm as the one accepted (the fork's default list carries no ECDSA), an empty
  excludes file
  (git's default under `~/.config` is denied to sessions), `push.autosetupremote`
  off (the harness protects every `.git/config` under a session's root), and the
  gh credential helper for https reads. With `GIT_CONFIG_GLOBAL` set, a session's
  git never reads the human's `~/.gitconfig` or `~/.config/git`, so neither needs to
  be readable and the human's config may live wherever it likes. The toolset comes
  first, `limen-install` has run; and this script runs again after an openssh bump
  moves the path (hermetic keeps the old version until it is pruned, so nothing
  breaks in between).
- **The sessions' tool root** (`--agent-root`, default `~/.local/share/limen-agent`):
  a hermetic root of their own, a home for the verifiers, and the Go, cargo and
  XDG caches, all a session may write, so nothing a sandboxed command writes is
  ever executed outside the sandbox. A session may always write its own working
  directory, so a session started in a checkout is confined to that checkout;
  `--write DIR`, optional and repeatable, adds a directory exactly as given, for a
  machine where sessions must reach beyond their own root. The settings `env`
  points `HERMETIC_HOME`, `GOPATH`, `GOMODCACHE`, `GOCACHE`, `CARGO_HOME`,
  `XDG_CACHE_HOME` and `LIMEN_AGENT_HOME` (the home: slsa-verifier keeps its TUF
  cache under `$HOME/.sigstore` and reads no other variable) into the root; the
  sandbox's write list becomes the root plus any `--write` directories, and the
  human's tool roots, Go caches, cargo and sigstore cache leave it. The sessions'
  hermetic root (`<agent root>/hermetic`) gets its own copy of the machine's
  manifest and lock, and the toolset installed into a store of its own. A root
  keeps its own two files, and nothing runs this script at night, so the script
  records where the root is (`~/.local/share/limen-install/sessions-root`) and
  `limen-install` brings it along at every run of its own, the nightly one
  included: the two files, then `hermetic install --global` under that root.
  Each file goes in by a rename, so a session reads an old file or a new one,
  never a truncated one. A root that is gone is said on one line of the run and
  left alone. The root also gets a `config.toml` naming what a session's
  machine sets and a tool run in a project's sealed environment needs (the
  sandbox's temporary directory and its ssh command, the sessions' caches and
  home, the bot's git, ssh and gh configuration). Run from a shell whose
  hermetic root is already the sessions' (a session's own shell), the script
  refuses: the copy would be of the root's own files. Nothing per repository: a
  session allows a checkout itself. `gh stack` is the toolset's `gh-stack`: `share/gh/extensions/gh-stack`,
  where a session's `gh` looks (`XDG_DATA_HOME` is the root's `share`), links to a
  directory whose `gh-stack` is a link to the machine's link of the name, so the
  extension is the pinned release's file, verified like the rest of the toolset,
  and `gh` never upgrades it.
  A session's `PATH` is left alone: the harness writes
  its own process `PATH` into the shell snapshot as a literal, so no rc file can
  put a directory first. The machine root's `bin` and the installer's programs
  stay on it, read-only to sessions: a name typed in a session finds the machine's
  link, whose launcher hands it to hermetic under the root `HERMETIC_HOME` names.
  The links and the launcher `hermetic install` leaves in the sessions' root are
  on no session's `PATH`. The `permissions.deny`
  baseline is written in full, in `~` form: Read denials on the home's credential
  stores (never the keychain, which gh needs), Edit denials on every dotfile
  letter that holds no sandbox write location, on the launch agents and app data,
  and on each project's own settings and hooks, and denials by name on every MCP
  tool that runs a command or touches files on the host outside the Bash
  sandbox (the desktop app's Terminal panel, the GoLand server, the iOS
  simulator's build, the browser pane's dev servers, the app's host actions); Read and Edit rules
  also become sandbox denials for every command. The sandbox baseline follows: the reviewed
  network allowlist and deny list (added to, never pruned), no mach service, Apple
  events off, the one exclusion (UTM's `utmctl` by absolute path), and the harness
  settings that go with it (transcripts kept a week, no background traffic; bypass
  mode cannot be refused from user settings). The hand-kept hook that auto-allowed
  sandboxed commands is dropped from the settings (the sandbox auto-allows them
  itself); its file is left for the human.
- **Verification**: the agent serves the key, and GitHub authenticates it as
  the bot.
- **The bound on the sessions' Go build cache**: a launchd agent,
  `world.farcloser.limen-agent.gocache`, that runs `~/.claude/bin/gocache-trim`
  every hour and when it is loaded. Go trims its build cache by age and never
  by size: an entry goes five days after its last use, and each commit a
  session gates leaves a build of its own, so the cache holds five days of
  every session's work whatever is left of the disk. Over 40 GiB, the trimmer
  removes entries least recently used first until the cache is under, and
  never one used in the last two hours (three by the entry's own time, which
  Go moves at most once an hour): a go command reads an entry by its path
  after it has looked it up, and one removed in between fails that build. The
  bound is soft for that reason: what was used in those hours stays whatever
  its size. Only entries go, by the names Go gives them; the fuzzing corpus
  kept in the same directory stays. The trimmer runs outside the sandbox on a
  directory every session writes, so it lives where no session writes and
  follows no link inside the cache. A run that removed something says so on
  one line of `~/Library/Logs/limen-agent-gocache.log`, which starts again over
  a mebibyte; a run that found the cache under the bound says nothing. The job
  is reloaded when its plist changes; `LIMEN_INSTALL_NO_LAUNCHD=1` writes the
  plist and loads nothing.

Inside a session, plain `git` is the interface. The sandbox exports a
`GIT_SSH_COMMAND` into every command, naming a bare `ssh`, and it outranks
`core.sshCommand`; the rig makes that command work as it is. Bare `ssh` is the
machine's link of the name, which runs the sessions' root's own copy of the fork,
and the bot key's peers name the fork's two clients by code requirement (the
signer and the program's identifier), which a copy in any root and the next
version satisfy alike. The client options (the agent,
the bot key's algorithm, the pinned `known_hosts`, strict checking) are
**the sessions' ssh client options**, `<agent root>/ssh_config`, which the fork's
`ssh_config` reads first through `Include ${SSH_CONFIG_INCLUDE}`; only the sessions'
settings `env` sets that variable, so the human's own ssh never reads the file.
A push is allowed here, before auto mode's classifier sees it: `Bash(git push *)`. The
rule is on the command's first words and looks at nothing after them, so what it allows
is any `git push`: to any destination, forced or mirrored, and with an option that runs a
program (`--receive-pack`), all inside the sandbox and none of it reviewed. It holds only
for a push that is the whole command: in a chain every part has to be allowed, and no
rule matches past an environment assignment. There is no rule for `git -C <tree> push`,
and a session pushes from inside its tree: a `*` ahead of the subcommand stands for any
option and any subcommand, `-c alias.x='!program' x push` among them, so that shape
would allow every program, not a push.

`--org NAME`, optional and repeatable, names a GitHub organization or account the
sessions push to. It bounds nothing in the rule above. The settings tell the classifier
those repositories are the machine's own source control (`autoMode.environment`, which
it reads from the user's settings only), for what it still judges: a pull request, a
push under `git -C`. Like `--write`, the list is the run's: an organization not named
again is no longer listed.

Remaining, per repository: the bot's line in `.lint-signers`, so
`just lint`'s commit check verifies its signatures — the script prints it.

## After bootstrapping

Scaffold a new repository with:

```bash
limen bootstrap [-license id] [-holder name] <path>
```

(bootstrap installs the pinned tooling itself). To type a repository's tools by name,
from its root:

```bash
hermetic allow
```
