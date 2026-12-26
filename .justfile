# This file is the project's own — add recipes below. Keep the import: it
# mounts every shared limen task under `just do ...`.
import '.limen/just/main.just'

lint: do::lint::default
fix: do::fix::default
test: installer-checksum checksum-steps smoke git-plan pin-write failure-paths agent-put farclauder merge-settings agent-root gocache-bound

# --- added by limen fix: the recipe the security workflow runs ---
security: do::security::default

# The installer script pins hermetic by version and by the sha256 of its
# release's checksums.txt, and the script refuses itself when the two
# disagree. The checksum workflow keeps them paired on Renovate's branches,
# but nothing in CI would otherwise run the download, so a version bump that
# left the old sha256 behind would be green until a laptop ran it. This
# downloads the pinned release's checksums.txt and compares.
installer-checksum:
    #!/usr/bin/env bash
    set -euo pipefail
    version=$(sed -n 's/^readonly HERMETIC_VERSION="\(.*\)"$/\1/p' limen-install)
    expected=$(sed -n 's/^readonly HERMETIC_CHECKSUMS_SHA256="\(.*\)"$/\1/p' limen-install)
    [ -n "$version" ] && [ -n "$expected" ] || { echo "limen-install: HERMETIC_VERSION or HERMETIC_CHECKSUMS_SHA256 not found" >&2; exit 1; }
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/installer-checksum.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    curl --proto '=https' --tlsv1.2 -fsSL --retry 5 --retry-delay 3 --retry-all-errors -o "$scratch/checksums.txt" \
        "https://github.com/forkcloser/hermetic/releases/download/${version}/checksums.txt"
    actual=$(sha256sum "$scratch/checksums.txt" | cut -d' ' -f1)
    if [ "$actual" != "$expected" ]; then
        echo "hermetic ${version}'s checksums.txt hashes to ${actual}, limen-install pins ${expected}: the pair moved apart" >&2
        exit 1
    fi
    echo "hermetic ${version}: checksums.txt matches the pin"

# The machine's manifest, toolset/hermetic.toml, resolved again into the lock
# beside it: what follows a version moved in the manifest, by hand or by
# Renovate, whose branch the checksum workflow runs this on. The lock is
# written by the hermetic the installer pins, installed as the installer
# installs it (its own function, lifted), since that is the one that reads the
# lock on a machine; in a throwaway root, where the manifest is the root's own
# as it is on a machine. Nothing of this repository's environment reaches it
# but the network and a token for GitHub's API.
[unix]
toolset-lock:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/toolset-lock.XXXXXX")
    # hermetic's store is read-only, to its owner too.
    trap 'chmod -R u+w "$scratch" && rm -rf "$scratch"' EXIT
    lift() { # lift <function>...: each function's text, from the script
        for name in "$@"; do
            sed -n "/^$name() {/,/^}\$/p" limen-install | grep . || { echo "toolset-lock: \`$name() {\` not found in limen-install" >&2; exit 1; }
        done
    }
    {
        # shellcheck disable=SC2016 # the harness's own variables, expanded when it runs
        printf 'set -euo pipefail\nlog() { :; }\nok() { :; }\nerr() { printf "%%s\\n" "$*" >&2; }\nOWN=%q\nPROGRAMS="$OWN/bin"\nSCRATCH=()\n' "$scratch/own"
        sed -n '/^readonly HERMETIC_VERSION=/p; /^readonly HERMETIC_CHECKSUMS_SHA256=/p; /^is_windows() {/p' limen-install
        lift verify_sha256 hermetic_asset programs hermetic_bin install_hermetic
        printf 'install_hermetic\n'
    } > "$scratch/harness"
    for line in 'readonly HERMETIC_VERSION=' 'readonly HERMETIC_CHECKSUMS_SHA256=' 'is_windows() {'; do
        grep -qF -- "$line" "$scratch/harness" || { echo "toolset-lock: \`$line\` not found in limen-install" >&2; exit 1; }
    done
    # clean <command…>: the command with the system's tools and nothing of
    # this repository's environment, which names a root of its own.
    clean() {
        env -i HOME="$scratch" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" \
            HERMETIC_GITHUB_TOKEN="${HERMETIC_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}" \
            HTTP_PROXY="${HTTP_PROXY:-}" HTTPS_PROXY="${HTTPS_PROXY:-}" NO_PROXY="${NO_PROXY:-}" \
            http_proxy="${http_proxy:-}" https_proxy="${https_proxy:-}" no_proxy="${no_proxy:-}" \
            "$@"
    }
    clean bash "$scratch/harness"
    mkdir "$scratch/root"
    cp toolset/hermetic.toml toolset/hermetic.lock "$scratch/root/"
    clean env HERMETIC_HOME="$scratch/root" "$scratch/own/bin/hermetic" lock --global
    if cmp -s "$scratch/root/hermetic.lock" toolset/hermetic.lock; then
        echo "toolset-lock: toolset/hermetic.lock answers its manifest"
    else
        cat "$scratch/root/hermetic.lock" > toolset/hermetic.lock
        echo "toolset-lock: toolset/hermetic.lock written again"
    fi

[windows]
toolset-lock:
    @echo "toolset-lock: unix only, where the checksum workflow runs it"

# The checksum workflow's two steps of its own, lifted from the workflow as
# they are written and run here, since nothing runs the workflow but a
# Renovate branch. The step that recomputes the sha256 of the Git for Windows
# assets runs against a curl that answers each URL with the URL itself: every
# checksum line must then hold the sha256 of its own asset's URL, for a first
# build (whose asset leaves the build number out) and for a rebuild, and
# nothing else in the script may move. The step that commits runs in a
# throwaway repository against a curl that keeps what it is sent: the commit
# carries the files that changed, of the three the workflow writes, and only
# those, and none is made when none did.
[unix]
checksum-steps:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/checksum-steps.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    here="$PWD"
    # The steps run in scratch directories, where no project is found by
    # walking up: the pinned tools resolve from this repository's pins.
    export HERMETIC_CONFIG="${HERMETIC_CONFIG:-$here/.hermetic/hermetic.yaml}"
    # step <name>: the script of the workflow's step of that name.
    step() {
        awk -v name="$1" '
            $0 == "      - name: " name { found = 1; next }
            found && !body && /^      - / { exit }
            found && /^        run: \|$/ { body = 1; next }
            body && !/^          / && !/^$/ { exit }
            body { sub(/^          /, ""); print }' "$here/.github/workflows/update-installer-checksum.yaml"
    }
    {
        # shellcheck disable=SC2016 # the stand-in's own variables
        printf '%s\n' 'set -eo pipefail' \
            'curl() { local out="" url=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done; [ "${REFUSED:-}" != "${url##*/}" ] || return 22; printf "%s" "$url" > "$out"; }'
        step 'Recompute the sha256 of the Git for Windows assets for the pinned tag'
    } > "$scratch/recompute"
    grep -qF 'limen-install.ps1' "$scratch/recompute" || { echo "limen-install: the step that recomputes the Git for Windows checksums was not found in the workflow" >&2; exit 1; }
    # at <tag>: a copy of the script pinned to that tag, in a directory of
    # its own, where the step is then run.
    at() {
        rm -rf "$scratch/work"
        mkdir "$scratch/work"
        sed "s/^\(\$GitTag = \)'.*'$/\1'$1'/" limen-install.ps1 > "$scratch/work/limen-install.ps1"
        grep -qxF "\$GitTag = '$1'" "$scratch/work/limen-install.ps1" || { echo "limen-install: no \$GitTag line in limen-install.ps1" >&2; exit 1; }
    }
    # rest <script>: the script without its tag and its checksum lines.
    rest() { grep -v -E "^(\\\$GitTag = |    '(Git|PortableGit)-[^']*' *= )" "$1"; }
    while read -r tag key asset; do
        if [ "$key" = Git-64-bit.exe ]; then
            at "$tag"
            (cd "$scratch/work" && bash "$scratch/recompute") < /dev/null
            rest limen-install.ps1 > "$scratch/before"
            rest "$scratch/work/limen-install.ps1" > "$scratch/after"
            if ! cmp -s "$scratch/before" "$scratch/after"; then
                echo "limen-install: at $tag the step moved more than the checksum lines" >&2
                exit 1
            fi
        fi
        want=$(printf '%s' "https://github.com/git-for-windows/git/releases/download/$tag/$asset" | sha256sum | cut -d' ' -f1)
        if ! grep -q "^    '$key' *= *'$want'$" "$scratch/work/limen-install.ps1"; then
            echo "limen-install: at $tag the line of $key does not hold the sha256 of $asset:" >&2
            grep -F "'$key'" "$scratch/work/limen-install.ps1" >&2 || true
            exit 1
        fi
    done <<'ROWS'
    v9.8.7.windows.1 Git-64-bit.exe Git-9.8.7-64-bit.exe
    v9.8.7.windows.1 Git-arm64.exe Git-9.8.7-arm64.exe
    v9.8.7.windows.1 PortableGit-64-bit.7z.exe PortableGit-9.8.7-64-bit.7z.exe
    v9.8.7.windows.1 PortableGit-arm64.7z.exe PortableGit-9.8.7-arm64.7z.exe
    v9.8.7.windows.3 Git-64-bit.exe Git-9.8.7.3-64-bit.exe
    v9.8.7.windows.3 Git-arm64.exe Git-9.8.7.3-arm64.exe
    v9.8.7.windows.3 PortableGit-64-bit.7z.exe PortableGit-9.8.7.3-64-bit.7z.exe
    v9.8.7.windows.3 PortableGit-arm64.7z.exe PortableGit-9.8.7.3-arm64.7z.exe
    ROWS
    # What must end the step, and so the job, before anything is committed:
    # an asset that does not download, a script that lost a checksum line, a
    # script with no tag.
    at v9.8.7.windows.1
    if (cd "$scratch/work" && REFUSED=PortableGit-9.8.7-arm64.7z.exe bash "$scratch/recompute") 2> /dev/null; then
        echo "limen-install: the step ended well with an asset that did not download" >&2
        exit 1
    fi
    at v9.8.7.windows.1
    grep -v -F "'Git-arm64.exe'" "$scratch/work/limen-install.ps1" > "$scratch/short" && cat "$scratch/short" > "$scratch/work/limen-install.ps1"
    if (cd "$scratch/work" && bash "$scratch/recompute") 2> "$scratch/said"; then
        echo "limen-install: the step ended well on a script with no checksum line for Git-arm64.exe" >&2
        exit 1
    fi
    grep -qF 'no checksum line for Git-arm64.exe' "$scratch/said" || { echo "limen-install: the step does not name the checksum line it did not find: $(cat "$scratch/said")" >&2; exit 1; }
    at v9.8.7.windows.1
    # shellcheck disable=SC2016 # the script's own line, looked for as it is written
    grep -v '^\$GitTag = ' "$scratch/work/limen-install.ps1" > "$scratch/short" && cat "$scratch/short" > "$scratch/work/limen-install.ps1"
    if (cd "$scratch/work" && bash "$scratch/recompute") 2> /dev/null; then
        echo "limen-install: the step ended well on a script with no tag" >&2
        exit 1
    fi
    # The commit: a repository holding the two scripts, and a curl that keeps
    # the request's body and answers as the API does for a commit made.
    {
        # shellcheck disable=SC2016 # the stand-in's own variables
        printf '%s\n' 'set -eo pipefail' \
            'curl() { while [ $# -gt 0 ]; do case "$1" in -d) printf "%s" "$2" > "$SENT"; shift ;; esac; shift; done; printf "%s" "{\"data\":{\"createCommitOnBranch\":{\"commit\":{\"oid\":\"0123abc\"}}}}"; }' \
            'base64() { [ -z "${UNENCODED:-}" ] || return 1; command base64 "$@"; }'
        step 'Commit the update through the API, if any'
    } > "$scratch/commit"
    grep -qF 'createCommitOnBranch' "$scratch/commit" || { echo "limen-install: the step that commits was not found in the workflow" >&2; exit 1; }
    repo="$scratch/repo"
    mkdir -p "$repo/toolset"
    cp limen-install limen-install.ps1 "$repo/"
    cp toolset/hermetic.lock "$repo/toolset/"
    git -C "$repo" init -q
    git -C "$repo" add limen-install limen-install.ps1 toolset/hermetic.lock
    git -C "$repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m scripts
    head=$(git -C "$repo" rev-parse HEAD)
    # committed <file…>: what the step sends once those files have changed:
    # the paths it commits, in one line, or `none` when it sends nothing.
    committed() {
        git -C "$repo" checkout -q -- limen-install limen-install.ps1 toolset/hermetic.lock
        for file in "$@"; do echo '# moved' >> "$repo/$file"; done
        rm -f "$scratch/sent" "$scratch/output"
        (cd "$repo" && SENT="$scratch/sent" BRANCH=renovate/some-branch TOKEN=none GITHUB_REPOSITORY=farcloser/limen-install \
            GITHUB_OUTPUT="$scratch/output" bash "$scratch/commit") > /dev/null
        if [ ! -e "$scratch/sent" ]; then
            echo none
            return
        fi
        jq -r '[.variables.input.fileChanges.additions[].path] | join(" ")' "$scratch/sent"
    }
    [ "$(committed)" = none ] || { echo "limen-install: the step committed with nothing changed: $(committed)" >&2; exit 1; }
    [ ! -s "$scratch/output" ] || { echo "limen-install: the step reports a commit it did not make: $(cat "$scratch/output")" >&2; exit 1; }
    [ "$(committed limen-install)" = limen-install ] || { echo "limen-install: with limen-install changed, the step committed: $(committed limen-install)" >&2; exit 1; }
    [ "$(committed limen-install.ps1)" = limen-install.ps1 ] || { echo "limen-install: with limen-install.ps1 changed, the step committed: $(committed limen-install.ps1)" >&2; exit 1; }
    [ "$(committed toolset/hermetic.lock)" = toolset/hermetic.lock ] || { echo "limen-install: with the toolset's lock changed, the step committed: $(committed toolset/hermetic.lock)" >&2; exit 1; }
    [ "$(committed limen-install limen-install.ps1)" = 'limen-install limen-install.ps1' ] || { echo "limen-install: with both scripts changed, the step committed: $(committed limen-install limen-install.ps1)" >&2; exit 1; }
    # The last request, whole: the files as they are in the tree, on the
    # branch and over the head the step was given, and the commit reported.
    for file in limen-install limen-install.ps1; do
        jq -r --arg path "$file" '.variables.input.fileChanges.additions[] | select(.path == $path) | .contents' "$scratch/sent" | base64 -d | cmp -s - "$repo/$file" \
            || { echo "limen-install: the commit does not carry $file as it is in the tree" >&2; exit 1; }
    done
    sent=$(jq -r '.variables.input | "\(.branch.repositoryNameWithOwner) \(.branch.branchName) \(.expectedHeadOid)"' "$scratch/sent")
    [ "$sent" = "farcloser/limen-install renovate/some-branch $head" ] || { echo "limen-install: the commit was sent to: $sent" >&2; exit 1; }
    grep -qxF 'oid=0123abc' "$scratch/output" || { echo "limen-install: the step did not report the commit it made" >&2; exit 1; }
    # A file that cannot be encoded ends the step: nothing is sent, where a
    # commit would otherwise carry the file empty.
    rm -f "$scratch/sent"
    if (cd "$repo" && UNENCODED=1 SENT="$scratch/sent" BRANCH=renovate/some-branch TOKEN=none GITHUB_REPOSITORY=farcloser/limen-install \
        GITHUB_OUTPUT="$scratch/output" bash "$scratch/commit") > /dev/null 2>&1 || [ -e "$scratch/sent" ]; then
        echo "limen-install: the step went on to commit a file it could not encode" >&2
        exit 1
    fi
    echo "limen-install: the checksum workflow's steps, ok"

