#!/usr/bin/env bash
# Stop hook: before Claude ends a turn, run this repository's quick checks in each checkout the session worked in
# that has changes, and send Claude back to work while one fails.
#
# A failure exits 2 with the check output on stderr and "Checks failed" on stdout, at most three stops in a row per
# session. Anything that is not a check failure (unreadable input, a missing program, the time limit, an internal
# error) lets Claude stop with a systemMessage and records no pass. State lives under $XDG_RUNTIME_DIR: one record
# per repository, session and checkout, and one count of blocks in a row per repository and session.
set -Euo pipefail

# --- Repository-specific part: where the check programs live and which checks run on which changes. ---

# No main checkout here is shared between sessions, so every checkout the session worked in is checked whole.
shared_main_checkout=false

# Every go command runs in a fixed environment, set by go_ready: GOENV=off with the caller's cache locations passed
# on, GOFLAGS=-mod=readonly in place of the caller's GOFLAGS, no go.work, no module or toolchain download.
# GOTOOLCHAIN=auto with GOPROXY=off still switches to a newer toolchain that go.mod asks for when the module cache
# already holds it; Go may then still ask the checksum database to verify that toolchain.
go_env=()
# Set when go env could not report the cache locations; the checks then do not run.
go_caches_unknown=false
# Why Go cannot run the checks offline in the checkout at hand, or nothing.
go_missing=''

# Prints the folder that holds the go found on PATH. When there is none, or go_missing is set, it prints a folder
# without go, so the preflight reports go as missing.
tools_dir() {
  local go
  if [[ -z $go_missing ]] && go=$(command -v go); then
    dirname -- "$go"
  else
    printf '%s\n' "$scratch/go-unavailable"
  fi
}

missing_tools_hint=''

