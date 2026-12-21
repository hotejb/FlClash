#!/usr/bin/env bash
# Replays the fork's own commits onto the official FlClash main branch. The
# result is kept only when tool/verify_sync.sh passes; otherwise the branch goes
# back to where it started. Only --push pushes; --push-main also moves the
# fork's main to the same commit.
set -euo pipefail

# Bash reads a script as it runs, and the replay below rewrites this file.
if [[ -z "${SYNC_UPSTREAM_ROOT:-}" ]]; then
  root="$(cd "$(dirname "$0")/.." && pwd)"
  copy="$(mktemp -t sync_upstream.XXXXXX)"
  cp "$0" "$copy"
  SYNC_UPSTREAM_ROOT="$root" exec bash "$copy" "$@"
fi
rm -f "$0"
cd "$SYNC_UPSTREAM_ROOT"

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-origin}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
FORK_REMOTE="${FORK_REMOTE:-hotejb}"
BASE_REF="refs/sync/upstream-base"
app_upstream=""

do_push=0
push_main=0
full=0
verify_args=()
for arg in "$@"; do
  case "$arg" in
    --full)
      full=1
      verify_args+=(--full)
      ;;
    --push) do_push=1 ;;
    --push-main)
      do_push=1
      push_main=1
      ;;
    -h | --help)
      echo "usage: tool/sync_upstream.sh [--full] [--push | --push-main]"
      exit 0
      ;;
    *)
      echo "unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

# A replay can add a submodule or move its pointer, and the checkout does not
# follow on its own.
update_submodules() {
  git submodule sync --quiet --recursive
  git submodule update --init --recursive
}

if [[ -z "$(git branch --show-current)" ]]; then
  echo "check out a branch first" >&2
  exit 1
fi
# A submodule checkout that trails its pointer is not a change of the fork's;
# the sync moves every submodule to its pointer anyway.
if ! git diff --cached --quiet --ignore-submodules || ! git diff --quiet --ignore-submodules; then
  echo "uncommitted changes to tracked files; commit or stash them first:" >&2
  git status --short --untracked-files=no --ignore-submodules >&2
  exit 1
fi
if [[ -e "$(git rev-parse --git-path MERGE_HEAD)" || -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]]; then
  echo "a merge or cherry-pick is already in progress" >&2
  exit 1
fi

snapshot() { git rev-parse HEAD && git submodule status --recursive; }

start_head="$(git rev-parse HEAD)"
ok=0

rollback() {
  echo "sync failed, restoring $(git rev-parse --short "$start_head")" >&2
  git cherry-pick --abort 2>/dev/null || true
  git reset --keep "$start_head"
  update_submodules || true
}

on_exit() {
  local status=$?
  if ((!ok)); then
    rollback
  fi
  exit "$status"
}
trap on_exit EXIT

update_submodules
start_state="$(snapshot)"

unmerged() { git diff -z --name-only --diff-filter=U; }

