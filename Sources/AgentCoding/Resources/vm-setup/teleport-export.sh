# teleport.py's export for a Mac or a PC attached with Bromure Sidecar: only
# bash (3.2 on a Mac, Git Bash on Windows), git and tar, as there may be no
# Python. The caller appends `teleport_export <package> <folder>`. Prints the
# package's size and SHA-256. Leaves the repository as it is.
teleport_export() (
    set -eu
    set -o pipefail
    umask 077
    export GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 COPYFILE_DISABLE=1
    package=$1
    limit=134217728
    fail() { echo "$1" >&2; exit 1; }
    g() { git -c core.hooksPath=/dev/null "$@"; }
    cd "$2" 2>/dev/null || fail "The session's folder can't be opened."
    inside=$(g rev-parse --show-prefix 2>/dev/null) || fail "Select a session at a Git repository root."
    [ -z "$inside" ] || fail "Select a session at a Git repository root."
    ref=$(g symbolic-ref HEAD 2>/dev/null) || fail "Check out a branch first."
    head=$(g rev-parse --verify -q HEAD || true)
    listed() { g ls-files --stage -z | cksum; }
    before=$(listed)
    [ -z "$(g ls-files -u | head -c 1)" ] || fail "Resolve conflicts first."
    modules=$(g ls-files --stage | grep -c '^160000 ' || true)
    [ "$modules" = 0 ] || fail "Submodules are not supported."

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    # Never put uncommitted content in the source object database: read its
    # objects as alternates and write into disposable storage.
    mkdir "$tmp/objects" "$tmp/out"
    objects=$(cd "$(g rev-parse --git-path objects)" && { pwd -W 2>/dev/null || pwd; })
    alternates=\"$(printf %s "$objects" | sed 's/[\\"]/\\&/g')\"
    s() {
        GIT_INDEX_FILE="$tmp/index" GIT_OBJECT_DIRECTORY="$tmp/objects" \
        GIT_ALTERNATE_OBJECT_DIRECTORIES="$alternates" g "$@"
    }
    index=$(g rev-parse --git-path index)
    if [ -f "$index" ]; then cp "$index" "$tmp/index"; else s read-tree --empty; fi
    staged=$(s write-tree)
    rm "$tmp/index"  # discard cached file timestamps before reading edits
    s read-tree "$staged"
    s add -A -- . 2>/dev/null || fail "A file in the project can't be read."
    base=${head:-$(s mktree </dev/null)}
    s diff --no-ext-diff --no-textconv --binary --no-renames "$base" "$staged" > "$tmp/out/staged"
    s diff --no-ext-diff --no-textconv --binary --no-renames --cached "$staged" > "$tmp/out/edits"
    if [ -n "$head" ]; then g bundle create -q "$tmp/out/branch.bundle" "$ref"; else : > "$tmp/out/branch.bundle"; fi
    printf %s "$ref" > "$tmp/out/ref"
    printf %s "$head" > "$tmp/out/head"
    # The remotes' addresses, without any secret in them. The other side
    # checks them again.
    g config --local --get-regexp '^remote\..*\.url$' 2>/dev/null | sed -n \
        -e '/[?#]/d' \
        -e 's#^remote\.\([A-Za-z0-9_][A-Za-z0-9_./-]*\)\.url \(https\{0,1\}://\)\([^/]*@\)\{0,1\}\([^@]*\)$#\1 \2\4#p' \
        -e 's#^remote\.\([A-Za-z0-9_][A-Za-z0-9_./-]*\)\.url \(ssh://\)\([^/@:]*\)\(:[^/]*\)\{0,1\}@\([^@]*\)$#\1 \2\3@\5#p' \
        -e 's#^remote\.\([A-Za-z0-9_][A-Za-z0-9_./-]*\)\.url \(ssh://[^@]*\)$#\1 \2#p' \
        -e 's#^remote\.\([A-Za-z0-9_][A-Za-z0-9_./-]*\)\.url \([A-Za-z0-9_][A-Za-z0-9_.-]*@[A-Za-z0-9_][A-Za-z0-9_.-]*:[^:@]*\)$#\1 \2#p' \
        > "$tmp/out/remotes" || true
    size=$(cat "$tmp/out/"* | wc -c | tr -d ' ')
    [ "$size" -lt "$limit" ] || fail "Transfer exceeds 128 MiB."
    [ "$(g rev-parse --verify -q HEAD || true)" = "$head" ] && [ "$(g symbolic-ref HEAD)" = "$ref" ] \
        && [ "$(listed)" = "$before" ] || fail "Branch or index changed. Retry when idle."
    mkdir -p "$(dirname "$package")"
    set -C  # only a new file
    tar -cf - -C "$tmp/out" branch.bundle staged edits ref head remotes > "$package"
    { sha256sum 2>/dev/null || shasum -a 256; } < "$package" > "$tmp/sum"
    echo "$(wc -c < "$package" | tr -d ' ') $(cut -c1-64 "$tmp/sum")"
)