# Prints the programs the checks need. The checks read the whole module, so they run whenever the checkout differs
# from its merge base with the default branch in any way, deleted files included, and not at all when it does
# not. The arguments are the changed files that still exist; with none, only a deletion can make a difference.
programs_for() {
  local base status=0
  if (($# == 0)); then
    budget git -C "$top" merge-base HEAD "$default_ref" >"$scratch/merge-base" || return 1
    read -r base <"$scratch/merge-base" || return 1
    budget git -C "$top" diff --quiet --no-ext-diff "$base" -- || status=$?
    if ((status == 0)); then return 0; fi
    if ((status != 1)); then return 1; fi
  fi
  go_ready "$top" || return 1
  echo go
}

# Sets go_env, and sets go_missing and missing_tools_hint when Go cannot run the checks in checkout $1: go env
# could not report the cache locations, go.mod asks for a Go toolchain that is neither the go on PATH nor in the
# module cache, or the module cache lacks a module that the code, its tests, genqlient or the two generator scripts
# need. The probe recognises only these setup problems, by Go's own messages. Anything else, a source error or a
# probe that ran out of time included, is left to the checks, so a source error still fails a check and the time
# limit is still reported.
go_ready() {
  local top=$1 go probe status reason
  local -a caches=()
  go_missing=''
  missing_tools_hint='go is not on the PATH of the Claude Code process; start Claude from a shell that has Go'
  go=$(command -v go) || return 0
  if ((${#go_env[@]} == 0)); then
    # The cache locations come from the caller's go env, which GOENV=off then hides from every check.
    go_env=(env GOENV=off)
    status=0
    budget env GOFLAGS= GOTOOLCHAIN=local GOPROXY=off GOTELEMETRY=off "$go" -C "$scratch" env GOCACHE GOMODCACHE \
      GOPATH >"$scratch/go-caches" 2>/dev/null || status=$?
    if ((status == 0)) && mapfile -t caches <"$scratch/go-caches" && ((${#caches[@]} == 3)); then
      go_env+=(GOCACHE="${caches[0]}" GOMODCACHE="${caches[1]}" GOPATH="${caches[2]}")
    elif ! $out_of_time && ((status < 125 || status > 127)); then
      # A go that cannot start at all (exit 125 to 127) is left to the checks, which report it as a check that
      # could not start.
      go_caches_unknown=true
    fi
    go_env+=(GOFLAGS=-mod=readonly GOWORK=off GOTOOLCHAIN=auto GOPROXY=off GONOPROXY= GOPRIVATE= GONOSUMDB=
      GOTELEMETRY=off)
  fi
  # A discovery that ran out of time is left to the checks, which then report the time limit.
  if $out_of_time; then return 0; fi
  if $go_caches_unknown; then
    go_missing='its cache locations'
    missing_tools_hint='go env GOCACHE GOMODCACHE GOPATH failed, so the checks would not find your caches'
    return 0
  fi
  cd -- "$top" || return 1
  : >"$scratch/go-probe"
  for probe in "list -deps -test ./..." "list -deps github.com/Khan/genqlient" \
    "list -deps internal/client/internal/gql/exportgen.go" \
    "list -deps scripts/linear_input_binding_check.go"; do
    status=0
    # shellcheck disable=SC2086 # each probe is a fixed list of words
    budget "${go_env[@]}" "$go" $probe >/dev/null 2>>"$scratch/go-probe" </dev/null || status=$?
    if $out_of_time; then return 0; fi
    ((status == 0)) || break
  done
  if reason=$(grep -m 1 -oE 'download go[^ ]+ for [^:]+: toolchain not available' "$scratch/go-probe"); then
    go_missing=$reason
    missing_tools_hint="go.mod asks for a Go toolchain that is neither the go on PATH nor in the module cache ($reason); the checks never download one, so run a go command in the checkout once with the network on, or put that Go on PATH"
  elif reason=$(grep -m 1 -E 'module lookup disabled by GOPROXY=off' "$scratch/go-probe"); then
    go_missing=$reason
    missing_tools_hint="the module cache lacks a module that the code, its tests, genqlient or the generator scripts need ($reason); the checks never download, so run go mod download in the checkout"
  fi
  return 0
}

# Runs the checks on the whole module in the checkout, which is the working directory. Each check goes through
# run_check LABEL PROGRAM ARGUMENTS...; $tools is the folder that holds go, and every go runs under go_env. go test
# runs without build tags, so the integration tests stay out. It runs uncached with -count=1, as go tool task test
# does: a cached run writes a test log, and the tests that set the file size limit to zero can make that write,
# and so the run, fail.
run_checks() {
  run_check "go build" "${go_env[@]}" "$tools/go" build ./...
  run_check "go vet" "${go_env[@]}" "$tools/go" vet ./...
  run_check "go test" "${go_env[@]}" "$tools/go" test -count=1 ./...
  # The generated-client check of Taskfile.yml: both generated files are tracked and the legacy client is absent
  # and untracked, in the checkout; the regenerated client matches the committed one; the input bindings hold. go
  # generate rewrites files, so the regeneration and the binding check run on a copy of the module in the scratch
  # folder and never write to the checkout. Exit 125 marks a git lookup or a copy that failed, which run_check
  # reports as a check that could not start; a file that is not tracked is a failed check.
  # shellcheck disable=SC2016 # the script's variables expand in the inner bash
  run_check "generated client" "${go_env[@]}" bash -c '
    go=$1 copy=$2
    generated=(internal/client/internal/gql/generated.go internal/client/internal/gql/exports.go)
    legacy=internal/client/generated.go
    status=0
    for file in "${generated[@]}"; do
      tracked=$(git ls-files -- "$file") || exit 125
      if [[ -z $tracked ]]; then
        echo "$file is not tracked: git add it"
        status=1
      fi
    done
    tracked=$(git ls-files -- "$legacy") || exit 125
    if [[ -e $legacy || -n $tracked ]]; then
      echo "$legacy must be absent and untracked: the client is generated into internal/client/internal/gql"
      status=1
    fi
    mkdir -p -- "$copy/scripts" &&
      cp -a -- go.mod go.sum internal "$copy/" &&
      cp -a -- scripts/linear_input_binding_check.go "$copy/scripts/" || exit 125
    (cd -- "$copy" && "$go" generate ./internal/client) || exit
    for file in "${generated[@]}"; do
      if ! git diff --no-index --stat -- "$file" "$copy/$file"; then
        echo "$file does not match internal/client/operations and the schema: run go generate ./... and commit it"
        status=1
      fi
    done
    (cd -- "$copy" && "$go" run scripts/linear_input_binding_check.go) || status=1
    exit "$status"
  ' generated-client "$tools/go" "$scratch/generated-client"
}

# --- Generic part: the same in every repository. ---

deadline_seconds=55
max_blocks=3
output_lines=60
# The budget starts here, so reading the transcript and fingerprinting count against it.
deadline=$((SECONDS + deadline_seconds))
home=${HOME:-}

json_message() {
  if command -v jq >/dev/null; then
    jq -cn --arg m "$1" '{systemMessage: $m}'
  else
    printf '{"systemMessage": "Stop checks: jq is missing, so nothing was checked."}\n'
  fi
}

# Lets Claude stop with a notice; records nothing.
release() {
  json_message "Stop checks: $1"
  exit 0
}

# shellcheck disable=SC2329 # invoked by the ERR trap
internal_error() {
  # In a subshell, fail so that the main shell's trap reports it.
  if [[ $BASHPID != "$$" ]]; then exit 70; fi
  trap - ERR
  release "internal error at line $1 of $0; letting Claude stop. No pass recorded."
}
trap 'internal_error $LINENO' ERR

for program in jq git timeout sha256sum realpath mktemp grep; do
  command -v "$program" >/dev/null || release "$program is not on PATH; nothing was checked."
done

input=$(cat) || release "could not read the hook input; letting Claude stop."
session=$(jq -er '.session_id | strings | select(length > 0)' <<<"$input" 2>/dev/null) ||
  release "could not read session_id from the hook input; letting Claude stop."
transcript=$(jq -er '.transcript_path | strings | select(length > 0)' <<<"$input" 2>/dev/null) ||
  release "could not read transcript_path from the hook input; letting Claude stop."
cwd=$(jq -er '.cwd | strings | select(length > 0)' <<<"$input" 2>/dev/null) ||
  release "could not read cwd from the hook input; letting Claude stop."

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_common=$(git -C "$script_dir" rev-parse --path-format=absolute --git-common-dir)
default_ref=$(git -C "$script_dir" symbolic-ref --quiet refs/remotes/origin/HEAD) ||
  release "internal error: the default branch is unknown because refs/remotes/origin/HEAD is not set (git remote set-head origin --auto); letting Claude stop."

[[ -n ${XDG_RUNTIME_DIR:-} && -d $XDG_RUNTIME_DIR && -w $XDG_RUNTIME_DIR ]] ||
  release "no state folder (XDG_RUNTIME_DIR is unset or not writable); letting Claude stop."
state_dir=$XDG_RUNTIME_DIR/claude-stop-checks
mkdir -p -- "$state_dir"

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

display() {
  if [[ -n $home ]]; then printf '%s\n' "${1/#"$home"/\~}"; else printf '%s\n' "$1"; fi
}

# Prints the top of the checkout of this repository that holds the absolute PATH, or fails.
checkout_of() {
  local dir=$1 top common
  while [[ ! -d $dir ]]; do
    [[ $dir != / ]] || return 1
    dir=$(dirname -- "$dir")
  done
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  common=$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [[ $common == "$repo_common" ]] || return 1
  printf '%s\n' "$top"
}

# Prints "file<TAB>path" for each Edit, Write, MultiEdit and NotebookEdit and "dir<TAB>path" for each folder a Bash
# command enters. Bash commands are read with regular expressions, not a shell parser: a cd counts only as the
# first command of the text, git -C only where a command starts (at the start or after &&, ||, ;, &, |, ( or a
# newline), an unquoted # at the start of a word starts a comment, quotes and backslashes are undone, and only a
# leading ~, $HOME or ${HOME} is expanded. The word after cd -- is the folder whatever it starts with. A relative
# git -C path is joined to the cd before it in the same text. Paths that hold a tab or a newline are not supported.
# shellcheck disable=SC2016 # jq reads $home and the other $ names
scan_program='
def parts: [scan("\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\.)*\"|\\\\.|[^\u0027\"\\\\]+")];
def unquote_part:
  if startswith("\u0027") then .[1:-1]
  elif startswith("\"") then .[1:-1] | gsub("\\\\(?<c>[\"\\\\$\u0060])"; .c)
  elif startswith("\\") then .[1:]
  else . end;
def word_value:
  parts as $p | ($p | map(unquote_part) | join("")) as $v | ($p[0] // "") as $first
  | if $home != "" and ($first | test("^~(/|$)")) then $home + $v[1:]
    elif $home != "" and ($first | test("^[\u0027\\\\]") | not) and ($v | test("^\\$(HOME|\\{HOME\\})(/|$)"))
    then $v | sub("^\\$(HOME|\\{HOME\\})"; $home)
    else $v end;
def bash_dirs:
  [scan("(&&|\\|\\||[;&|()\\n])|(#[^\\n]*)|((?:[^\\s\u0027\"\\\\;&|()]|\\\\.|\u0027[^\u0027]*\u0027|\"(?:[^\"\\\\]|\\\\.)*\")+)")]
  | reduce .[] as $t ({start: true, first: true, seen: false, mode: null, base: "", git: null, out: []};
      if $t[0] != null then
        .start = true | .mode = null | (if .seen then .first = false else . end)
      elif $t[1] != null then .
      else
        ($t[2] | word_value) as $v
        | if .start then
            .start = false | .seen = true | .git = null
            | .mode = (if $v == "cd" and .first then "cd" elif $v == "git" then "git" else null end)
          elif .mode == "cd" and $v == "--" then .mode = "cd-operand"
          elif .mode == "cd" and ($v | startswith("-")) then .
          elif .mode == "cd" or .mode == "cd-operand" then .out += [$v] | .base = $v | .mode = null
          elif .mode == "git-C" then
            (if $v | startswith("/") then $v
             elif .git != null then .git + "/" + $v
             elif .base != "" then .base + "/" + $v
             else $v end) as $path
            | .git = $path | .out += [$path] | .mode = "git"
          elif .mode == "git-c" then .mode = "git"
          elif .mode == "git" then
            if $v == "-C" then .mode = "git-C"
            elif $v == "-c" then .mode = "git-c"
            elif $v | startswith("-") then .
            else .mode = null end
          else . end
      end)
  | .out[];
fromjson? | select(.type == "assistant") | .message.content[]? | select(.type? == "tool_use")
| if .name == "Edit" or .name == "Write" or .name == "MultiEdit" or .name == "NotebookEdit" then
    (.input.file_path // .input.notebook_path // "" | strings
     | if $home != "" and startswith("~/") then $home + .[1:] else . end) as $f
    | "file\t\($f)"
  elif .name == "Bash" then .input.command // "" | strings | bash_dirs | "dir\t\(.)"
  else empty end
'

# Runs a command under what is left of the budget. Returns 124 at once, or the command's 124 or 137, and sets
# out_of_time, when the budget is used up.
out_of_time=false
budget() {
  local remaining=$((deadline - SECONDS)) status=0
  if ((remaining <= 0)); then
    out_of_time=true
    return 124
  fi
  timeout -k 5 "$remaining" "$@" || status=$?
  if ((status == 124 || status == 137)); then out_of_time=true; fi
  return "$status"
}

out_of_time_notice() {
  release "the ${deadline_seconds} s limit ran out while reading the transcript. No pass recorded."
}

# Checkouts named by the hook input's cwd or by the inputs of this session's own tool calls; never by tool output.
# Malformed transcript lines are skipped, because the last one can be half-written.
if ! { budget grep -F tool_use -- "$transcript" || [[ $? == 1 ]]; } >"$scratch/tool-lines" 2>"$scratch/scan-errors"; then
  if $out_of_time; then out_of_time_notice; fi
  release "could not read the transcript $transcript; letting Claude stop. No pass recorded."
fi
if ! budget jq -rR --arg home "$home" "$scan_program" "$scratch/tool-lines" >"$scratch/tool-paths" 2>"$scratch/scan-errors"; then
  if $out_of_time; then out_of_time_notice; fi
  release "could not scan the transcript $transcript; letting Claude stop. No pass recorded."
fi

declare -A checkouts=() named_files=() seen=()
cwd=$(realpath -m -- "$cwd")
if top=$(checkout_of "$cwd"); then checkouts[$top]=1; fi
while IFS=$'\t' read -r kind path; do
  if ((SECONDS >= deadline)); then out_of_time_notice; fi
  key=$kind$'\t'$path
  [[ ($kind == file || $kind == dir) && -n $path && -z ${seen[$key]:-} ]] || continue
  seen[$key]=1
  [[ $path == /* ]] || path=$cwd/$path
  path=$(realpath -m -- "$path") || continue
  top=$(checkout_of "$path") || continue
  checkouts[$top]=1
  if [[ $kind == file && $path == "$top"/* ]]; then named_files[$top]+=${path#"$top"/}$'\n'; fi
done <"$scratch/tool-paths"

# Sets files (relative to the checkout) and fingerprint for checkout $1; $2 is true for a shared main checkout, where
# only the named files count. Each listing runs in the foreground into a file, so a failed one is never read as
# an empty list, and under the budget. On failure it returns 1 with the reason in why, which each step sets before
# it runs, and with out_of_time set when the budget ran out.
inspect_checkout() {
  local top=$1 shared=$2 file base head sum status
  local input=$scratch/fingerprint
  local -a untracked=()
  local -A listed=()
  files=()
  : >"$input" || return 1
  if $shared; then
    while IFS= read -r file; do
      [[ -n $file && -z ${listed[$file]:-} && -f $top/$file ]] || continue
      listed[$file]=1
      status=0
      budget git -C "$top" check-ignore -q -- "$file" || status=$?
      if ((status == 0)); then continue; fi
      if ((status != 1)); then
        why="git check-ignore failed on $file"
        return 1
      fi
      files+=("$file")
      printf '%s\0' "$file" >>"$input" || return 1
      why="could not read $file"
      budget sha256sum <"$top/$file" >>"$input" || return 1
    done <<<"${named_files[$top]:-}"
  else
    why="it has no merge base with $default_ref"
    budget git -C "$top" merge-base HEAD "$default_ref" >"$scratch/base" 2>/dev/null || return 1
    why="git rev-parse HEAD failed"
    budget git -C "$top" rev-parse HEAD >"$scratch/head" || return 1
    read -r base <"$scratch/base" && read -r head <"$scratch/head" || return 1
    # The fingerprint comes before the list of changed files, so a file that appears in between changes the
    # fingerprint taken after the checks, and no pass is recorded.
    printf '%s %s\n' "$base" "$head" >>"$input" || return 1
    why="git diff failed"
    budget git -C "$top" diff --no-ext-diff --no-textconv --binary HEAD >>"$input" || return 1
    why="git ls-files failed"
    budget git -C "$top" ls-files --others --exclude-standard -z >"$scratch/untracked" || return 1
    mapfile -d '' -t untracked <"$scratch/untracked" || return 1
    for file in "${untracked[@]}"; do
      printf '%s\0' "$file" >>"$input" || return 1
      if [[ -f $top/$file ]]; then
        why="could not read $file"
        budget sha256sum <"$top/$file" >>"$input" || return 1
      fi
    done
    why="git diff --name-only failed"
    budget git -C "$top" diff --no-ext-diff --name-only --diff-filter=d -z "$base" >"$scratch/tracked" || return 1
    mapfile -d '' -t files <"$scratch/tracked" || return 1
    files+=("${untracked[@]}")
  fi
  sum=$(sha256sum <"$input") || return 1
  fingerprint=${sum%% *}
}

run_check() {
  local label=$1 status=0 remaining
  shift
  remaining=$((deadline - SECONDS))
  if ((remaining <= 0)); then
    unfinished+=("$label")
    return 0
  fi
  timeout -k 5 "$remaining" "$@" >"$scratch/output" 2>&1 </dev/null || status=$?
  case $status in
    0) ;;
    124 | 137) unfinished+=("$label") ;;
    125 | 126 | 127) unstarted+=("$label (exit $status)") ;;
    *)
      failed=true
      summary+=("$name: $label failed (exit $status)")
      {
        printf '== %s: %s failed (exit %d)\n' "$name" "$label" "$status"
        cat "$scratch/output"
      } >>"$scratch/failures"
      ;;
  esac
}

record_path() {
  local key
  key=$(printf '%s\0' "$repo_common" "$session" "$@" | sha256sum)
  printf '%s/%s\n' "$state_dir" "${key%% *}"
}

# Sets pass_fp and blocked_fp from a checkout record; anything this script did not write counts as no record.
read_checkout_record() {
  local -a lines=()
  pass_fp='' blocked_fp=''
  [[ -f $1 ]] || return 0
  mapfile -t lines <"$1" || return 0
  if ((${#lines[@]} == 2)) && [[ ${lines[0]} =~ ^([0-9a-f]{64})?$ && ${lines[1]} =~ ^([0-9a-f]{64})?$ ]]; then
    pass_fp=${lines[0]} blocked_fp=${lines[1]}
  fi
}

# Writes a record through a temporary file in the state folder, so a reader never sees half of one.
write_record() {
  local temporary
  temporary=$(mktemp -- "$state_dir/.record.XXXXXX")
  printf '%s\n' "$2" >"$temporary"
  # -T: a folder at the record's path fails the rename instead of taking the file in.
  if ! mv -fT -- "$temporary" "$1"; then
    rm -f -- "$temporary"
    release "internal error: could not write the state record $1; letting Claude stop. No pass recorded."
  fi
}

session_record=$(record_path blocks-in-row)
blocks=0
if [[ -f $session_record ]]; then
  read -r value <"$session_record" || value=
  if [[ $value =~ ^[0-9]$ ]] && ((value <= max_blocks)); then blocks=$value; fi
fi

notices=()
summary=()
failed_names=()
declare -A new_state=()
: >"$scratch/failures"

for top in "${!checkouts[@]}"; do
  name=$(display "$top")
  if ! git_dir=$(git -C "$top" rev-parse --path-format=absolute --git-dir 2>/dev/null); then
    notices+=("$name was not checked: git rev-parse failed. No pass recorded.")
    continue
  fi
  shared=false
  if [[ $shared_main_checkout == true && $git_dir == "$repo_common" ]]; then shared=true; fi
  why='could not list its changed files'
  out_of_time=false
  if ! inspect_checkout "$top" "$shared"; then
    if $out_of_time; then
      notices+=("the ${deadline_seconds} s limit ran out while listing the changes in $name. No pass recorded.")
    else
      notices+=("$name was not checked: $why. No pass recorded.")
    fi
    continue
  fi
  if $shared && ((${#files[@]} == 0)); then continue; fi
  before=$fingerprint
  record=$(record_path checkout "$top")
  read_checkout_record "$record"

  if [[ $before == "$pass_fp" ]]; then
    # Back on a tree that passed: forget the last failure.
    if [[ -n $blocked_fp ]]; then new_state[$top]=$pass_fp$'\n'; fi
    continue
  fi
  if [[ $before == "$blocked_fp" ]]; then
    notices+=("$name still fails and no file changed since the last block; letting Claude stop.")
    continue
  fi

  if ! programs_for "${files[@]}" >"$scratch/programs"; then
    notices+=("$name was not checked: could not choose its checks. No pass recorded.")
    continue
  fi
  mapfile -t needed <"$scratch/programs"
  tools=$(tools_dir "$top")
  missing=()
  for program in "${needed[@]}"; do
    [[ -f $tools/$program && -x $tools/$program ]] || missing+=("$program")
  done
  if ((${#missing[@]})); then
    notices+=("$name was not checked: ${missing[*]} missing ($missing_tools_hint). No pass recorded.")
    continue
  fi

  failed=false
  unfinished=()
  unstarted=()
  if ! cd -- "$top"; then
    notices+=("$name was not checked: could not enter it. No pass recorded.")
    continue
  fi
  if ((${#needed[@]})); then run_checks "${files[@]}"; fi
  if ((${#unstarted[@]})); then
    notices+=("in $name, ${unstarted[*]} could not start. No pass recorded.")
  fi
  if ((${#unfinished[@]})); then
    notices+=("the ${deadline_seconds} s limit ran out before ${unfinished[*]} finished in $name. No pass recorded.")
  fi
  if $failed; then
    failed_names+=("$name")
    new_state[$top]=$pass_fp$'\n'$before
  elif ((${#unstarted[@]} + ${#unfinished[@]} == 0)); then
    why='could not list its changed files'
    out_of_time=false
    if ! inspect_checkout "$top" "$shared" && ! $out_of_time; then
      notices+=("$name was not checked: $why. No pass recorded.")
    elif $out_of_time || ((SECONDS >= deadline)); then
      notices+=("the ${deadline_seconds} s limit ran out before $name was fingerprinted again. No pass recorded.")
    elif [[ $fingerprint != "$before" ]]; then
      notices+=("$name changed while it was checked. No pass recorded.")
    else
      new_state[$top]=$before$'\n'
    fi
  fi
done

block=false
if ((${#failed_names[@]} == 0)); then
  blocks=0
elif ((blocks >= max_blocks)); then
  notices+=("checks failed $((blocks + 1)) stops in a row; letting Claude stop:" "${summary[@]}")
  blocks=0
else
  block=true
  blocks=$((blocks + 1))
fi

for top in "${!new_state[@]}"; do
  write_record "$(record_path checkout "$top")" "${new_state[$top]}"
done
write_record "$session_record" "$blocks"

if $block; then
  {
    echo "Stop checks failed in ${failed_names[*]}. Fix these before you end the turn:"
    printf -- '- %s\n' "${summary[@]}"
    tail -n "$output_lines" "$scratch/failures"
    for notice in "${notices[@]}"; do echo "Also: $notice"; done
  } >&2
  # A blocking Stop hook with empty stdout and "No such file" in its stderr reads as a missing script.
  echo "Checks failed"
  exit 2
fi
if ((${#notices[@]})); then
  json_message "$(printf 'Stop checks: %s\n' "${notices[@]}")"
fi
exit 0