# Upstream sometimes removes or moves a file a fork commit patched. The patch
# has nothing left to apply to, so its changes to that file are dropped, and a
# commit left with nothing else is skipped. Other conflicts take the resolution
# git rerere recorded for them and otherwise stop. The gate still builds the
# result, so a fix that is still needed fails there and rolls the sync back.
dropped=()
resolve_replay() {
  local stop stopped="" entry paths
  git rev-parse --quiet --verify CHERRY_PICK_HEAD >/dev/null || return 1
  while stop="$(git rev-parse --quiet --verify CHERRY_PICK_HEAD)"; do
    [[ "$stop" != "$stopped" ]] || return 1
    stopped="$stop"
    paths=()
    while IFS= read -r -d '' entry; do
      [[ "$entry" == "DU "* ]] && paths+=("${entry#DU }")
    done < <(git status --porcelain=v1 -z --untracked-files=no)
    if ((${#paths[@]})); then
      git rm --quiet -- "${paths[@]}"
      dropped+=("${stop:0:8} $(git log -1 --format=%s "$stop") [${paths[*]}]")
      echo "    upstream removed ${paths[*]}; dropping ${stop:0:8}'s changes to it"
    fi
    if [[ -n "$(git ls-files --unmerged)" ]]; then
      [[ -z "$(git rerere remaining)" && -z "$(unmerged | xargs -0 grep -l '^<<<<<<< ' || true)" ]] || return 1
      echo "    reusing the recorded resolution for ${stop:0:8}"
      unmerged | xargs -0 git add --
    fi
    if git diff --cached --quiet; then
      echo "    nothing of ${stop:0:8} is left, skipping it"
      git cherry-pick --skip || true
    else
      git -c core.editor=true cherry-pick --continue || true
    fi
  done
}

# The official branches get rewritten, so a merge would replay their old and
# new histories against each other. The fork's own commits are replayed onto
# the new tip instead, from the upstream commit the last sync built on.
sync_app() {
  local ref="$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" upstream base commits
  echo "==> app: fetching $ref"
  git fetch --quiet --no-recurse-submodules "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH"
  upstream="$(git rev-parse "$ref")"
  if ! base="$(git rev-parse --quiet --verify "$BASE_REF")"; then
    base="$(git merge-base "$ref" HEAD)"
    echo "    no $BASE_REF yet, assuming the merge base ${base:0:8}"
  fi
  if [[ "$base" == "$upstream" ]]; then
    echo "    already on $ref ${upstream:0:8}"
    return
  fi
  commits="$(git log --reverse --no-merges --format=%H "$base..HEAD")"
  echo "    replaying $(grep -c . <<<"$commits" || true) fork commit(s) onto $ref ${upstream:0:8}"

  git config rerere.enabled true
  git reset --quiet --keep "$upstream"
  # shellcheck disable=SC2086
  if [[ -n "$commits" ]] && ! git cherry-pick --empty=drop $commits && ! resolve_replay; then
    echo "replaying the fork commits onto $ref failed:" >&2
    git --no-pager diff --name-only --diff-filter=U >&2
    exit 1
  fi
  app_upstream="$upstream"
  if ((${#dropped[@]})); then
    echo "    WARNING: upstream removed files these fork commits patched; their changes were dropped:" >&2
    printf '      %s\n' "${dropped[@]}" >&2
  fi
}

# Upstream raises its Flutter floor from time to time, and the gate's pub get
# would only fail on it after a slow build.
check_flutter() {
  local need have
  need="$(sed -n "s/^  flutter: *'>=\([0-9.]*\)'.*/\1/p" pubspec.yaml)"
  [[ -n "$need" ]] || return 0
  have="$(flutter --version --machine 2>/dev/null | sed -n 's/.*"frameworkVersion": *"\([^"]*\)".*/\1/p' || true)"
  if [[ -z "$have" || "$(printf '%s\n' "$need" "$have" | sort -V | head -1)" != "$need" ]]; then
    echo "pubspec.yaml needs Flutter >=$need but the flutter on PATH is ${have:-missing}; upgrade it and sync again" >&2
    exit 1
  fi
}

push_branch() {
  local branch targets target remote_tip
  branch="$(git branch --show-current)"
  targets=("$branch")
  if ((push_main)) && [[ "$branch" != "main" ]]; then
    targets+=(main)
  fi
  for target in "${targets[@]}"; do
    echo "==> pushing $branch to $FORK_REMOTE/$target"
    remote_tip="$(git ls-remote --heads "$FORK_REMOTE" "$target" | cut -f1)"
    git push --force-with-lease="refs/heads/$target:$remote_tip" "$FORK_REMOTE" "HEAD:refs/heads/$target"
    if [[ "$target" != "$branch" ]]; then
      git branch -f "$target" HEAD
    fi
  done
}

sync_app
check_flutter
update_submodules

if ((!full)) && [[ "$(snapshot)" == "$start_state" ]]; then
  echo "==> nothing changed, skipping the gate"
else
  echo "==> verifying"
  tool/verify_sync.sh ${verify_args[@]+"${verify_args[@]}"}
fi
ok=1
if [[ -n "$app_upstream" ]]; then
  git update-ref "$BASE_REF" "$app_upstream"
fi

echo
echo "sync done: $(git rev-parse --short "$start_head")..$(git rev-parse --short HEAD)"
if ((do_push)); then
  push_branch
else
  echo "Push $(git branch --show-current) with: tool/sync_upstream.sh --push"
fi