[windows]
checksum-steps:
    @echo "limen-install: the checksum workflow's steps are run on unix, where the workflow runs"

# The installer end to end, in a throwaway HOME with the system's tools and
# nothing of this machine's: hermetic and its launcher installed into the
# script's own directory under that HOME, the machine's manifest and its lock
# copied into hermetic's root, the toolset installed and linked, the rc
# appended, and on macOS the nightly agent's runner and plist written and
# valid. Run from that HOME, as a user would, so no project is in reach. On a
# developer machine
# LIMEN_INSTALL_NO_LAUNCHD keeps both services out of the machine's launchd
# domain, where the nightly job would collide with the real one's label and
# the ssh-agent step would replace the real agent with a throwaway package;
# on a GitHub runner, thrown away after the job, the knob is off and both
# services are loaded, checked and booted out: the real path, tested. TMPDIR
# and the proxy variables pass through: the machine's, not the test's. The
# token reaches hermetic as HERMETIC_GITHUB_TOKEN, the one it reads.
[unix]
smoke:
    #!/usr/bin/env bash
    set -euo pipefail
    home=$(mktemp -d "${TMPDIR:-/tmp}/limen-install-smoke.XXXXXX")
    # hermetic's store is read-only, to its owner too: a root is removed once
    # it is made writable again.
    gone() { chmod -R u+w "$1" && rm -rf "$1"; }
    trap 'gone "$home"' EXIT
    script="$PWD/limen-install"
    toolset="$PWD/toolset"
    # hermetic's root under that HOME: where it keeps the manifest, and where
    # it links the names.
    if [ "$(uname -s)" = Darwin ]; then
        config="$home/Library/Application Support/hermetic"
        data="$config"
    else
        config="$home/.config/hermetic"
        data="$home/.local/share/hermetic"
    fi
    own="$home/.local/share/limen-install"
    # machine <command…>: the command from the throwaway HOME, with nothing of
    # this machine's but its network.
    machine() {
        (cd "$home" && env -i HOME="$home" USER="${USER:-}" SHELL=/bin/bash PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" \
            HERMETIC_GITHUB_TOKEN="${HERMETIC_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}" \
            HTTP_PROXY="${HTTP_PROXY:-}" HTTPS_PROXY="${HTTPS_PROXY:-}" NO_PROXY="${NO_PROXY:-}" \
            http_proxy="${http_proxy:-}" https_proxy="${https_proxy:-}" no_proxy="${no_proxy:-}" \
            "$@")
    }
    installer() {
        machine env LIMEN_INSTALL_NO_LAUNCHD="$([ -n "${GITHUB_ACTIONS:-}" ] && echo 0 || echo 1)" bash "$script" "$@"
    }
    # typed <command…>: the command as a new shell of that HOME types it, with
    # the PATH the rc gives it and no other way to the toolset.
    typed() {
        # shellcheck disable=SC2016 # the new shell's own variables
        machine bash -c '. "$HOME/.bashrc"; "$@"' typed "$@"
    }
    says() { # says <exit> <text>: --status ends that way and says that
        code=0
        installer --status > "$home/status" 2>&1 || code=$?
        if [ "$code" != "$1" ] || ! grep -qF -- "$2" "$home/status"; then
            echo "limen-install: --status ended $code, want $1 and \`$2\`:" >&2
            cat "$home/status" >&2
            exit 1
        fi
    }
    # --status on a machine the script never ran on: said, and nothing made.
    says 1 'no hermetic on this machine'
    if [ -e "$config" ] || [ -e "$data" ] || [ -e "$own" ]; then
        echo "limen-install: --status made a directory under $home" >&2
        exit 1
    fi
    # A machine another run holds: the script stops before it writes
    # anything, and names the process and the lock.
    sleep 60 &
    holder=$!
    mkdir -p "$own/lock" && echo "$holder" > "$own/lock/pid"
    if installer > "$home/refused" 2>&1; then
        echo "limen-install: a run went ahead on a machine another process holds" >&2
        exit 1
    fi
    if ! grep -qF "process $holder" "$home/refused" || ! grep -qF "$own/lock" "$home/refused"; then
        echo "limen-install: the refusal does not name the holder and its lock:" >&2
        cat "$home/refused" >&2
        exit 1
    fi
    if [ "$(ls -A "$own")" != lock ] || [ "$(cat "$own/lock/pid")" != "$holder" ] || [ -e "$config" ] || [ -e "$data" ]; then
        echo "limen-install: a refused run wrote under $home, or took the holder's lock:" >&2
        ls -A "$own" >&2
        exit 1
    fi
    kill "$holder" && wait "$holder" 2> /dev/null || true
    rm -rf "$own/lock" "$home/refused"
    installer
    # The two programs, in the script's own directory and not in the root's
    # bin, which is hermetic's to remake.
    for program in hermetic hermetic-launch; do
        test -x "$own/bin/$program"
        [ ! -e "$data/bin/$program" ] || { echo "limen-install: $program was put in the root's bin" >&2; exit 1; }
    done
    # The manifest and its lock, as the repository carries them, each renamed
    # into place: nothing staged is left.
    for f in hermetic.toml hermetic.lock; do
        cmp -s "$toolset/$f" "$config/$f" || { echo "limen-install: $config/$f is not toolset/$f" >&2; exit 1; }
    done
    if [ -n "$(find "$config" -maxdepth 1 -name '.hermetic.*')" ]; then
        echo "limen-install: a staged file was left in $config" >&2
        exit 1
    fi
    # The run held the lock and gave it back.
    if [ -e "$own/lock" ]; then
        echo "limen-install: the lock outlives the run" >&2
        exit 1
    fi
    # --status on the root the install just made: it holds this script's
    # manifest, a moved file is named, and the report writes nothing.
    before=$(find "$config" "$own" -maxdepth 1 | sort)
    says 0 "toolset: the root holds this script's"
    for f in hermetic.toml hermetic.lock; do
        cp "$config/$f" "$home/kept"
        echo '# moved' >> "$config/$f"
        says 1 "$config/$f is not the one beside this script"
        cp "$home/kept" "$config/$f"
    done
    code=0
    installer --bogus > "$home/status" 2>&1 || code=$?
    [ "$code" = 2 ] || { echo "limen-install: an unknown argument ended $code, want 2" >&2; exit 1; }
    [ "$(find "$config" "$own" -maxdepth 1 | sort)" = "$before" ] || { echo "limen-install: --status or a refused argument changed the root" >&2; exit 1; }
    if [ "$(uname -s)" = Darwin ]; then
        # How the nightly job's last run ended, as its runner writes it.
        ended="$home/.local/share/limen-install/last-run"
        says 0 'last nightly run: none recorded yet'
        echo "$(date +%s) 2026-01-01T00:00:00Z v9.9.9 0" > "$ended"
        says 0 'last nightly run: 2026-01-01T00:00:00Z, v9.9.9, ended well'
        echo "$(date +%s) 2026-01-01T00:00:00Z v9.9.9 142" > "$ended"
        says 1 "failed (exit 142) — see $home/Library/Logs/limen-install.log"
        # Two days is the limit, to the minute on either side of it.
        echo "$(($(date +%s) - 2 * 86400 + 600)) 2026-01-01T00:00:00Z v9.9.9 0" > "$ended"
        says 0 'last nightly run: 2026-01-01T00:00:00Z, v9.9.9, ended well'
        echo "$(($(date +%s) - 2 * 86400 - 60)) 2026-01-01T00:00:00Z v9.9.9 0" > "$ended"
        says 1 'last nightly run: 2 days ago'
        echo 'not a record' > "$ended"
        says 1 'does not read as a run'
        rm "$ended"
        # No record, and a runner that has been there three days: the job
        # never got as far as writing one.
        python3 -I -c 'import os, sys, time; then = time.time() - 3 * 86400; os.utime(sys.argv[1], (then, then))' "$home/.local/share/limen-install/nightly"
        says 1 'none recorded, and the job was installed 2 days ago or more'
        touch "$home/.local/share/limen-install/nightly"
        # A night whose latest release cannot be fetched: the runner's own
        # lines from its first to the one that reads the release, with a curl
        # that does not answer. The run ends as curl did, and says so.
        {
            printf '%s\n' 'curl() { return 22; }'
            # shellcheck disable=SC2016 # the runner's own line, as it is written
            sed -n '1,/^tag=\${url##\*\/}$/p' "$home/.local/share/limen-install/nightly"
        } > "$home/unfetched"
        # shellcheck disable=SC2016 # the runner's own line, looked for as it is written
        grep -qxF 'tag=${url##*/}' "$home/unfetched" || { echo "limen-install: the line that reads the release was not found in the nightly runner" >&2; exit 1; }
        code=0
        sh "$home/unfetched" > /dev/null 2>&1 || code=$?
        if [ "$code" != 22 ] || [ "$(cut -d' ' -f3,4 "$ended" 2> /dev/null || true)" != '- 22' ]; then
            echo "limen-install: a release that cannot be fetched: the runner ended $code and recorded \`$(cat "$ended" 2> /dev/null || true)\`, want 22 and \`- 22\`" >&2
            exit 1
        fi
        says 1 'failed (exit 22)'
        rm "$ended"
    else
        says 0 'nightly job: none on this platform'
    fi
    # The rc line, once, and what a new shell gets from it: hermetic and the
    # toolset's names, from a directory with no project, where the machine's
    # manifest answers. hermetic's own check of a root ends well there: the
    # launcher, the links, the directory of names on PATH.
    [ "$(grep -c '^# hermetic$' "$home/.bashrc")" = 1 ] || { echo "limen-install: the rc holds the hermetic line $(grep -c '^# hermetic$' "$home/.bashrc") times after a status and a run" >&2; exit 1; }
    [ "$(typed hermetic version)" = "$(sed -n 's/^readonly HERMETIC_VERSION="\(.*\)"$/\1/p' limen-install)" ] || { echo "limen-install: a new shell's hermetic says $(typed hermetic version)" >&2; exit 1; }
    typed hermetic doctor > "$home/doctor" 2>&1 || { echo "limen-install: hermetic doctor does not end well in a new shell:" >&2; cat "$home/doctor" >&2; exit 1; }
    typed limen version
    typed gh --version > /dev/null
    typed gh-stack --version > /dev/null
    # A second run changes nothing a first one made: the rc line is not
    # written again, and the toolset is found installed.
    installer > "$home/again" 2>&1 || { echo "limen-install: a second run did not end well:" >&2; cat "$home/again" >&2; exit 1; }
    [ "$(grep -c '^# hermetic$' "$home/.bashrc")" = 1 ] || { echo "limen-install: a second run wrote the rc line again" >&2; exit 1; }
    # The sessions' root, a root of its own that the script is told of: it
    # gets the manifest, the toolset and its links at the run that moves the
    # machine's, and a name typed under it through the machine's link is
    # answered from it. One that is gone is said, and ends no run.
    sessions="$home/the sessions/hermetic"
    mkdir -p "$sessions"
    printf '%s\n' "$sessions" > "$own/sessions-root"
    installer > "$home/again" 2>&1 || { echo "limen-install: a run with a sessions' root did not end well:" >&2; cat "$home/again" >&2; exit 1; }
    for f in hermetic.toml hermetic.lock; do
        cmp -s "$toolset/$f" "$sessions/$f" || { echo "limen-install: the sessions' root does not hold toolset/$f" >&2; exit 1; }
    done
    [ "$(typed env HERMETIC_HOME="$sessions" hermetic which --global limen)" != "$(typed hermetic which --global limen)" ] || { echo "limen-install: the sessions' root runs limen from the machine's store" >&2; exit 1; }
    typed env HERMETIC_HOME="$sessions" limen version > /dev/null
    gone "$home/the sessions"
    installer > "$home/again" 2>&1 || { echo "limen-install: a run whose sessions' root is gone did not end well:" >&2; cat "$home/again" >&2; exit 1; }
    grep -qF "$sessions is gone" "$home/again" || { echo "limen-install: a sessions' root that is gone is not said:" >&2; cat "$home/again" >&2; exit 1; }
    rm "$own/sessions-root"
    if [ "$(uname -s)" = Darwin ]; then
        # The macOS toolset resolved by name: the files the launchd steps run.
        for tool in ssh-agent-install sshd-install taciturn; do
            test -x "$(typed hermetic which --global "$tool")"
        done
        test -x "$home/.local/share/limen-install/nightly"
        plutil -lint "$home/Library/LaunchAgents/world.farcloser.limen-install.plist"
        sh -n "$home/.local/share/limen-install/nightly"
        # The runner's own judgement of a release, lifted from the runner the
        # install wrote: later or equal runs, older and anything else does not.
        judge="$home/judge"
        {
            sed -n '/^older() {$/,/^}$/p; /^release() {$/,/^}$/p; /^accept() {$/,/^}$/p' "$home/.local/share/limen-install/nightly"
            # shellcheck disable=SC2016 # the lifted script's own arguments
            printf '%s\n' 'accept "$1" "$2"'
        } > "$judge"
        grep -q '^accept() {$' "$judge" || { echo "limen-install: the nightly runner has no accept function" >&2; exit 1; }
        printf 'v0.9.0\n' > "$home/last"
        for tag in v0.9.0 v0.10.0 v1.0.0; do
            sh "$judge" "$tag" "$home/last" || { echo "limen-install: the nightly runner refused $tag after v0.9.0" >&2; exit 1; }
        done
        sh "$judge" v0.10.0 "$home/absent" || { echo "limen-install: the nightly runner refused a first release" >&2; exit 1; }
        for tag in v0.8.9 v0.2.10 latest v1.2 'v1.2.3;x' ''; do
            if sh "$judge" "$tag" "$home/last" 2> /dev/null; then
                echo "limen-install: the nightly runner accepted \"$tag\" after v0.9.0" >&2
                exit 1
            fi
        done
        # What the runner does with that judgement, on its own lines from the
        # judgement to its end: a refused release ends the run before the
        # installer, and only a run that ended well is recorded. A function
        # shadows a command whatever PATH the runner sets, so curl, perl and
        # bash are stand-ins here: the fetch records its URL, the installer
        # that it ran and ends as told. The runner's `set -eu` is its own
        # line too: it is what ends the run when the installer fails.
        runs="$home/runs"
        {
            sed -n '/^set -eu$/p' "$home/.local/share/limen-install/nightly"
            # shellcheck disable=SC2016 # the lifted script's own variables
            printf '%s\n' 'tag="$1"; last="$2"; seen="$3"; ends="$4"; ended="$seen.ended"; t=' \
                'curl() { for arg in "$@"; do url="$arg"; done; printf "%s\n" "$url" >> "$seen.url"; }' \
                'perl() { : > "$seen.ran"; return "$ends"; }' \
                'bash() { : > "$seen.ran"; return "$ends"; }'
            sed -n "/^trap 'code=/p" "$home/.local/share/limen-install/nightly"
            sed -n '/^older() {$/,/^}$/p; /^release() {$/,/^}$/p; /^accept() {$/,/^}$/p' "$home/.local/share/limen-install/nightly"
            sed -n '/^accept "\$tag" "\$last" || exit 1$/,$p' "$home/.local/share/limen-install/nightly"
        } > "$runs"
        # shellcheck disable=SC2016 # the runner's own lines, looked for as they are written
        for line in 'set -eu' 'accept "$tag" "$last" || exit 1' 'mv -f "$last.new" "$last"' 'mv -f "$ended.new" "$ended"'"'"' EXIT'; do
            grep -qF -- "$line" "$runs" || { echo "limen-install: \`$line\` not found in the nightly runner" >&2; exit 1; }
        done
        # ran <tag> <the installer's exit>: the runner's exit, whether the
        # installer ran, the record of the last release afterwards, from a
        # record of v0.9.0, and what the runner wrote of its own end (the
        # release and the exit code).
        ran() {
            printf 'v0.9.0\n' > "$home/last"
            rm -f "$home/seen.ran" "$home/seen.url" "$home/seen.ended"
            code=0
            sh "$runs" "$1" "$home/last" "$home/seen" "$2" > /dev/null 2>&1 || code=$?
            printf '%s %s %s, ended: %s\n' "$code" "$([ -e "$home/seen.ran" ] && echo ran || echo 'not run')" "$(cat "$home/last")" "$(cut -d' ' -f3,4 "$home/seen.ended" 2> /dev/null || true)"
        }
        [ "$(ran v0.8.9 0)" = '1 not run v0.9.0, ended: v0.8.9 1' ] || { echo "limen-install: an older release, in the runner: $(ran v0.8.9 0)" >&2; exit 1; }
        [ "$(ran v0.10.0 0)" = '0 ran v0.10.0, ended: v0.10.0 0' ] || { echo "limen-install: a later release, in the runner: $(ran v0.10.0 0)" >&2; exit 1; }
        grep -Eq '^[0-9]+ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z v0\.10\.0 0$' "$home/seen.ended" || { echo "limen-install: the runner's record of its end reads: $(cat "$home/seen.ended")" >&2; exit 1; }
        fetched=$(sed 's#^https://raw.githubusercontent.com/farcloser/limen-install/refs/tags/v0.10.0/##' "$home/seen.url" | tr '\n' ' ')
        [ "$fetched" = 'limen-install toolset/hermetic.toml toolset/hermetic.lock ' ] || { echo "limen-install: the runner fetched $(cat "$home/seen.url")" >&2; exit 1; }
        [ "$(ran v0.10.0 1)" = '1 ran v0.9.0, ended: v0.10.0 1' ] || { echo "limen-install: a later release whose installer failed, in the runner: $(ran v0.10.0 1)" >&2; exit 1; }
        if [ -n "${GITHUB_ACTIONS:-}" ]; then
            domain="gui/$(id -u)"
            for label in world.farcloser.limen-install org.packcloser.ssh_agent; do
                launchctl print "$domain/$label" > /dev/null
                launchctl bootout "$domain/$label"
            done
            for label in org.packcloser.sshd org.forkcloser.taciturn; do
                if launchctl print "$domain/$label" > /dev/null 2>&1; then
                    echo "limen-install: $label was not loaded and the run loaded it" >&2
                    exit 1
                fi
            done
            echo "limen-install: both services loaded on the runner and booted out; the server and taciturn left alone"
        fi
    fi
    echo "limen-install: end to end in a throwaway HOME, ok"

# On Windows the one entry point is limen-install.ps1, run as its header says:
# it finds Git for Windows, or installs it, and hands off to ./limen-install
# under git-bash. A runner's Git is not the script's, so the script keeps its
# own under LOCALAPPDATA: the portable archive downloaded, verified and
# extracted for real, used again as it is by the next run, and replaced by a
# run that finds it older than the pin (a stand-in for git.exe that says so),
# the runner's Git untouched throughout. The installer of a machine with no
# Git, or with the script's own machine-wide one, is not run here: a runner
# has a Git, and `git-plan` fetches and verifies that installer without
# running it. End to end with a throwaway HOME and LOCALAPPDATA, where
# git-bash and hermetic take their defaults from (APPDATA too, where hermetic
# keeps the manifest), and nothing of the job's
# toolset: its hermetic and limen variables are dropped and PATH is
# Windows' own, since a login git-bash appends the PATH it is started with to
# its own. LOCALAPPDATA goes in with backslashes, as Windows sets it, and
# SHELL not at all, as in a PowerShell window: git-bash sets it itself.
[windows]
smoke:
    #!/usr/bin/env bash
    set -euo pipefail
    # As git-bash names it: on a runner mktemp answers C:/…, and a drive's
    # colon ends an entry of PATH.
    home=$(cygpath -u "$(mktemp -d "${TMPDIR:-/tmp}/limen-install-smoke.XXXXXX")")
    trap 'rm -rf "$home"' EXIT
    mkdir -p "$home/AppData/Local" "$home/AppData/Roaming"
    root="$home/AppData/Local/hermetic"
    config="$home/AppData/Roaming/hermetic"
    programs="$home/AppData/Local/limen-install/bin"
    system=$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")
    token="${HERMETIC_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}"
    dropped=(SHELL)
    while IFS= read -r name; do
        dropped+=("$name")
    done < <(compgen -e | grep -E '^(HERMETIC|LIMEN)_' || true)
    home_windows=$(cygpath -m "$home")
    local_windows=$(cygpath -w "$home/AppData/Local")
    roaming_windows=$(cygpath -w "$home/AppData/Roaming")
    # machine <path> <command…>: the command from the throwaway HOME, as a
    # user of that machine would run it, with that PATH.
    machine() {
        local path="$1"
        shift
        (
            cd "$home"
            unset "${dropped[@]}"
            HOME="$home_windows" LOCALAPPDATA="$local_windows" APPDATA="$roaming_windows" HERMETIC_GITHUB_TOKEN="$token" PATH="$path" "$@"
        )
    }
    tag=$(sed -n "s/^\$GitTag = '\(.*\)'$/\1/p" limen-install.ps1)
    [ -n "$tag" ] || { echo "limen-install.ps1: no \$GitTag line" >&2; exit 1; }
    own="$home/AppData/Local/limen-install/Git"
    theirs="$(cygpath -u "${PROGRAMFILES:-C:\\Program Files}")/Git"
    theirs_says=$("$theirs/cmd/git.exe" --version)
    powershell=("$system/System32:$system:$system/System32/WindowsPowerShell/v1.0" powershell.exe -NoProfile -ExecutionPolicy Bypass -File)
    # run: the script, its output kept. said <text>: the last run said that.
    run() { machine "${powershell[@]}" "$(cygpath -w "$PWD/limen-install.ps1")" 2>&1 | tee "$home/ran"; }
    said() { grep -qF -- "$1" "$home/ran"; }
    # pinned: the script's own Git is there, at the pin, with nothing of an
    # install left beside it, and the runner's Git is as it was.
    pinned() {
        if [ "$("$own/cmd/git.exe" --version)" != "git version ${tag#v}" ]; then
            echo "limen-install.ps1: the script's own Git says \`$("$own/cmd/git.exe" --version)\`, want ${tag#v}" >&2
            exit 1
        fi
        if [ -e "$own.next" ] || [ -e "$own.last" ]; then
            echo "limen-install.ps1: an install left its stage or the Git it replaced beside $own" >&2
            exit 1
        fi
        if [ -e "$theirs/.limen-install" ] || [ "$("$theirs/cmd/git.exe" --version)" != "$theirs_says" ]; then
            echo "limen-install.ps1: the runner's Git was marked or moved: $("$theirs/cmd/git.exe" --version), was $theirs_says" >&2
            exit 1
        fi
    }
    run
    for line in "is not this script's: left as it is" 'checksum verified: PortableGit-' 'authenticode verified: ' \
        "handing off to ./limen-install under git-bash ($local_windows\\limen-install\\Git\\bin\\bash.exe)"; do
        said "$line" || { echo "limen-install.ps1: a first run on a machine with someone else's Git does not say \`$line\`" >&2; exit 1; }
    done
    pinned
    for f in hermetic.toml hermetic.lock; do
        cmp -s "toolset/$f" "$config/$f" || { echo "limen-install: $config/$f is not toolset/$f" >&2; exit 1; }
    done
    test -x "$programs/hermetic.exe"
    test -x "$programs/hermetic-launch.exe"
    if [ -e "${programs%/bin}/lock" ]; then
        echo "limen-install: the lock outlives the run" >&2
        exit 1
    fi
    grep -qF '/hermetic}")/bin' "$home/.bashrc"
    # limen and gh through their links, from a directory with no project, and
    # the PATH entries as the next git-bash finds them: a login shell, which
    # reads the rc the run appended to, with no other way to the root's bin,
    # where it starts and once it has moved to the checkout, which on a
    # runner is on another drive than the home.
    # Each is tried whatever the one before it did: a red leg says them all.
    echo "limen-install.ps1: the root's bin, $root/bin, holds: $(cd "$root/bin" && echo *)"
    bad=0
    machine "$root/bin:/usr/bin:/bin" limen version || { echo "limen-install: limen does not run through its link in the root's bin" >&2; bad=1; }
    machine "$root/bin:/usr/bin:/bin" gh --version > /dev/null || { echo "limen-install: gh does not run through its link in the root's bin" >&2; bad=1; }
    machine "$root/bin:/usr/bin:/bin" gh-stack --version > /dev/null || { echo "limen-install: gh-stack does not run through its link in the root's bin" >&2; bad=1; }
    machine "/usr/bin:/bin" bash -l -c 'limen version' || { echo "limen-install: limen is not on the PATH of a new git-bash after the run" >&2; bad=1; }
    # shellcheck disable=SC2016 # the new shell's own argument
    machine "/usr/bin:/bin" bash -l -c 'cd "$1" && command -v limen' new-shell "$PWD" || { echo "limen-install: limen is not on the PATH of a new git-bash once it is in $PWD" >&2; bad=1; }
    [ "$bad" = 0 ]
    # The two directories of PATH as the script reads them, on its own lines
    # from the first to the one that fixes them: Windows' name for each goes
    # in, on any drive, and git-bash's comes out, for the default root and
    # for a named one.
    # shellcheck disable=SC2016 # the lifted script's own variables
    { sed -n '1,/^readonly LINKS OWN$/p' limen-install; printf '%s\n' 'printf "%s|%s\n" "$LINKS" "$OWN"'; } > "$home/names"
    grep -qx 'readonly LINKS OWN' "$home/names" || { echo "limen-install: the line that fixes the directories of PATH was not found" >&2; exit 1; }
    # Under the machine's PATH: a link of this repository's own tools, which
    # `dirname` is here, takes the root named below for its own.
    named=$(machine "/usr/bin:/bin" env LOCALAPPDATA='D:\some\place' bash "$home/names")
    [ "$named" = '/d/some/place/hermetic/bin|/d/some/place/limen-install' ] || { echo "limen-install: the default directories, with LOCALAPPDATA on D:, read: $named" >&2; exit 1; }
    named=$(machine "/usr/bin:/bin" env HERMETIC_HOME='D:\some\root' LOCALAPPDATA='D:\some\place' bash "$home/names")
    [ "$named" = '/d/some/root/bin|/d/some/place/limen-install' ] || { echo "limen-install: with a root named on D:, the directories read: $named" >&2; exit 1; }
    # --status on the root the install just made.
    machine "/usr/bin:/bin" bash "$PWD/limen-install" --status > "$home/status" 2>&1 || { echo "limen-install: --status did not end well on the root the install made:" >&2; cat "$home/status" >&2; exit 1; }
    for line in "toolset: the root holds this script's" 'nightly job: none on this platform'; do
        grep -qF -- "$line" "$home/status" || { echo "limen-install: --status does not say \`$line\`:" >&2; cat "$home/status" >&2; exit 1; }
    done
    # The next run finds its own Git at the pin and fetches nothing.
    run
    if ! said "git-bash present, this script's own" || said 'downloading'; then
        echo "limen-install.ps1: a second run did not use its own Git as it was" >&2
        exit 1
    fi
    pinned
    # Its own Git older than the pin: replaced, over a stage a killed run
    # left. The stand-in is a program that prints an old version, built by
    # PowerShell in the place of git.exe.
    cat > "$home/older.ps1" <<'PS'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $args[0] -TypeDefinition 'public static class Older { public static void Main() { System.Console.WriteLine("git version 2.0.0.windows.1"); } }'
    PS
    rm "$own/cmd/git.exe"
    machine "${powershell[@]}" "$(cygpath -w "$home/older.ps1")" "$(cygpath -w "$own/cmd/git.exe")"
    [ "$("$own/cmd/git.exe" --version)" = 'git version 2.0.0.windows.1' ] || { echo "limen-install.ps1: the stand-in for an older Git is not in place" >&2; exit 1; }
    mkdir "$own.next" && echo left > "$own.next/left"
    run
    said 'downloading PortableGit-' || { echo "limen-install.ps1: a run that found its own Git older than the pin fetched nothing" >&2; exit 1; }
    pinned
    echo "limen-install.ps1: end to end in a throwaway HOME, ok"

# limen-install.ps1's own judgement, lifted from the script: every line of it
# up to the one where a run starts acting, then rows. Which Git a run installs
# or uses, from what the machine holds; how a version is read; and the
# installer for this machine fetched and verified as a run would, then left
# unrun, since no runner is a machine without Git. Under the PowerShell the
# script's header names.
[windows]
git-plan:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/git-plan.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    # shellcheck disable=SC2016 # the script's own line, looked for as it is written
    grep -q '^\$plan = Select-Git ' limen-install.ps1 || { echo "limen-install.ps1: the line where a run starts acting was not found" >&2; exit 1; }
    {
        sed '/^\$plan = Select-Git /,$d' limen-install.ps1
        cat <<'PS'
    $Bad = 0
    function Row($what, $got, $want) {
        if ("$got" -ne "$want") {
            Write-Host "XX ${what}: got '$got', want '$want'"
            $script:Bad = 1
        }
    }
    $at = [version]'2.55.0.2'
    $below = [version]'2.54.9.9'
    $above = [version]'2.56.0.1'
    Row 'no Git on the machine' (Select-Git $false $false $null $null $at) 'install-system'
    Row 'no Git on the machine, a mark left behind and a Git of the script''s own' (Select-Git $false $true $null $at $at) 'install-system'
    Row 'the script''s, older than the pin' (Select-Git $true $true $below $null $at) 'install-system'
    Row 'the script''s, and it does not say its version' (Select-Git $true $true $null $null $at) 'install-system'
    Row 'the script''s, at the pin' (Select-Git $true $true $at $null $at) 'use-system'
    Row 'the script''s, newer than the pin' (Select-Git $true $true $above $null $at) 'use-system'
    Row 'someone else''s and older, none of the script''s own' (Select-Git $true $false $below $null $at) 'install-own'
    Row 'someone else''s and newer, none of the script''s own' (Select-Git $true $false $above $null $at) 'install-own'
    Row 'someone else''s, the script''s own older than the pin' (Select-Git $true $false $above $below $at) 'install-own'
    Row 'someone else''s, the script''s own at the pin' (Select-Git $true $false $below $at $at) 'use-own'
    Row 'someone else''s, the script''s own newer than the pin' (Select-Git $true $false $below $above $at) 'use-own'
    Row 'a tag' (ConvertTo-GitVersion 'v2.55.0.windows.2') '2.55.0.2'
    Row 'what git --version prints' (ConvertTo-GitVersion 'git version 2.56.1.windows.1') '2.56.1.1'
    Row 'a release candidate' (ConvertTo-GitVersion 'v2.56.0-rc1.windows.1') ''
    Row 'a Git that is not Git for Windows' (ConvertTo-GitVersion 'git version 2.47.1') ''
    Row 'nothing' (ConvertTo-GitVersion $null) ''
    Row 'numbers, not text' ((ConvertTo-GitVersion 'v2.9.0.windows.1') -lt (ConvertTo-GitVersion 'v2.10.0.windows.1')) 'True'
    Row 'a rebuild is newer than the build' ((ConvertTo-GitVersion 'v2.55.0.windows.1') -lt (ConvertTo-GitVersion 'v2.55.0.windows.2')) 'True'
    Row 'a runner is elevated, and the script sees it' (Test-Elevated) 'True'
    $file = Get-GitAsset 'Git'
    Row 'the installer, fetched and verified' (Test-Path $file) 'True'
    Remove-Item -Force $file
    exit $Bad
    PS
    } > "$scratch/rows.ps1"
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$scratch/rows.ps1")"
    # A PowerShell that is not elevated: the machine-wide install stops before
    # it fetches anything, and says what to do. The script's own answer to
    # the question is replaced by a no, since a runner is elevated.
    {
        # shellcheck disable=SC2016 # the script's own line, looked for as it is written
        sed '/^\$plan = Select-Git /,$d' limen-install.ps1
        # shellcheck disable=SC2016 # PowerShell's own variables
        printf '%s\n' 'function Test-Elevated { return $false }' 'Install-SystemGit' 'exit 0'
    } > "$scratch/plain.ps1"
    code=0
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$scratch/plain.ps1")" > "$scratch/said" 2>&1 || code=$?
    if [ "$code" != 1 ] || ! grep -qF 'takes an elevated PowerShell' "$scratch/said" || grep -qF 'downloading' "$scratch/said"; then
        echo "limen-install.ps1: a machine-wide install from a PowerShell that is not elevated ended $code and said:" >&2
        cat "$scratch/said" >&2
        exit 1
    fi
    # A download that curl gives up on ends the run, and says so. A stand-in
    # for curl, built by PowerShell, keeps its arguments and ends as told (28
    # is curl's own code for a time limit reached): the limits must be among
    # them, since no test can make github.com stall, and no option may be one
    # the curl of an old Windows ends on, since no runner has that curl. A
    # Windows with no curl at all ends the run too, in the script's own words.
    cat > "$scratch/stand-in.ps1" <<'PS'
    Add-Type -OutputType ConsoleApplication -OutputAssembly $args[0] -TypeDefinition 'public static class StandIn { public static int Main(string[] arguments) { System.IO.File.WriteAllText(System.Environment.GetEnvironmentVariable("CURL_SEEN"), string.Join(" ", arguments)); return int.Parse(System.Environment.GetEnvironmentVariable("CURL_ENDS")); } }'
    PS
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$scratch/stand-in.ps1")" "$(cygpath -w "$scratch/curl.exe")"
    {
        # shellcheck disable=SC2016 # the script's own line, looked for as it is written
        sed '/^\$plan = Select-Git /,$d' limen-install.ps1
        # shellcheck disable=SC2016 # PowerShell's own variables
        printf '%s\n' '$Curl = $args[0]' "Get-GitAsset 'PortableGit'" 'exit 0'
    } > "$scratch/fetch.ps1"
    code=0
    CURL_SEEN="$(cygpath -w "$scratch/seen")" CURL_ENDS=28 powershell.exe -NoProfile -ExecutionPolicy Bypass \
        -File "$(cygpath -w "$scratch/fetch.ps1")" "$(cygpath -w "$scratch/curl.exe")" > "$scratch/said" 2>&1 || code=$?
    if [ "$code" != 1 ] || ! grep -qF 'download failed (curl exit code 28)' "$scratch/said"; then
        echo "limen-install.ps1: a download curl gave up on ended $code and said:" >&2
        cat "$scratch/said" >&2
        exit 1
    fi
    for word in '--proto =https' '--connect-timeout 20' '--max-time 900' '--retry 5' '--retry-max-time 900' 'https://github.com/git-for-windows/git/releases/download/v'; do
        grep -qF -- "$word" "$scratch/seen" || { echo "limen-install.ps1: curl was not given \`$word\`: $(cat "$scratch/seen")" >&2; exit 1; }
    done
    if grep -qF -- '--retry-all-errors' "$scratch/seen"; then
        echo "limen-install.ps1: curl was given --retry-all-errors, which the curl of an old Windows does not know: $(cat "$scratch/seen")" >&2
        exit 1
    fi
    code=0
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$scratch/fetch.ps1")" "$(cygpath -w "$scratch/no-curl.exe")" > "$scratch/said" 2>&1 || code=$?
    if [ "$code" != 1 ] || ! grep -qF 'this Windows has no curl.exe' "$scratch/said" || grep -qF 'downloading' "$scratch/said"; then
        echo "limen-install.ps1: a download on a Windows with no curl ended $code and said:" >&2
        cat "$scratch/said" >&2
        exit 1
    fi
    echo "limen-install.ps1: which Git a run takes, how a version reads, the installer verified, no machine-wide install without elevation, and a download that fails, ok"

[unix]
git-plan:
    @echo "limen-install.ps1: its own functions are run on Windows, under its PowerShell"

# limen-install's write of the machine's manifest into hermetic's root, which
# a typed name reads at any hour: `put`, `root_dir` and `install_tools`, lifted
# as merge-settings lifts its function, run on a throwaway root with a
# stand-in for hermetic that checks what the root holds each time it is
# called. Each file must arrive by a rename (a hard link to the old file keeps
# the old bytes), the toolset is installed from the files the root then holds,
# and a root hermetic refuses, or one whose names are linked elsewhere than
# the directory the script puts on PATH, is left as it was.
[unix]
pin-write:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/pin-write.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    root="$scratch/the root"
    harness="$scratch/harness"
    standin="$scratch/hermetic"
    files="hermetic.toml hermetic.lock"
    mkdir "$scratch/toolset"
    printf 'new manifest\n' > "$scratch/toolset/hermetic.toml"
    printf 'new lock\n' > "$scratch/toolset/hermetic.lock"
    # The stand-in: `root`, `install --global`, `setup`. Each call that
    # changes something checks the root as hermetic would find it then.
    # shellcheck disable=SC2016 # the stand-in's own variables, expanded when it runs
    printf '%s\n' '#!/bin/sh' 'set -eu' \
        'call="$*"' \
        'holds() { [ "$(cat "$ROOT/$1")" = "$2" ] || { echo "pin-write: at \`$call\` the root'"'"'s $1 is \`$(cat "$ROOT/$1")\`, want \`$2\`" >&2; exit 1; }; }' \
        'echo "$call" >> "$CALLS"' \
        'case "$call" in' \
        '  root)' \
        '    [ "${FAIL:-}" != root ] || { echo "error: the directory holds an earlier hermetic" >&2; exit 1; }' \
        '    printf "config\t%s\ndata\t%s\nstate\t%s\ncache\t%s\n" "$ROOT" "${DATA:-$ROOT}" "$ROOT" "$ROOT" ;;' \
        '  "install --global")' \
        '    holds hermetic.toml "new manifest"; holds hermetic.lock "new lock"' \
        '    [ "${FAIL:-}" != install ] || exit 10 ;;' \
        '  setup) ;;' \
        '  *) echo "pin-write: unexpected call \`$call\`" >&2; exit 1 ;;' \
        'esac' > "$standin"
    chmod 755 "$standin"
    {
        # shellcheck disable=SC2016 # the harness's own variables, expanded when it runs
        printf 'set -euo pipefail\nok() { :; }\nerr() { printf "%%s\\n" "$*" >&2; }\nis_windows() { false; }\nlimen() { echo limen; }\nTOOLSET=%q\nLINKS=%q\nhermetic_bin() { echo %q; }\n' "$scratch/toolset" "$root/bin" "$standin"
        sed -n '/^put() {/,/^}$/p' limen-install
        sed -n '/^root_dir() {/,/^}$/p' limen-install
        sed -n '/^install_tools() {$/,/^}$/p' limen-install
        printf 'install_tools\n'
    } > "$harness"
    for line in 'put() {' 'root_dir() {' 'install_tools() {'; do
        grep -qF -- "$line" "$harness" || { echo "pin-write: \`$line\` not found in limen-install" >&2; exit 1; }
    done
    # A root with yesterday's files, and a hard link to each.
    fresh() {
        rm -rf "$root" "$scratch/witness" "$scratch/calls"
        mkdir -p "$root" "$scratch/witness"
        printf 'old manifest\n' > "$root/hermetic.toml"
        printf 'old lock\n' > "$root/hermetic.lock"
        for f in $files; do ln "$root/$f" "$scratch/witness/$f"; done
    }
    # kept: the root is as `fresh` made it.
    kept() {
        for f in $files; do
            [ "$root/$f" -ef "$scratch/witness/$f" ] || { echo "pin-write: $f changed in a run that $1" >&2; exit 1; }
        done
    }
    fresh
    ROOT="$root" CALLS="$scratch/calls" bash "$harness"
    [ "$(grep -v -x root "$scratch/calls" | tr '\n' ',')" = 'install --global,setup,' ] || { echo "pin-write: hermetic was called as: $(tr '\n' ',' < "$scratch/calls")" >&2; exit 1; }
    echo "ordered: the manifest and its lock, then the install from them, then the links"
    for f in $files; do
        old="old ${f#hermetic.}"; old="${old/toml/manifest}"
        [ "$(cat "$scratch/witness/$f")" = "$old" ] || { echo "pin-write: $f was written over, not renamed in: its old link reads \`$(cat "$scratch/witness/$f")\`" >&2; exit 1; }
        [ ! "$root/$f" -ef "$scratch/witness/$f" ] || { echo "pin-write: $f was not replaced" >&2; exit 1; }
    done
    [ "$(find "$root" -mindepth 1 | wc -l | tr -d ' ')" = 2 ] || { echo "pin-write: the root holds more than its two files:" >&2; find "$root" -mindepth 1 >&2; exit 1; }
    echo "renames: each of the two files, nothing staged left behind"
    fresh
    if ROOT="$root" CALLS="$scratch/calls" FAIL=root bash "$harness" 2> "$scratch/err"; then
        echo "pin-write: a run on a root hermetic refuses ended well" >&2
        exit 1
    fi
    grep -qF 'the directory holds an earlier hermetic' "$scratch/err" || { echo "pin-write: what hermetic says of a root it refuses is not shown: $(cat "$scratch/err")" >&2; exit 1; }
    kept 'hermetic refused the root of'
    fresh
    if ROOT="$root" DATA="$scratch/elsewhere" CALLS="$scratch/calls" bash "$harness" 2> "$scratch/err"; then
        echo "pin-write: a run whose names are linked off PATH ended well" >&2
        exit 1
    fi
    grep -qF "$scratch/elsewhere/bin" "$scratch/err" || { echo "pin-write: the directory hermetic links its names in is not named: $(cat "$scratch/err")" >&2; exit 1; }
    kept 'found the names linked off PATH in'
    echo "keeps: the root as it was when hermetic refuses it, or links its names elsewhere"
    fresh
    if ROOT="$root" CALLS="$scratch/calls" FAIL=install bash "$harness" 2> "$scratch/err"; then
        echo "pin-write: a run whose install failed ended well" >&2
        exit 1
    fi
    if grep -qx setup "$scratch/calls"; then
        echo "pin-write: the links were made again after an install that failed" >&2
        exit 1
    fi
    echo "ends: on an install that fails, before the links are made again"

[windows]
pin-write:
    @echo "pin-write: unix only, as the bash harness it runs limen-install's functions in"

# What limen-install does when a run does not go well, or is given a path
# that is hard to write down: its functions lifted from the script, as
# merge-settings lifts its own. One run holds a machine at a time, and the
# lock goes with the run however it ends; a download that fails leaves no
# scratch behind; and a root, a home or a log whose path holds a quote, a
# dollar, a backtick or an ampersand comes out of the nightly runner, the
# launchd plist and the shell rc as the same path.
[unix]
failure-paths:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/failure-paths.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    lift() { # lift <function>...: each function's text, from the script
        for name in "$@"; do
            sed -n "/^$name() {/,/^}\$/p" limen-install | grep . || { echo "failure-paths: \`$name() {\` not found in limen-install" >&2; exit 1; }
        done
    }
    # The lock, in the script's own directory. The harness is the script's
    # own cleanup, trap and take_lock, then whatever the row has the run do
    # while it holds the machine.
    root="$scratch/the script's own"
    locked="$scratch/locked"
    {
        # shellcheck disable=SC2016 # the harness's own variables, expanded when it runs
        printf 'set -euo pipefail\nerr() { printf "%%s\\n" "$*" >&2; }\nOWN=%q\nLOCK="$OWN/lock"\n' "$root"
        sed -n '/^SCRATCH=()$/p; /^LOCK_HELD=0$/p; /^trap cleanup EXIT$/p' limen-install
        lift cleanup take_lock
        # shellcheck disable=SC2016 # the harness's own argument
        printf '%s\n' 'take_lock' 'eval "$1"'
    } > "$locked"
    for line in 'SCRATCH=()' 'LOCK_HELD=0' 'trap cleanup EXIT'; do
        grep -qxF -- "$line" "$locked" || { echo "failure-paths: \`$line\` not found in limen-install" >&2; exit 1; }
    done
    # shellcheck disable=SC2016 # the harness's own variables
    held=$(bash "$locked" 'printf "%s %s" "$(cat "$LOCK/pid")" "$$"')
    [ "${held% *}" = "${held#* }" ] || { echo "failure-paths: the lock names process ${held% *}, the run is ${held#* }" >&2; exit 1; }
    [ ! -e "$root/lock" ] || { echo "failure-paths: the lock outlives a run that ended well" >&2; exit 1; }
    bash "$locked" 'exit 3' || true
    [ ! -e "$root/lock" ] || { echo "failure-paths: the lock outlives a run that failed" >&2; exit 1; }
    echo "locks: a free root, for the run's own process, and gives it back however the run ends"
    sleep 30 &
    holder=$!
    mkdir "$root/lock" && echo "$holder" > "$root/lock/pid"
    if bash "$locked" 'echo ran' > "$scratch/out" 2> "$scratch/err"; then
        echo "failure-paths: a second run went ahead on a root another holds" >&2
        exit 1
    fi
    if ! grep -qF "process $holder" "$scratch/err" || ! grep -qF "$root/lock" "$scratch/err"; then
        echo "failure-paths: the refusal does not name the holder and its lock:" >&2
        cat "$scratch/err" >&2
        exit 1
    fi
    [ ! -s "$scratch/out" ] && [ "$(cat "$root/lock/pid")" = "$holder" ] || { echo "failure-paths: a refused run ran, or took the holder's lock away" >&2; exit 1; }
    echo "refuses: a root another run holds, and leaves that run its lock"
    kill "$holder" && wait "$holder" 2> /dev/null || true
    [ "$(bash "$locked" 'echo ran')" = ran ] || { echo "failure-paths: a lock whose holder is gone was not taken over" >&2; exit 1; }
    mkdir "$root/lock"
    [ "$(bash "$locked" 'echo ran')" = ran ] || { echo "failure-paths: a lock with no process in it was not taken over" >&2; exit 1; }
    [ ! -e "$root/lock" ] || { echo "failure-paths: the lock outlives the run that took it over" >&2; exit 1; }
    echo "takes over: a lock whose holder is gone, and one that names nobody"
    # The other run between making its lock and writing its process id into
    # it: the lock names nobody yet, and does within the second.
    sleep 30 &
    holder=$!
    mkdir "$root/lock"
    (sleep 0.3; echo "$holder" > "$root/lock/pid") &
    if bash "$locked" 'echo ran' > "$scratch/out" 2> "$scratch/err"; then
        echo "failure-paths: a lock whose holder had not written its process id yet was taken" >&2
        exit 1
    fi
    wait $! 2> /dev/null || true
    if ! grep -qF "process $holder" "$scratch/err" || [ "$(cat "$root/lock/pid")" != "$holder" ]; then
        echo "failure-paths: the run did not wait for the holder's process id:" >&2
        cat "$scratch/err" >&2
        exit 1
    fi
    kill "$holder" && wait "$holder" 2> /dev/null || true
    rm -rf "$root/lock"
    echo "waits: for a holder that has made its lock and not yet signed it"
    # A download that fails: install_hermetic with a curl that does not
    # answer, and the scratch directory it made under TMPDIR.
    failing="$scratch/failing"
    mkdir "$scratch/tmp"
    {
        # shellcheck disable=SC2016 # the harness's own variables, expanded when it runs
        printf 'set -euo pipefail\nlog() { :; }\nok() { :; }\nerr() { :; }\nis_windows() { false; }\nOWN=%q\nLOCK="$OWN/lock"\nPROGRAMS="$OWN/bin"\nTMPDIR=%q\n' "$root" "$scratch/tmp"
        # shellcheck disable=SC2016 # the harness's own variables, expanded when it runs
        printf 'HERMETIC_VERSION=v0.0.0\nHERMETIC_CHECKSUMS_SHA256=0\nhermetic_asset() { echo asset.tar.gz; }\ncurl() { return 22; }\n'
        sed -n '/^SCRATCH=()$/p; /^LOCK_HELD=0$/p; /^trap cleanup EXIT$/p' limen-install
        lift cleanup verify_sha256 programs hermetic_bin install_hermetic
        printf 'install_hermetic\n'
    } > "$failing"
    if bash "$failing"; then
        echo "failure-paths: install_hermetic ended well with no download" >&2
        exit 1
    fi
    [ -z "$(ls -A "$scratch/tmp")" ] || { echo "failure-paths: a failed download left its scratch behind:" >&2; ls -A "$scratch/tmp" >&2; exit 1; }
    echo "leaves nothing: the scratch of a download that failed"
    # Paths that are hard to write down, through the three texts the script
    # writes them into.
    hard="$scratch/it's \$HOME \`id\` \"q\" & <x>"
    home="$hard/home"
    mkdir -p "$home"
    paths="$scratch/paths"
    {
        printf 'set -euo pipefail\nlog() { :; }\nok() { :; }\nerr() { :; }\nis_macos() { true; }\nSCRATCH=()\nSHELL_CHANGED=0\nLAUNCHD_FAILED=0\n'
        # The system's tools, as in the script: a tool of this repository's
        # own environment is not one to hand a root's name to.
        printf 'PATH=/usr/bin:/bin:/usr/sbin:/sbin\nHOME=%q\nSHELL=/bin/bash\nLIMEN_INSTALL_NO_LAUNCHD=1\nexport HERMETIC_HOME=%q\nunset XDG_DATA_HOME\n' "$home" "$hard/root"
        # The two directories of PATH, as the script names them for the rc.
        # shellcheck disable=SC2016 # the script's own line, looked for as it is written
        sed -n '/^case "\$OSTYPE" in$/,/^readonly PROGRAMS_EXPR=/p' limen-install | grep . || { echo "failure-paths: the expressions of PATH were not found in limen-install" >&2; exit 1; }
        printf 'NIGHTLY_LABEL=world.example.test\nNIGHTLY_HOUR=4\nNIGHTLY_MINUTE=17\nNIGHTLY_RUNNER=%q\nNIGHTLY_LAST=%q\nNIGHTLY_ENDED=%q\nNIGHTLY_PLIST=%q\nNIGHTLY_LOG=%q\n' \
            "$hard/data/nightly" "$hard/data/last-release" "$hard/data/last-run" "$hard/agents/job.plist" "$hard/logs/job.log"
        lift sh_quote xml_escape shell_rc ensure_shell_config
        # install_nightly holds the runner's text, whose own functions close
        # in column 0: it is lifted to the brace that follows its last text,
        # the plist.
        awk '/^install_nightly\(\) \{$/ { on = 1 } on { print } on && /^PLIST$/ { last = 1 } on && last && /^}$/ { exit }' limen-install | grep . || { echo "failure-paths: \`install_nightly() {\` not found in limen-install" >&2; exit 1; }
        printf 'ensure_shell_config\nensure_shell_config\ninstall_nightly\n'
    } > "$paths"
    bash "$paths"
    sh -n "$hard/data/nightly"
    # The runner's four assignments, run by sh as the runner runs them.
    {
        grep -E '^(log|last|ended)=|^export HERMETIC_HOME=' "$hard/data/nightly"
        # shellcheck disable=SC2016 # the runner's own variables
        printf '%s\n' 'printf "%s\n%s\n%s\n%s\n" "$log" "$last" "$ended" "$HERMETIC_HOME"'
    } > "$scratch/assignments"
    printf '%s\n%s\n%s\n%s\n' "$hard/logs/job.log" "$hard/data/last-release" "$hard/data/last-run" "$hard/root" > "$scratch/want"
    sh "$scratch/assignments" > "$scratch/got" || { echo "failure-paths: the runner's assignments do not run:" >&2; cat "$scratch/assignments" >&2; exit 1; }
    cmp -s "$scratch/got" "$scratch/want" || { echo "failure-paths: the runner reads other paths than it was given:" >&2; diff "$scratch/want" "$scratch/got" >&2 || true; exit 1; }
    echo "writes down: a hard path into the nightly runner"
    python3 -I - "$hard/agents/job.plist" "$hard/data/nightly" "$hard/logs/job.log" <<'PY'
    import plistlib, sys
    with open(sys.argv[1], "rb") as f:
        job = plistlib.load(f)
    got = (job["ProgramArguments"][1], job["StandardOutPath"], job["StandardErrorPath"])
    want = (sys.argv[2], sys.argv[3], sys.argv[3])
    if got != want:
        sys.exit(f"failure-paths: the plist reads {got}, want {want}")
    PY
    echo "writes down: a hard path into the launchd plist"
    # shellcheck disable=SC2016 # the new shell's own variables
    # Standard input is not this recipe's: a bash that finds a socket there
    # takes itself for a remote shell's and reads the rc on its own, first.
    first=$(env -i HOME="$home" HERMETIC_HOME="$hard/root" PATH=/usr/bin:/bin bash -c '. "$HOME/.bashrc"; printf "%s" "${PATH%:/usr/bin:/bin}"' < /dev/null)
    [ "$first" = "$hard/root/bin:$home/.local/share/limen-install/bin" ] || { echo "failure-paths: a shell that reads the rc has \`$first\` first on PATH, want \`$hard/root/bin:$home/.local/share/limen-install/bin\`" >&2; exit 1; }
    [ "$(grep -c '^# hermetic$' "$home/.bashrc")" = 1 ] || { echo "failure-paths: a second run wrote the rc line again" >&2; exit 1; }
    echo "writes down: a hard path into the shell rc, once"

[windows]
failure-paths:
    @echo "failure-paths: unix only, as the bash harness it runs limen-install's functions in"

# `put`, as limen-install-agent writes every file a session reads or runs:
# the function lifted from the script. A hard link to the old file keeps the
# old bytes when the new one is renamed in, and reads the new ones when the
# file is written over.
[unix]
agent-put:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/agent-put.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    harness="$scratch/harness"
    target="$scratch/a directory/the file"
    mkdir -p "${target%/*}"
    {
        printf 'set -euo pipefail\n'
        sed -n '/^put() {/,/^}$/p' limen-install-agent
        # shellcheck disable=SC2016 # the harness's own arguments
        printf '%s\n' 'put "$1" "$2"'
    } > "$harness"
    grep -q '^put() {' "$harness" || { echo "agent-put: \`put() {\` not found in limen-install-agent" >&2; exit 1; }
    printf 'old\n' > "$target"
    chmod 0644 "$target"
    ln "$target" "$scratch/witness"
    printf 'new\n' | bash "$harness" 0755 "$target"
    [ "$(cat "$target")" = new ] || { echo "agent-put: the file reads \`$(cat "$target")\`" >&2; exit 1; }
    [ "$(cat "$scratch/witness")" = old ] || { echo "agent-put: the file was written over, not renamed in" >&2; exit 1; }
    [ -n "$(find "$target" -maxdepth 0 -perm 755)" ] || { echo "agent-put: the file is not 0755, the mode asked for" >&2; exit 1; }
    [ "$(find "${target%/*}" -mindepth 1 | wc -l | tr -d ' ')" = 1 ] || { echo "agent-put: something staged was left:" >&2; find "${target%/*}" -mindepth 1 >&2; exit 1; }
    echo "renames: new content into place with its mode, nothing staged left"
    printf 'first\n' | bash "$harness" 0600 "${target%/*}/another"
    if [ "$(cat "${target%/*}/another")" != first ] || [ -z "$(find "${target%/*}/another" -maxdepth 0 -perm 600)" ]; then
        echo "agent-put: a file that was not there is not written, or not 0600" >&2
        exit 1
    fi
    echo "creates: a file that was not there"

[windows]
agent-put:
    @echo "agent-put: unix only, as the bash harness it runs limen-install-agent's function in"

# farclauder, as limen-install-agent writes it, run against throwaway clones:
# it removes a worktree, checkout and record, and refuses everything else: a
# locked worktree, a record that names another path, a symlink on the way, a
# relative path, a name outside .claude/worktrees. Its utm push and pull run
# against a stand-in for utmctl, put in the copy under test in place of UTM's:
# a file goes in and comes out byte for byte, a pull that fails leaves no
# file, and each refusal is checked for its reason: a local file outside the
# transfer directory, by its path or through a link, one that is a link, no
# regular file or has a second name, a pull over a name that exists, a link
# to nothing included, a name utmctl would read as an option.
[unix]
farclauder:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/farclauder.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    tool="$scratch/farclauder"
    sed -n "/^  put 0755 \"\$FARCLAUDER\" <<'SH'$/,/^SH$/p" limen-install-agent | sed '1d;$d' > "$tool"
    chmod 755 "$tool"
    [ -s "$tool" ] || { echo "farclauder: not found in limen-install-agent" >&2; exit 1; }
    clone() { # clone <repo> <name> [live]: a clone with one registered worktree
        mkdir -p "$1/.git/worktrees/$2" "$1/.claude/worktrees/$2/.claude"
        printf '%s\n' "$1/.claude/worktrees/$2/.git" > "$1/.git/worktrees/$2/gitdir"
        printf '../..\n' > "$1/.git/worktrees/$2/commondir"
        : > "$1/.claude/worktrees/$2/.claude/settings.json"
        if [ "${3:-}" = live ]; then printf 'gitdir: %s\n' "$1/.git/worktrees/$2" > "$1/.claude/worktrees/$2/.git"; fi
    }
    refuses() { # refuses <why> <args...>
        local why=$1; shift
        if "$tool" "$@" 2>/dev/null; then echo "farclauder did not refuse: $why" >&2; exit 1; fi
        echo "refuses: $why"
    }
    r="$scratch/repo"
    clone "$r" dead
    "$tool" worktree remove "$r/.claude/worktrees/dead" > /dev/null
    [ ! -e "$r/.claude/worktrees/dead" ] && [ ! -e "$r/.git/worktrees/dead" ] || { echo "dead worktree not removed" >&2; exit 1; }
    echo "removes: a worktree whose checkout is gone, and its record"
    clone "$r" gone && rm -rf "$r/.claude/worktrees/gone"
    "$tool" worktree remove "$r/.claude/worktrees/gone" > /dev/null
    [ ! -e "$r/.git/worktrees/gone" ] || { echo "record of a removed worktree left" >&2; exit 1; }
    echo "removes: the record of a worktree already gone"
    clone "$r" live live && mkdir "$r/.claude/worktrees/live/.claude/.cc-writes" && : > "$r/.claude/worktrees/live/file"
    "$tool" worktree remove "$r/.claude/worktrees/live" > /dev/null
    [ ! -e "$r/.claude/worktrees/live" ] && [ ! -e "$r/.git/worktrees/live" ] || { echo "checkout not removed" >&2; exit 1; }
    echo "removes: a checkout, its .claude entries, and its record, in one call"
    clone "$r" locked live && : > "$r/.git/worktrees/locked/locked"
    refuses "a locked worktree" worktree remove "$r/.claude/worktrees/locked"
    [ -e "$r/.claude/worktrees/locked/.git" ] && [ -e "$r/.git/worktrees/locked" ] || { echo "locked worktree touched" >&2; exit 1; }
    clone "$r" other && printf '%s\n' "$scratch/elsewhere/.git" > "$r/.git/worktrees/other/gitdir"
    refuses "a record that names another path" worktree remove "$r/.claude/worktrees/other"
    mkdir -p "$scratch/real/.claude/worktrees" && clone "$scratch/real" sym && ln -s "$scratch/real" "$scratch/link"
    refuses "a symlink on the way" worktree remove "$scratch/link/.claude/worktrees/sym"
    refuses "a relative path" worktree remove repo/.claude/worktrees/dead
    refuses "a name outside .claude/worktrees" worktree remove "$r/.git/worktrees/live"
    refuses "no record" worktree remove "$r/.claude/worktrees/none"
    refuses "another command" worktree delete "$r/.claude/worktrees/dead"
    saying() { # saying <why> <args...>: refused, and for that reason
        local why=$1 said; shift
        if said=$("$tool" "$@" 2>&1 > /dev/null); then echo "farclauder did not refuse: $*" >&2; exit 1; fi
        case "$said" in
            *"$why"*) ;;
            *) echo "farclauder refused \`$*\` saying \`$said\`, not \`$why\`" >&2; exit 1 ;;
        esac
        echo "refuses: $* ($why)"
    }
    saying "not an absolute path" utm push Windows relative/file 'C:\in'
    saying "not a file of" utm push Windows /bin/ls 'C:\in'
    saying "not a file of" utm pull Windows 'C:\out' /usr/out
    saying "no such directory" utm pull Windows 'C:\out' "$scratch/none/out"
    saying "not a virtual machine's name" utm push --help /bin/ls 'C:\in'
    saying "not a path in the guest" utm push Windows /bin/ls --help
    saying "not a path in the guest" utm pull Windows --help "$scratch/out"
    saying "usage: farclauder utm push" utm push Windows /bin/ls
    saying "usage: farclauder utm pull" utm pull Windows 'C:\out'
    # Inside the transfer directory, which only macOS can hold. The stand-in
    # keeps what is pushed, and answers a pull with the guest's file, or fails.
    root="/private/tmp/claude-$(id -u)"
    dir="$root/farclauder-utm"
    made=""
    for part in "$root" "$dir"; do
        [ -d "$part" ] || { mkdir -p "$part" 2> /dev/null && made="$part $made"; } || true
    done
    if [ -d "$dir" ] && [ -w "$dir" ]; then
        t="$dir/test.$$"
        # shellcheck disable=SC2086 # made is a list of directories with no space in their names
        trap 'rm -rf "$scratch" "$t".*; [ -z "$made" ] || rmdir $made 2> /dev/null || true' EXIT
        # shellcheck disable=SC2016 # $1, $2 and $4 are the stand-in's own
        printf '#!/bin/bash\ncase "$1 $2 $4" in\n"file push "*) exec /bin/cat > "%s/pushed" ;;\n"file pull guest") exec /bin/cat "%s/guest" ;;\nesac\nexit 7\n' "$scratch" "$scratch" > "$scratch/utmctl"
        chmod 755 "$scratch/utmctl"
        sed "s|^readonly UTMCTL=.*|readonly UTMCTL=$scratch/utmctl|" "$tool" > "$scratch/farclauder.utm"
        chmod 755 "$scratch/farclauder.utm"
        tool="$scratch/farclauder.utm"
        grep -q "^readonly UTMCTL=$scratch/utmctl\$" "$tool" || { echo "utm: the stand-in is not in the copy under test" >&2; exit 1; }
        printf 'one\0two\n\377' > "$t.file"
        printf 'guest\0side\n\377' > "$scratch/guest"
        "$tool" utm push Windows "$t.file" guest
        cmp "$t.file" "$scratch/pushed"
        echo "pushes: a file, byte for byte"
        "$tool" utm pull Windows guest "$t.pulled"
        cmp "$scratch/guest" "$t.pulled"
        echo "pulls: a file, byte for byte"
        saying "exists" utm pull Windows guest "$t.pulled"
        cmp "$scratch/guest" "$t.pulled"
        refuses "a pull utmctl fails" utm pull Windows none "$t.failed"
        [ ! -e "$t.failed" ] || { echo "a failed pull left a file" >&2; exit 1; }
        ln "$t.file" "$t.twin"
        ln -s "${t##*/}.file" "$t.link"
        ln -s "${t##*/}.nothing" "$t.dangling"
        ln -s /dev/null "$t.null"
        ln -s /bin "$t.out"
        mkdir "$t.sub" && : > "$t.sub/file"
        saying "one name" utm push Windows "$t.twin" guest
        saying "Too many levels of symbolic links" utm push Windows "$t.link" guest
        saying "not a regular file" utm push Windows "$t.none" guest
        saying "not a regular file" utm push Windows "$t.sub" guest
        saying "not a file of" utm push Windows "$t.out/ls" guest
        saying "not a file of" utm push Windows "$t.sub/file" guest
        saying "not a file of" utm push Windows "$root/file" guest
        saying "File exists" utm pull Windows guest "$t.dangling"
        saying "exists" utm pull Windows guest "$t.null"
        [ -L "$t.link" ] && [ -L "$t.dangling" ] && [ -L "$t.null" ] && [ ! -e "$t.nothing" ] || { echo "a refused call followed a link" >&2; exit 1; }
    else
        echo "utm: no $dir on this system, what runs inside it is not run"
    fi

[windows]
farclauder:
    @echo "farclauder: macOS only, as limen-install-agent, which installs it"

# merge_settings, as limen-install-agent runs it, against a throwaway HOME:
# the script's own PATH line and function, lifted from the file into a
# harness where every name the script makes readonly is readonly too, so what
# the real run would refuse is refused here first (a readonly name used as an
# environment prefix was met on a human's machine). The names are read from
# the script's `readonly` lines; the block that derives the paths from
# CLAUDE_HOME is lifted whole, since the function uses them, and the rest
# stand in. Any other line outside the comments that says `readonly`, or
# `declare` or `typeset` with an r among its options, fails the recipe: its
# names would not be read. A declaration split across lines is not seen.
# From an empty settings file it must write what every session depends on;
# from a human's file it must keep what is theirs and drop what the installer
# retired; and a second run must rewrite nothing.
[unix]
merge-settings:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/merge-settings.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    home="$scratch/home"
    settings="$home/.claude/settings.json"
    harness="$scratch/harness"
    names=$(sed -n 's/^readonly //p' limen-install-agent | sed -e 's/"[^"]*"//g' -e "s/'[^']*'//g" | tr ' ' '\n' | sed -e 's/=.*//' -e '/^$/d' | sort -u)
    for name in $names; do
        [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "merge-settings: \`$name\`, read from a readonly line of limen-install-agent, is not a name" >&2; exit 1; }
    done
    made=$(grep -E '(^|[^A-Za-z0-9_])readonly([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])(declare|typeset)[[:space:]].*-[A-Za-z]*r[A-Za-z]*([[:space:]]|$)' limen-install-agent | grep -cvE '^[[:space:]]*#' || true)
    plain=$(grep -c '^readonly ' limen-install-agent || true)
    [ "$made" = "$plain" ] || { echo "merge-settings: outside its comments limen-install-agent has $made lines that say \`readonly\`, or \`declare\` or \`typeset\` with an r among the options, and $plain are \`readonly\` lines in column 0, the one form this recipe reads the names from" >&2; exit 1; }
    {
        printf 'set -euo pipefail\n'
        sed -n '/^PATH="\/usr\/bin:/p' limen-install-agent
        printf 'ok() { :; }\nunset CLAUDE_CONFIG_DIR\nHOME=%q\n' "$home"
        # shellcheck disable=SC2016 # the harness expands these, not this recipe
        printf '%s\n' 'AGENT_SOCKET="$HOME/agent.sock"' 'AGENT_ROOT="$HOME/.local/share/limen-agent"' 'WRITE=("$HOME/Projects/one" "$HOME/Projects/two words")' 'read -r -a ORGS <<< "${TEST_ORGS-one-org other}"'
        awk '/^readonly CLAUDE_HOME=/{block=1} block && !/^readonly /{exit} block' limen-install-agent
        for name in $names; do
            # shellcheck disable=SC2016 # the harness expands it, not this recipe
            # declare -p, not ${name=…}: an array with nothing in it is set.
            printf 'declare -p %s >/dev/null 2>&1 || %s=stand-in\nreadonly %s\n' "$name" "$name" "$name"
        done
        sed -n '/^merge_settings() {$/,/^}$/p' limen-install-agent
        printf 'merge_settings\n'
    } > "$harness"
    for line in 'PATH="/usr/bin:' 'readonly CLAUDE_HOME=' 'readonly SETTINGS=' 'readonly AGENT_ROOT' 'readonly WRITE' 'readonly ORGS' 'merge_settings() {'; do
        grep -qF -- "$line" "$harness" || { echo "merge-settings: \`$line\` not found in limen-install-agent" >&2; exit 1; }
    done
    check() { # check <fresh|kept>: what the merged file must hold
        python3 -I - "$settings" "$home" "$1" <<'PY'
    import json, sys
    path, home, mode = sys.argv[1:4]
    with open(path) as f:
        merged = json.load(f)
    root, claude, socket = home + "/.local/share/limen-agent", home + "/.claude", home + "/agent.sock"
    env, perms, box = merged["env"], merged["permissions"], merged["sandbox"]
    writes, net = box["filesystem"]["allowWrite"], box["network"]
    facts = {
        "env.GIT_CONFIG_GLOBAL is the bot's gitconfig": env["GIT_CONFIG_GLOBAL"] == claude + "/gitconfig",
        "env.SSH_AUTH_SOCK is the agent socket": env["SSH_AUTH_SOCK"] == socket,
        "env.HERMETIC_HOME is under the agent root": env["HERMETIC_HOME"] == root + "/hermetic",
        "env.HERMETIC_ROOT_DIR is gone": "HERMETIC_ROOT_DIR" not in env,
        "permissions.allow carries the push": "Bash(git push *)" in perms["allow"],
        "autoMode.environment names the organizations, once, after what was there":
            merged["autoMode"]["environment"][-1] == "Source control: github.com/one-org, github.com/other and all repos under them"
            and len([e for e in merged["autoMode"]["environment"] if e.startswith("Source control: github.com/")]) == 1,
        "permissions.deny carries the baseline": {"Read(~/.s*)", "Edit(./.claude/settings.json)"} <= set(perms["deny"]),
        "sandbox.filesystem.allowWrite starts with the --write directories, then the agent root":
            writes[:3] == ["~/Projects/one", "~/Projects/two words", "~/.local/share/limen-agent"],
        "sandbox.network.allowUnixSockets carries the agent socket": socket in net["allowUnixSockets"],
        "sandbox.network carries the domain lists": "github.com" in net["allowedDomains"] and "uploads.github.com" in net["deniedDomains"],
        "sandbox.excludedCommands carries farclauder by its absolute path": claude + "/bin/farclauder worktree remove *" in box["excludedCommands"],
        "sandbox.excludedCommands carries farclauder's utm push and pull":
            {claude + "/bin/farclauder utm push *", claude + "/bin/farclauder utm pull *"} <= set(box["excludedCommands"]),
    }
    if mode == "fresh":
        facts["a list the installer creates keeps the built-in entries"] = merged["autoMode"]["environment"][0] == "$defaults"
    if mode == "kept":
        hooks = json.dumps(merged["hooks"])
        facts.update({
            "a human's own keys survive": env.get("MINE") == "1" and merged.get("model") == "mine",
            "a human's own permission rules survive": "Bash(ls *)" in perms["allow"] and "Read(~/mine)" in perms["deny"],
            "a human's own sandbox entries survive": "example.org" in net["allowedDomains"] and "~/elsewhere" in writes,
            "a human's own hook survives": "keep-me" in hooks,
            "the retired git identity block is gone": not [k for k in env if k.startswith("GIT_CONFIG_") and k != "GIT_CONFIG_GLOBAL"],
            "the retired push rules are gone": not {"Bash(git c push --force-with-lease=*)", "Bash(git push --force-with-lease=*)"} & set(perms["allow"]),
            "a human's own auto mode entries survive, and their list gains no defaults":
                merged["autoMode"]["environment"][:1] == ["Organization: mine"] and "$defaults" not in merged["autoMode"]["environment"]
                and merged["autoMode"].get("allow") == ["$defaults", "mine"],
            "the retired write locations are gone": "~/go" not in writes and not [w for w in writes if w.startswith("/var/folders/")],
            "the retired hook is gone": "allow-sandboxed-bash" not in hooks,
        })
    failed = [what for what, holds in facts.items() if not holds]
    if failed:
        sys.exit("merge-settings (" + mode + "): not true: " + "; ".join(failed))
    PY
    }
    twice() { # twice <fresh|kept>: merge, check, merge again, and the file must not move
        bash "$harness"
        check "$1"
        cp "$settings" "$scratch/first"
        bash "$harness"
        cmp -s "$settings" "$scratch/first" || { echo "merge-settings ($1): a second run rewrote the file" >&2; diff "$scratch/first" "$settings" >&2 || true; exit 1; }
    }
    twice fresh
    echo "merges: an absent settings file into the sessions' baseline, and a second run rewrites nothing"
    # A run that names no organization takes the installer's sentence back out
    # and leaves the rest of the list.
    TEST_ORGS='' bash "$harness"
    python3 -I - "$settings" <<'PY'
    import json, sys
    with open(sys.argv[1]) as f:
        environment = json.load(f)["autoMode"]["environment"]
    if environment != ["$defaults"]:
        sys.exit("merge-settings: a run with no --org left autoMode.environment as " + json.dumps(environment))
    PY
    echo "merges: a run that names no organization, which lists none"
    rm -rf "$home" && mkdir -p "$home/.claude"
    cat > "$settings" <<'JSON'
    {
      "model": "mine",
      "env": {"MINE": "1", "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "user.name", "GIT_CONFIG_VALUE_0": "someone"},
      "permissions": {"allow": ["Bash(ls *)", "Bash(git c push --force-with-lease=*)", "Bash(git push --force-with-lease=*)"], "deny": ["Read(~/mine)"]},
      "autoMode": {
        "environment": ["Organization: mine", "Source control: github.com/gone and all repos under it"],
        "allow": ["$defaults", "mine"]
      },
      "sandbox": {
        "filesystem": {"allowWrite": ["~/elsewhere", "~/go", "/var/folders/xx/T"]},
        "network": {"allowedDomains": ["example.org"]}
      },
      "hooks": {"PreToolUse": [
        {"matcher": "Bash", "hooks": [{"type": "command", "command": "~/.claude/hooks/allow-sandboxed-bash"}]},
        {"matcher": "Bash", "hooks": [{"type": "command", "command": "keep-me"}]}
      ]}
    }
    JSON
    cp "$settings" "$scratch/before"
    twice kept
    echo "merges: a human's settings file, keeping what is theirs and dropping what the installer retired"
    # A file only its owner reads, with no backup yet, and a hard link to it:
    # the link keeps the old bytes when the merged file is renamed in, and
    # reads the new ones when it is written over.
    rm -rf "$home" && mkdir -p "$home/.claude" && cp "$scratch/before" "$settings"
    chmod 0600 "$settings"
    ln "$settings" "$scratch/witness"
    bash "$harness"
    cmp -s "$settings.bak" "$scratch/before" || { echo "merge-settings: the backup is not the file as it was" >&2; exit 1; }
    echo "keeps: the file as it was, beside the merged one"
    cmp -s "$scratch/witness" "$scratch/before" || { echo "merge-settings: the settings file was written over, not renamed in" >&2; exit 1; }
    for f in "$settings" "$settings.bak"; do
        [ -n "$(find "$f" -maxdepth 0 -perm 600)" ] || { echo "merge-settings: $f is not 0600 after the merge of a file that was" >&2; exit 1; }
    done
    echo "renames: the merged file into place, it and a first backup with the old file's mode"
    # A settings file that does not parse: nothing is written, and the backup
    # of the last file that did is still there.
    cp "$settings.bak" "$scratch/good-backup"
    printf '{ "env": ' > "$settings"
    cp "$settings" "$scratch/broken"
    if bash "$harness" 2> "$scratch/err"; then
        echo "merge-settings: a settings file that is not JSON was merged" >&2
        exit 1
    fi
    cmp -s "$settings.bak" "$scratch/good-backup" || { echo "merge-settings: a broken settings file replaced the backup" >&2; exit 1; }
    cmp -s "$settings" "$scratch/broken" || { echo "merge-settings: a broken settings file was rewritten" >&2; exit 1; }
    grep -qF 'is not JSON' "$scratch/err" || { echo "merge-settings: the refusal does not say why:" >&2; cat "$scratch/err" >&2; exit 1; }
    [ ! -e "$settings.new" ] || { echo "merge-settings: a staged settings file was left behind" >&2; exit 1; }
    echo "refuses: a settings file that does not parse, the backup untouched"
    # --org takes a GitHub login and nothing else: the name goes into a
    # sentence auto mode's classifier reads, and the run stops before it
    # writes anything.
    cp "$settings" "$scratch/unwritten"
    for bad in 'two words' 'a/b' '-lead' 'trail-' 'x, github.com/elsewhere' 'do--uble'; do
        if HOME="$home" bash limen-install-agent --org "$bad" login login@example.org "$scratch/no-key" > /dev/null 2> "$scratch/err"; then
            echo "merge-settings: --org '$bad' was accepted" >&2; exit 1
        fi
        grep -qF -- "--org $bad: not a GitHub organization or account name" "$scratch/err" || { echo "merge-settings: --org '$bad' was refused without saying so:" >&2; cat "$scratch/err" >&2; exit 1; }
    done
    cmp -s "$settings" "$scratch/unwritten" || { echo "merge-settings: a refused --org wrote the settings file" >&2; exit 1; }
    echo "refuses: an --org that is not a GitHub login, nothing written"

[windows]
merge-settings:
    @echo "merge-settings: unix only, as the bash harness it runs limen-install-agent's function in"

# The sessions' tool root, as limen-install-agent makes it: install_agent_root
# and `put`, lifted from the script, on a throwaway HOME with a stand-in for
# the machine's hermetic. The root gets the machine's manifest and lock as
# copies of its own, each renamed in, so a session that types a name while the
# script runs never finds one absent; the toolset is installed under that root
# from the files it then holds; limen-install is told where the root is; and
# gh's stack extension is the machine's link of the name. A machine root that
# lacks a file, a toolset with no gh-stack, an extension gh installed, and a
# shell whose root is the sessions' own are refused, with nothing replaced.
[unix]
agent-root:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/agent-root.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    machine="$scratch/machine root"
    agent="$scratch/home/.local/share/limen-agent"
    own="$scratch/home/.local/share/limen-install"
    harness="$scratch/harness"
    standin="$scratch/hermetic"
    mkdir -p "$machine/bin" "$scratch/home"
    for f in hermetic.toml hermetic.lock; do
        printf 'first %s\n' "$f" > "$machine/$f"
    done
    # The machine's link of gh's stack extension, which the function asks for.
    ln -s "$scratch/launcher" "$machine/bin/gh-stack"
    extension="$agent/share/gh/extensions/gh-stack"
    # The machine's hermetic, as far as the function asks it: where its root
    # is, its version, and an install, which must find the root it is given
    # holding the machine's two files.
    # shellcheck disable=SC2016 # the stand-in's own variables, expanded when it runs
    printf '%s\n' '#!/bin/sh' 'set -eu' 'case "$*" in' \
        '  root) printf "config\t%s\ndata\t%s\n" "${ANSWERS:-$MACHINE}" "${ANSWERS:-$MACHINE}" ;;' \
        '  version) echo v0.0.0 ;;' \
        '  "install --global")' \
        '    echo "$HERMETIC_HOME" >> "$CALLS"' \
        '    for f in hermetic.toml hermetic.lock; do' \
        '      cmp -s "$MACHINE/$f" "$HERMETIC_HOME/$f" || { echo "agent-root: at the install $HERMETIC_HOME/$f is not the machine'"'"'s" >&2; exit 1; }' \
        '    done ;;' \
        '  *) echo "agent-root: unexpected call \`$*\`" >&2; exit 1 ;;' \
        'esac' > "$standin"
    chmod 755 "$standin"
    {
        printf 'set -euo pipefail\n'
        sed -n '/^PATH="\/usr\/bin:/p' limen-install-agent
        printf 'ok() { :; }\nerr() { printf "%%s\\n" "$*" >&2; }\nunset CLAUDE_CONFIG_DIR XDG_DATA_HOME HERMETIC_HOME\nHOME=%q\nAGENT_ROOT=%q\nMACHINE_HERMETIC=%q\n' \
            "$scratch/home" "$agent" "$standin"
        sed -n '/^MACHINE_LINKS=/,/^readonly MACHINE_LINKS$/p' limen-install-agent
        awk '/^readonly CLAUDE_HOME=/{block=1} block && !/^readonly /{exit} block' limen-install-agent
        sed -n '/^put() {/,/^}$/p' limen-install-agent
        sed -n '/^install_agent_root() {$/,/^}$/p' limen-install-agent
        printf 'install_agent_root\n'
    } > "$harness"
    for line in 'PATH="/usr/bin:' 'readonly MACHINE_LINKS' 'readonly AGENT_HERMETIC=' 'readonly OWN=' 'put() {' 'install_agent_root() {'; do
        grep -qF -- "$line" "$harness" || { echo "agent-root: \`$line\` not found in limen-install-agent" >&2; exit 1; }
    done
    run() { MACHINE="$machine" CALLS="$scratch/calls" bash "$harness"; }
    made() { # made: the root holds the machine's two files as its own, and the rest
        for f in hermetic.toml hermetic.lock; do
            if [ -L "$agent/hermetic/$f" ] || ! cmp -s "$agent/hermetic/$f" "$machine/$f"; then
                echo "agent-root: $agent/hermetic/$f is not a copy of the machine's $f" >&2
                ls -l "$agent/hermetic" >&2
                exit 1
            fi
        done
        grep -q '^pass-env = \[$' "$agent/hermetic/config.toml" || { echo "agent-root: the root's configuration passes nothing" >&2; exit 1; }
        [ "$(cat "$own/sessions-root")" = "$agent/hermetic" ] || { echo "agent-root: limen-install is told the sessions' root is \`$(cat "$own/sessions-root" 2> /dev/null || true)\`" >&2; exit 1; }
        # Where gh looks for the extension: a link to a directory, in it the
        # machine's link of the extension's name.
        if [ ! -L "$extension" ] || [ "$(readlink "$extension/gh-stack")" != "$machine/bin/gh-stack" ]; then
            echo "agent-root: $extension/gh-stack is not a link to the machine's gh-stack" >&2
            ls -l "${extension%/*}" "$extension/" >&2
            exit 1
        fi
    }
    run
    made
    [ "$(cat "$scratch/calls")" = "$agent/hermetic" ] || { echo "agent-root: the toolset was installed under: $(cat "$scratch/calls")" >&2; exit 1; }
    echo "makes: the sessions' root with the machine's manifest, its toolset, and gh's stack extension"
    # Sessions run while the script does: at no moment may the manifest or its
    # lock be absent, however many times the script runs.
    (
        runs=0
        while [ "$runs" -lt 100 ]; do
            run
            runs=$((runs + 1))
        done
    ) &
    writer=$!
    gaps=0
    while kill -0 "$writer" 2>/dev/null; do
        if [ ! -f "$agent/hermetic/hermetic.toml" ] || [ ! -f "$agent/hermetic/hermetic.lock" ]; then
            gaps=$((gaps + 1))
        fi
    done
    wait "$writer"
    if [ "$gaps" -ne 0 ]; then
        echo "agent-root: $gaps times, while the script ran, the sessions' root had no manifest or no lock" >&2
        exit 1
    fi
    made
    echo "never absent: the manifest and its lock, while the script runs again"
    # The machine's toolset moved since: the next run brings the root along.
    for f in hermetic.toml hermetic.lock; do
        printf 'second %s\n' "$f" > "$machine/$f"
    done
    run
    made
    echo "follows: the machine's manifest, at the next run"
    # An extension link that names another place, as a machine root that
    # moved leaves it.
    ln -sfn "$scratch/elsewhere/gh-stack" "$agent/share/gh-stack/gh-stack"
    run
    made
    echo "replaces: a link of the extension that names another place"
    # kept <why>: the root's two files are as the last good run left them.
    kept() {
        for f in hermetic.toml hermetic.lock; do
            [ "$(cat "$agent/hermetic/$f")" = "second $f" ] || { echo "agent-root: $agent/hermetic/$f changed in a run that $1" >&2; exit 1; }
        done
    }
    mv "$machine/hermetic.lock" "$scratch/lock"
    if run 2> "$scratch/err"; then
        echo "agent-root: a machine root without its lock was accepted" >&2
        exit 1
    fi
    grep -qF 'hermetic.lock is missing' "$scratch/err" || { echo "agent-root: the refusal does not name the missing file:" >&2; cat "$scratch/err" >&2; exit 1; }
    kept 'found the machine without its lock'
    mv "$scratch/lock" "$machine/hermetic.lock"
    echo "refuses: a machine root that lacks its lock"
    # An extension gh installed sits where the link goes: a directory of
    # bytes no pin covers. It is named and left as it is.
    rm "$extension" && mkdir "$extension" && printf 'installed by gh\n' > "$extension/gh-stack"
    if run 2> "$scratch/err"; then
        echo "agent-root: an extension gh installed was accepted in the link's place" >&2
        exit 1
    fi
    grep -qF "$extension is not this script's link" "$scratch/err" || { echo "agent-root: the refusal does not name the extension:" >&2; cat "$scratch/err" >&2; exit 1; }
    [ "$(cat "$extension/gh-stack")" = 'installed by gh' ] || { echo "agent-root: the extension gh installed did not survive the refusal" >&2; exit 1; }
    rm "$extension/gh-stack" && rmdir "$extension"
    echo "refuses: an extension gh installed where the link goes, left as it is"
    # A toolset that provides no gh-stack: the link would name nothing.
    rm "$machine/bin/gh-stack"
    if run 2> "$scratch/err"; then
        echo "agent-root: a toolset that provides no gh-stack was accepted" >&2
        exit 1
    fi
    grep -qF 'provides no gh-stack' "$scratch/err" || { echo "agent-root: the refusal does not name the missing tool:" >&2; cat "$scratch/err" >&2; exit 1; }
    if [ -e "$extension" ] || [ -L "$extension" ]; then
        echo "agent-root: the extension was linked for a toolset that does not provide it" >&2
        exit 1
    fi
    ln -s "$scratch/launcher" "$machine/bin/gh-stack"
    echo "refuses: a toolset that provides no gh-stack, nothing linked"
    # A session's own shell: the machine's hermetic answers the sessions' root.
    : > "$scratch/calls"
    if ANSWERS="$agent/hermetic" MACHINE="$machine" CALLS="$scratch/calls" HERMETIC_HOME="$agent/hermetic" bash -c 'bash "$0"' "$harness" 2> "$scratch/err"; then
        echo "agent-root: a hermetic that answers the sessions' root was accepted" >&2
        exit 1
    fi
    grep -qF "run this from a shell whose root is the machine's" "$scratch/err" || { echo "agent-root: the refusal does not say whose shell to run from:" >&2; cat "$scratch/err" >&2; exit 1; }
    kept "ran from a session's shell"
    [ ! -s "$scratch/calls" ] || { echo "agent-root: a run from a session's shell installed a toolset" >&2; exit 1; }
    echo "refuses: a shell whose hermetic root is the sessions' own, the files untouched"

[windows]
agent-root:
    @echo "agent-root: unix only, as the bash harness it runs limen-install-agent's function in"

# The bound on the sessions' Go build cache, as limen-install-agent installs
# it. The trimmer, lifted from the script, against throwaway caches whose
# entries are given the time of their last use: it must remove the least
# recently used first and stop under the bound, keep what was used in the
# hours it is told to keep plus the hour Go's own marking lags by, and remove
# nothing that is not an entry or that a link names. Then
# install_gocache_bound in a harness, as agent-root lifts its own function,
# in a HOME whose name needs escaping in a plist. LIMEN_INSTALL_NO_LAUNCHD
# keeps the job out of the machine's launchd domain, where its label is the
# real one's; a runner has none, so there launchd loads it and runs it.
[unix]
gocache-bound:
    #!/usr/bin/env bash
    set -euo pipefail
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/gocache-bound.XXXXXX")
    label=$(sed -n 's/^readonly GOCACHE_LABEL="\(.*\)"$/\1/p' limen-install-agent)
    [ -n "$label" ] || { echo "gocache-bound: \`readonly GOCACHE_LABEL=\` not found in limen-install-agent" >&2; exit 1; }
    # shellcheck disable=SC2154 # code is the trap's own
    trap 'code=$?; [ -z "${GITHUB_ACTIONS:-}" ] || launchctl bootout "gui/$(id -u)/$label" 2> /dev/null || true; rm -rf "$scratch"; exit "$code"' EXIT
    scratch=$(cd -P "$scratch" && pwd -P)
    trim="$scratch/gocache-trim"
    sed -n "/^  put 0755 \"\$GOCACHE_TRIM\" <<'PY'$/,/^PY$/p" limen-install-agent | sed '1d;$d' > "$trim"
    [ -s "$trim" ] || { echo "gocache-bound: the trimmer was not found in limen-install-agent" >&2; exit 1; }
    kib=$((64 * 1024))
    # entry <cache> <number> <a|d|x> <hours since its last use>: 64 KiB on
    # disk, under the name Go gives an entry (x: an executable's directory).
    entry() {
        python3 -I - "$kib" "$@" <<'PY'
    import os, sys, time
    size, cache, number, kind, hours = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4], float(sys.argv[5])
    name = "%02x" % number * 32 + ("-d" if kind == "x" else "-" + kind)
    path = os.path.join(cache, name[:2], name)
    os.makedirs(path if kind == "x" else os.path.dirname(path), exist_ok=True)
    with open(os.path.join(path, "a program") if kind == "x" else path, "wb") as f:
        f.write(os.urandom(size))
    used = time.time() - hours * 3600
    os.utime(path, (used, used))
    PY
    }
    left() { # left <cache>: the numbers of the entries still there, in order
        find "$1" -mindepth 2 -maxdepth 2 -name '*-[ad]' | sed 's|.*/\(..\)[0-9a-f]*-.$|\1|' | sort | tr '\n' ' ' | sed 's/ $//'
    }
    run() { python3 -I "$trim" "$@"; }

    c="$scratch/under" && mkdir "$c"
    for n in 1 2 3; do entry "$c" "$n" a 100; done
    said=$(run "$c" $((4 * kib)) 7200)
    [ "$(left "$c")" = '01 02 03' ] && [ -z "$said" ] || { echo "gocache-bound: a cache under its bound: left $(left "$c"), said \`$said\`" >&2; exit 1; }
    echo "leaves: a cache under its bound, and says nothing"

    c="$scratch/over" && mkdir "$c"
    # The order of their last use is not the order of their names.
    hours=(0 30 60 10 50 20 40)
    for n in 1 2 3 4 5 6; do entry "$c" "$n" "$([ $((n % 2)) = 0 ] && echo a || echo d)" "${hours[$n]}"; done
    said=$(run "$c" $((3 * kib + kib / 2)) 7200)
    [ "$(left "$c")" = '01 03 05' ] || { echo "gocache-bound: six entries over a bound that holds three: left $(left "$c")" >&2; exit 1; }
    case "$said" in
        *"$c: 0.00 GiB, over the bound of 0.00 GiB; removed the 3 entries least recently used; 0.00 GiB left") ;;
        *) echo "gocache-bound: what the trimmer said of it: \`$said\`" >&2; exit 1 ;;
    esac
    echo "removes: the least recently used first, and stops under the bound"

    c="$scratch/kept" && mkdir "$c"
    entry "$c" 1 d 60
    entry "$c" 2 d 3.5
    entry "$c" 3 d 2.5
    entry "$c" 4 a 1
    entry "$c" 5 d 0
    said=$(run "$c" "$kib" 7200)
    [ "$(left "$c")" = '03 04 05' ] || { echo "gocache-bound: a cache over its bound with entries used in the last three hours: left $(left "$c")" >&2; exit 1; }
    case "$said" in
        *"removed the 2 entries least recently used; 0.00 GiB left, all of it used in the last 10800 seconds") ;;
        *) echo "gocache-bound: what the trimmer said of it: \`$said\`" >&2; exit 1 ;;
    esac
    echo "keeps: what was used in the hours to keep and the hour Go's marking lags by, over the bound as it is"

    c="$scratch/others" && mkdir -p "$c/fuzz/corpus" "$c/zz" "$c/abc" "$scratch/elsewhere/09"
    entry "$c" 1 x 100
    entry "$c" 2 a 100
    entry "$scratch/elsewhere" 9 a 100
    name9=$(printf '09%.0s' $(seq 32))
    for stray in README trim.txt fuzz/corpus/seed 02/a-file "02/${name9}-x" "zz/${name9}-a" "abc/${name9}-a"; do
        printf 'kept\n' > "$c/$stray"
    done
    ln -s "$scratch/elsewhere/09" "$c/09"
    mkdir "$c/08" && ln -s "$scratch/elsewhere/09/${name9}-a" "$c/08/$(printf '08%.0s' $(seq 32))-a"
    mkdir "$c/07" && ln -s "$scratch/elsewhere/09" "$c/07/$(printf '07%.0s' $(seq 32))-d"
    python3 -I -c 'import os, sys, time; then = time.time() - 360000; [os.utime(os.path.join(d, f), (then, then), follow_symlinks=False) for d, ds, fs in os.walk(sys.argv[1]) for f in ds + fs]' "$c"
    find "$c" -mindepth 1 | sort > "$scratch/before"
    run "$c" 0 7200 > /dev/null
    find "$c" -mindepth 1 | sort > "$scratch/after"
    gone=$(comm -23 "$scratch/before" "$scratch/after" | sed "s|^$c/||" | tr '\n' ' ')
    name1=$(printf '01%.0s' $(seq 32)) name2=$(printf '02%.0s' $(seq 32)) name7=$(printf '07%.0s' $(seq 32)) name8=$(printf '08%.0s' $(seq 32))
    [ "$gone" = "01/${name1}-d 01/${name1}-d/a program 02/${name2}-a 07/${name7}-d 08/${name8}-a " ] || { echo "gocache-bound: with a bound of nothing, what went: $gone" >&2; exit 1; }
    [ -f "$scratch/elsewhere/09/${name9}-a" ] || { echo "gocache-bound: an entry outside the cache, which a link in it names, was removed" >&2; exit 1; }
    echo "removes: an executable's directory whole and a link under an entry's name, and nothing that is not an entry or that a link names"

    ln -s "$scratch/kept" "$scratch/a link"
    for cache in "$scratch/a link" "$scratch/none"; do
        if run "$cache" 0 0 2> "$scratch/err"; then
            echo "gocache-bound: the trimmer ran on $cache" >&2
            exit 1
        fi
        grep -qF "gocache-trim: $cache: " "$scratch/err" || { echo "gocache-bound: the refusal does not name $cache:" >&2; cat "$scratch/err" >&2; exit 1; }
    done
    [ "$(left "$scratch/kept")" = '03 04 05' ] || { echo "gocache-bound: a cache named through a link was trimmed" >&2; exit 1; }
    echo "refuses: a cache that is a link, and one that is not there"

    c="$scratch/logged" && mkdir "$c"
    entry "$c" 1 a 100
    head -c 1048577 /dev/zero > "$scratch/log"
    run "$c" 0 7200 >> "$scratch/log"
    [ "$(wc -l < "$scratch/log" | tr -d ' ')" = 1 ] && [ "$(wc -c < "$scratch/log" | tr -d ' ')" -lt 1024 ] || { echo "gocache-bound: a log over a mebibyte did not start again: $(wc -c < "$scratch/log") bytes" >&2; exit 1; }
    echo "starts again: a log over a mebibyte, with the run's own line"

    home="$scratch/a home & <more>"
    agent="$home/.local/share/limen-agent"
    harness="$scratch/harness"
    mkdir -p "$home"
    {
        printf 'set -euo pipefail\n'
        sed -n '/^PATH="\/usr\/bin:/p' limen-install-agent
        printf 'log() { printf "%%s\\n" "$*"; }\nok() { printf "%%s\\n" "$*"; }\nerr() { printf "%%s\\n" "$*" >&2; }\nunset CLAUDE_CONFIG_DIR\nHOME=%q\nAGENT_ROOT=%q\n' "$home" "$agent"
        awk '/^readonly CLAUDE_HOME=/{block=1} block && !/^readonly /{exit} block' limen-install-agent
        sed -n '/^put() {/,/^}$/p' limen-install-agent
        sed -n '/^install_gocache_bound() {$/,/^}$/p' limen-install-agent
        printf 'install_gocache_bound\n'
    } > "$harness"
    for line in 'PATH="/usr/bin:' 'readonly GOCACHE_PLIST=' 'put() {' 'install_gocache_bound() {'; do
        grep -qF -- "$line" "$harness" || { echo "gocache-bound: \`$line\` not found in limen-install-agent" >&2; exit 1; }
    done
    plist="$home/Library/LaunchAgents/$label.plist"
    LIMEN_INSTALL_NO_LAUNCHD=1 bash "$harness" > /dev/null
    cmp -s "$trim" "$home/.claude/bin/gocache-trim" && [ -x "$home/.claude/bin/gocache-trim" ] || { echo "gocache-bound: the trimmer installed is not the script's, or does not run" >&2; exit 1; }
    python3 -I - "$plist" "$label" "$home" <<'PY'
    import plistlib, sys
    path, label, home = sys.argv[1:]
    with open(path, "rb") as f:
        job = plistlib.load(f)
    log = home + "/Library/Logs/limen-agent-gocache.log"
    want = {
        "Label": label,
        "ProgramArguments": ["/usr/bin/python3", "-I", home + "/.claude/bin/gocache-trim",
                             home + "/.local/share/limen-agent/go-build", str(40 << 30), "7200"],
        "StartInterval": 3600,
        "RunAtLoad": True,
        "ProcessType": "Background",
        "LowPriorityIO": True,
        "StandardOutPath": log,
        "StandardErrorPath": log,
    }
    if job != want:
        sys.exit(f"gocache-bound: the launchd job reads {job}")
    PY
    if command -v plutil > /dev/null 2>&1; then plutil -lint "$plist" > /dev/null; fi
    echo "writes: the trimmer, and a job that runs it every hour on the sessions' cache, a hard path whole"
    : > "$scratch/marker"
    sleep 1
    LIMEN_INSTALL_NO_LAUNCHD=1 bash "$harness" > /dev/null
    [ -z "$(find "$plist" -newer "$scratch/marker")" ] || { echo "gocache-bound: a run that found the job's plist right wrote it again" >&2; exit 1; }
    echo "untouched: a plist already right"
    if [ -n "${GITHUB_ACTIONS:-}" ] && [ "$(uname -s)" = Darwin ]; then
        # The sessions' root is not there: launchd running the trimmer on it is
        # the trimmer's refusal in the job's log.
        said=$(bash "$harness")
        grep -qF "Go build cache bound loaded: $label" <<< "$said" || { echo "gocache-bound: the run did not load the job" >&2; exit 1; }
        launchctl print "gui/$(id -u)/$label" > /dev/null
        waited=0
        until grep -qF "gocache-trim: $agent/go-build: " "$home/Library/Logs/limen-agent-gocache.log" 2> /dev/null; do
            [ "$waited" -lt 120 ] || { echo "gocache-bound: two minutes after launchd loaded the job, its log has no line from the trimmer" >&2; exit 1; }
            sleep 1
            waited=$((waited + 1))
        done
        said=$(bash "$harness")
        grep -qF "$label loaded, unchanged" <<< "$said" || { echo "gocache-bound: a second run did not find the job loaded" >&2; exit 1; }
        launchctl bootout "gui/$(id -u)/$label"
        echo "loads: the job on the runner, where launchd ran the trimmer, and booted out"
    fi

[windows]
gocache-bound:
    @echo "gocache-bound: macOS only, as limen-install-agent, which installs it"
