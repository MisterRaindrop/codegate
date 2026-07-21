#!/usr/bin/env bash

set -euo pipefail
export GIT_OPTIONAL_LOCKS=0
export LC_ALL=C
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0=core.fsmonitor
export GIT_CONFIG_VALUE_0=false
export GIT_EXTERNAL_DIFF=/usr/bin/false
export GIT_NO_REPLACE_OBJECTS=1
export GIT_NO_LAZY_FETCH=1
export GIT_ALLOW_PROTOCOL=
export GIT_TERMINAL_PROMPT=0
export GIT_PAGER=cat
export PAGER=cat
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
unset GIT_SHALLOW_FILE GIT_CEILING_DIRECTORIES GIT_CONFIG_PARAMETERS

usage() {
  cat <<'EOF'
Usage:
  git-read.sh diff-staged <head | none>
  git-read.sh diff-unstaged
  git-read.sh diff-range <base | empty-tree> <head>
  git-read.sh show-file <commit> <path>

Run one fixed, read-only Git inspection command with CodeGate's network,
external-helper, replacement-object, file-monitor, and filter safeguards.
EOF
}

die() {
  printf 'codegate git-read error: %s\n' "$1" >&2
  exit 2
}

validate_oid() {
  printf '%s\n' "$1" | grep -Eq '^[0-9a-f]{40}([0-9a-f]{24})?$' || \
    die 'expected an exact 40- or 64-character lowercase object ID'
}

(($# > 0)) || {
  usage >&2
  exit 2
}

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || die 'current directory is not inside a Git repository'
cd "$repo_root"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=codegate-lib.sh
source "$script_dir/codegate-lib.sh"
codegate_disable_git_filters
if codegate_is_promisor_repository; then
  die 'partial-clone and promisor repositories are not supported'
fi

command_name=$1
shift
case "$command_name" in
  diff-staged)
    (($# == 1)) || die 'diff-staged requires <head | none>'
    if [[ "$1" == none ]]; then
      git diff --no-ext-diff --no-textconv --no-renames --cached --
    else
      validate_oid "$1"
      git cat-file -e "$1^{commit}" 2>/dev/null || die 'head commit is not available locally'
      git diff --no-ext-diff --no-textconv --no-renames --cached "$1" --
    fi
    ;;
  diff-unstaged)
    (($# == 0)) || die 'diff-unstaged accepts no arguments'
    git diff --no-ext-diff --no-textconv --no-renames --
    ;;
  diff-range)
    (($# == 2)) || die 'diff-range requires <base | empty-tree> <head>'
    base_revision=$1
    head_revision=$2
    validate_oid "$head_revision"
    git cat-file -e "$head_revision^{commit}" 2>/dev/null || die 'head commit is not available locally'
    if [[ "$base_revision" == empty-tree ]]; then
      base_revision=$(git hash-object -t tree /dev/null)
    else
      validate_oid "$base_revision"
      git cat-file -e "$base_revision^{commit}" 2>/dev/null || die 'base commit is not available locally'
    fi
    git diff --no-ext-diff --no-textconv --no-renames "$base_revision" "$head_revision" --
    ;;
  show-file)
    (($# == 2)) || die 'show-file requires <commit> <path>'
    revision=$1
    path=$2
    validate_oid "$revision"
    [[ -n "$path" ]] || die 'path must not be empty'
    codegate_is_sensitive_path "$path" && die 'refusing to read a sensitive path'
    git cat-file -e "$revision^{commit}" 2>/dev/null || die 'commit is not available locally'
    tree_entry=$(git ls-tree "$revision" -- ":(literal)$path")
    tree_mode=${tree_entry%% *}
    tree_rest=${tree_entry#* }
    object_type=${tree_rest%% *}
    tree_rest=${tree_rest#* }
    object_id=${tree_rest%%$'\t'*}
    [[ "$tree_mode" == 100* && "$object_type" == blob ]] || \
      die 'path is missing or is not a regular file in the selected commit'
    git cat-file blob "$object_id"
    ;;
  -h|--help)
    usage
    ;;
  *)
    die "unknown command: $command_name"
    ;;
esac
