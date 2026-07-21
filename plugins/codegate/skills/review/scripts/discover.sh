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
# An empty protocol allowlist blocks implicit promisor fetches even on Git
# versions where GIT_NO_LAZY_FETCH is not enforced by cat-file or diff.
export GIT_ALLOW_PROTOCOL=
export GIT_TERMINAL_PROMPT=0
export GIT_PAGER=cat
export PAGER=cat
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_SHALLOW_FILE
unset GIT_CEILING_DIRECTORIES GIT_CONFIG_PARAMETERS

usage() {
  cat <<'EOF'
Usage: discover.sh [--uncommitted | --commit <revision> | --base <branch>]

Discover the selected Git change and the repository sources that define how it
should be reviewed and verified. The script reads the repository but does not
modify it or run project build and test commands.
EOF
}

die() {
  printf 'codegate discovery error: %s\n' "$1" >&2
  exit 2
}

set_target() {
  local next_mode=$1
  local next_value=${2:-}

  if [[ -n "$mode" ]]; then
    die 'choose exactly one review target'
  fi
  mode=$next_mode
  value=$next_value
}

validate_revision_argument() {
  local revision=$1
  [[ -n "$revision" ]] || die 'revision must not be empty'
  [[ "$revision" != -* ]] || die 'revision must not begin with a dash'
  [[ "$revision" != *$'\n'* && "$revision" != *$'\r'* ]] || die 'revision contains a line break'
}

path_is_changed() {
  local wanted=$1
  local candidate
  while IFS= read -r -d '' candidate; do
    [[ "$candidate" == "$wanted" ]] && return 0
  done <"$paths_z"
  return 1
}

tree_mode_for_path() {
  local revision=$1
  local path=$2

  git ls-tree "$revision" -- ":(literal)$path" | awk 'NR == 1 { print $1 }'
}

context_path_is_regular() {
  local path=$1
  local tree_mode

  if [[ "$context_mode" == worktree ]]; then
    [[ -f "$path" && ! -L "$path" ]]
    return
  fi

  tree_mode=$(tree_mode_for_path "$context_revision" "$path")
  case "$tree_mode" in
    100*) return 0 ;;
    *) return 1 ;;
  esac
}

record_byte_count() {
  local size=$1
  case "$size" in ''|*[!0-9]*) return 0 ;; esac
  review_input_bytes=$((review_input_bytes + size))
  if ((size > largest_file_bytes)); then
    largest_file_bytes=$size
  fi
}

record_unique_bytes() {
  local identity=$1
  local size=$2
  local seen_identity

  [[ -n "$identity" ]] || return 0
  for seen_identity in "${seen_byte_objects[@]}"; do
    [[ "$seen_identity" == "$identity" ]] && return 0
  done
  seen_byte_objects+=("$identity")
  record_byte_count "$size"
}

record_object_bytes() {
  local object=$1
  local identity size
  identity=$(git rev-parse --verify "$object" 2>/dev/null || true)
  [[ -n "$identity" ]] || return 0
  size=$(git cat-file -s "$identity" 2>/dev/null) || \
    die 'a required Git object is not available locally; fetch it outside CodeGate, then retry'
  record_unique_bytes "$identity" "$size"
}

worktree_file_size() {
  codegate_file_size "$1"
}

append_unique_path() {
  local candidate=$1
  local seen_path

  [[ "$paths_truncated" == false ]] || return 0
  for seen_path in "${seen_paths[@]}"; do
    [[ "$seen_path" == "$candidate" ]] && return 0
  done
  seen_paths+=("$candidate")
  printf '%s\0' "$candidate" >>"$paths_z"
  collected_paths=$((collected_paths + 1))
  if ((collected_paths >= path_collection_limit)); then
    paths_truncated=true
  fi
}

limit_historical_paths() {
  local source=$1
  local limited_path=$2
  local candidate

  : >"$limited_path"
  while IFS= read -r -d '' candidate; do
    printf '%s\0' "$candidate" >>"$limited_path"
    collected_paths=$((collected_paths + 1))
    if ((collected_paths >= path_collection_limit)); then
      paths_truncated=true
      break
    fi
  done <"$source"
  mv "$limited_path" "$source"
}

mode=''
value=''

while (($#)); do
  case "$1" in
    --uncommitted)
      set_target uncommitted
      shift
      ;;
    --commit)
      (($# >= 2)) || die '--commit requires a revision'
      set_target commit "$2"
      shift 2
      ;;
    --base)
      (($# >= 2)) || die '--base requires a branch or revision'
      set_target base "$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [[ -z "$mode" ]]; then
  mode=uncommitted
fi

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || die 'current directory is not inside a Git repository'
unset GIT_INDEX_FILE
cd "$repo_root"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=codegate-lib.sh
source "$script_dir/codegate-lib.sh"
codegate_disable_git_filters
if codegate_is_promisor_repository; then
  die 'partial-clone and promisor repositories are not supported; materialize the required objects outside CodeGate, remove the promisor configuration, then retry'
fi

tmp_parent=$(codegate_safe_tmp_parent "$repo_root") || die 'no writable temporary directory is available outside the repository'
tmp_root=$(mktemp -d "$tmp_parent/codegate-discover.XXXXXX")
trap 'rm -rf "$tmp_root"' EXIT

paths_z="$tmp_root/paths.z"
untracked_z="$tmp_root/untracked.z"
all_files_z="$tmp_root/all-files.z"
status_file="$tmp_root/status"
status_z="$tmp_root/status.z"
numstat_file="$tmp_root/numstat"
diffstat_file="$tmp_root/diffstat"
languages_file="$tmp_root/languages"
guidance_file="$tmp_root/guidance"
validation_file="$tmp_root/validation"
tests_file="$tmp_root/tests"
sensitive_file="$tmp_root/sensitive"
generated_file="$tmp_root/generated"
unsupported_file="$tmp_root/unsupported"
fingerprint_file="$tmp_root/fingerprint"
repository_status_z="$tmp_root/repository-status.z"

: >"$paths_z"
: >"$untracked_z"
: >"$all_files_z"
: >"$status_file"
: >"$status_z"
: >"$numstat_file"
: >"$diffstat_file"

head_revision=$(git rev-parse --verify HEAD 2>/dev/null || true)
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null || printf 'detached')
resolved_target=''
target_description=''
target_base_revision=''
target_head_revision=''
context_mode=''
context_revision=''
# Keep an empty sentinel for Bash 3.2 under `set -u`.
seen_paths=('')
collected_paths=0
paths_truncated=false

max_files=${CODEGATE_MAX_FILES:-50}
max_lines=${CODEGATE_MAX_LINES:-5000}
max_review_bytes=${CODEGATE_MAX_REVIEW_BYTES:-2000000}
max_file_bytes=${CODEGATE_MAX_FILE_BYTES:-1000000}
case "$max_files" in ''|*[!0-9]*) max_files=50 ;; esac
case "$max_lines" in ''|*[!0-9]*) max_lines=5000 ;; esac
case "$max_review_bytes" in ''|*[!0-9]*) max_review_bytes=2000000 ;; esac
case "$max_file_bytes" in ''|*[!0-9]*) max_file_bytes=1000000 ;; esac
max_files=$((10#$max_files))
max_lines=$((10#$max_lines))
max_review_bytes=$((10#$max_review_bytes))
max_file_bytes=$((10#$max_file_bytes))
path_collection_limit=$((max_files + 1))

if [[ "$mode" == uncommitted ]]; then
  codegate_use_temporary_index "$tmp_root"
fi

case "$mode" in
  uncommitted)
    resolved_target=${head_revision:-unborn-HEAD}
    target_base_revision=${head_revision:-none}
    target_head_revision=worktree
    context_mode=worktree
    context_revision=worktree
    if [[ -n "$head_revision" ]]; then
      target_description="staged, unstaged, and untracked changes relative to HEAD $head_revision"
    else
      target_description='initial repository state with no HEAD commit'
    fi
    git status --porcelain=v1 -z --untracked-files=all --no-renames >"$status_z"
    while IFS= read -r -d '' record; do
      append_unique_path "${record:3}"
    done <"$status_z"
    git ls-files -z --others --exclude-standard >"$untracked_z"
    ;;
  commit)
    validate_revision_argument "$value"
    resolved_target=$(git rev-parse --verify "${value}^{commit}" 2>/dev/null) || die "commit is not available locally: $value"
    target_head_revision=$resolved_target
    context_mode=git-tree
    context_revision=$resolved_target
    target_description="changes introduced by commit $resolved_target"

    if parent_revision=$(codegate_first_parent "$resolved_target"); then
      target_base_revision=$parent_revision
      git diff --no-ext-diff --no-textconv --no-renames --name-only -z "$parent_revision" "$resolved_target" -- >"$paths_z"
    else
      parent_state=$?
      ((parent_state == 1)) || die "commit first parent is not available locally: $resolved_target"
      target_base_revision=empty-tree
      git diff-tree --no-ext-diff --no-textconv --root --no-commit-id --name-only -r -z "$resolved_target" -- >"$paths_z"
    fi
    ;;
  base)
    validate_revision_argument "$value"
    [[ -n "$head_revision" ]] || die 'base review requires an existing HEAD commit'
    resolved_base=$(git rev-parse --verify "${value}^{commit}" 2>/dev/null) || die "base is not available locally: $value"
    merge_base=$(git merge-base "$resolved_base" "$head_revision" 2>/dev/null) || die "cannot find a merge base for: $value"
    resolved_target="$merge_base..$head_revision"
    target_base_revision=$merge_base
    target_head_revision=$head_revision
    context_mode=git-tree
    context_revision=$head_revision
    target_description="changes from merge base $merge_base to HEAD $head_revision"
    git diff --no-ext-diff --no-textconv --no-renames --name-only -z "$merge_base" "$head_revision" -- >"$paths_z"
    ;;
esac

if [[ "$mode" != uncommitted ]]; then
  limit_historical_paths "$paths_z" "$tmp_root/paths-limited.z"
fi

if [[ "$paths_truncated" == false ]]; then
  while IFS= read -r -d '' path; do
    {
      printf '%s' '- '
      codegate_print_path "$path"
    } >>"$status_file"
  done <"$paths_z"
fi

: >"$languages_file"
: >"$guidance_file"
: >"$validation_file"
: >"$tests_file"
: >"$sensitive_file"
: >"$generated_file"
: >"$unsupported_file"

changed_files=0
sensitive_count=0
generated_count=0
unsupported_count=0
review_input_bytes=0
largest_file_bytes=0
byte_stats_complete=true
# Bash 3.2 treats an empty array expansion as unbound under `set -u`. Keep one
# empty sentinel; the matching loop already skips empty stems.
changed_stems=('')

while IFS= read -r -d '' path; do
  seen_byte_objects=('')
  changed_files=$((changed_files + 1))
  lower_path=$(printf '%s' "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]')
  base_name=${lower_path##*/}
  stem=${base_name%.*}
  path_sensitive=false

  case "$lower_path" in
    *.c|*.h) printf '%s\n' 'C' >>"$languages_file" ;;
    *.cc|*.cpp|*.cxx|*.hh|*.hpp|*.hxx) printf '%s\n' 'C++' >>"$languages_file" ;;
    *.m|*.mm|*.swift) printf '%s\n' 'Apple / Swift / Objective-C' >>"$languages_file" ;;
    *.go) printf '%s\n' 'Go' >>"$languages_file" ;;
    *.rs) printf '%s\n' 'Rust' >>"$languages_file" ;;
    *.java|*.kt|*.kts) printf '%s\n' 'JVM' >>"$languages_file" ;;
    *.py) printf '%s\n' 'Python' >>"$languages_file" ;;
    *.js|*.jsx|*.ts|*.tsx|*.mjs|*.cjs) printf '%s\n' 'JavaScript / TypeScript' >>"$languages_file" ;;
    *.rb) printf '%s\n' 'Ruby' >>"$languages_file" ;;
    *.php) printf '%s\n' 'PHP' >>"$languages_file" ;;
    *.cs) printf '%s\n' '.NET / C#' >>"$languages_file" ;;
    *.sql) printf '%s\n' 'SQL' >>"$languages_file" ;;
    *.sh|*.bash|*.zsh) printf '%s\n' 'Shell' >>"$languages_file" ;;
  esac

  case "$lower_path" in
    test/*|tests/*|spec/*|specs/*|*/test/*|*/tests/*|*/spec/*|*/specs/*|*_test.*|*.test.*|*_spec.*|*.spec.*) ;;
    *) [[ -n "$stem" ]] && changed_stems+=("$stem") ;;
  esac

  if codegate_is_sensitive_path "$path"; then
    codegate_print_path "$path" >>"$sensitive_file"
    sensitive_count=$((sensitive_count + 1))
    path_sensitive=true
  fi
  if codegate_is_generated_or_vendor_path "$path"; then
    codegate_print_path "$path" >>"$generated_file"
    generated_count=$((generated_count + 1))
  fi

  unsupported_reason=''
  if [[ "$mode" == uncommitted ]]; then
    if [[ -L "$path" ]]; then
      unsupported_reason='worktree symbolic link'
    elif [[ -d "$path" ]]; then
      unsupported_reason='directory or nested repository target'
    elif [[ -e "$path" && ! -f "$path" ]]; then
      unsupported_reason='unsupported non-regular worktree node'
    elif git ls-files --stage -- ":(literal)$path" | grep -Eq '^(120000|160000) '; then
      unsupported_reason='index symbolic link or Git link'
    elif [[ -n "$head_revision" ]]; then
      head_tree_mode=$(tree_mode_for_path "$head_revision" "$path")
      case "$head_tree_mode" in
        120000) unsupported_reason='HEAD symbolic link' ;;
        160000) unsupported_reason='HEAD Git link or submodule' ;;
      esac
    fi
  else
    endpoint_tree_mode=$(tree_mode_for_path "$target_head_revision" "$path")
    case "$endpoint_tree_mode" in
      120000) unsupported_reason='endpoint symbolic link' ;;
      160000) unsupported_reason='endpoint Git link or submodule' ;;
    esac
    if [[ -z "$unsupported_reason" && "$target_base_revision" != empty-tree ]]; then
      base_tree_mode=$(tree_mode_for_path "$target_base_revision" "$path")
      case "$base_tree_mode" in
        120000) unsupported_reason='base symbolic link' ;;
        160000) unsupported_reason='base Git link or submodule' ;;
      esac
    fi
  fi
  if [[ -n "$unsupported_reason" ]]; then
    printf '%s: %s\n' "$(printf '%q' "$path")" "$unsupported_reason" >>"$unsupported_file"
    unsupported_count=$((unsupported_count + 1))
    continue
  fi
  [[ "$path_sensitive" == false ]] || continue

  if ((changed_files > max_files || review_input_bytes > max_review_bytes || \
       largest_file_bytes > max_file_bytes)); then
    byte_stats_complete=false
  fi

  if [[ "$byte_stats_complete" == true ]]; then
    if [[ "$mode" == uncommitted ]]; then
      if [[ -n "$head_revision" ]]; then
        record_object_bytes "$head_revision:$path"
      fi
      while IFS=' ' read -r index_mode index_object index_rest; do
        [[ -n "$index_object" ]] && record_object_bytes "$index_object"
      done < <(git ls-files --stage -- ":(literal)$path")

      if ((review_input_bytes > max_review_bytes || largest_file_bytes > max_file_bytes)); then
        byte_stats_complete=false
      elif [[ -f "$path" && ! -L "$path" ]]; then
        worktree_size=$(worktree_file_size "$path")
        if ((worktree_size > max_file_bytes)); then
          # The target is already too large. Avoid hashing the file's contents.
          record_byte_count "$worktree_size"
          byte_stats_complete=false
        else
          worktree_identity=$(git hash-object --no-filters -- "$path")
          record_unique_bytes "$worktree_identity" "$worktree_size"
          if ((review_input_bytes > max_review_bytes)); then
            byte_stats_complete=false
          fi
        fi
      fi
    else
      if [[ "$target_base_revision" != empty-tree ]]; then
        record_object_bytes "$target_base_revision:$path"
      fi
      record_object_bytes "$target_head_revision:$path"
      if ((review_input_bytes > max_review_bytes || largest_file_bytes > max_file_bytes)); then
        byte_stats_complete=false
      fi
    fi
  fi
done <"$paths_z"

if ((sensitive_count > 0 || unsupported_count > 0)); then
  byte_stats_complete=false
fi

preflight_large=false
if ((changed_files > max_files || review_input_bytes > max_review_bytes || \
     largest_file_bytes > max_file_bytes)); then
  preflight_large=true
fi

target_fingerprint=skipped-oversized
if ((sensitive_count > 0)); then
  target_fingerprint=skipped-sensitive
elif ((unsupported_count > 0)); then
  target_fingerprint=skipped-unsupported
elif [[ "$preflight_large" == false ]]; then
  {
    printf 'codegate.target.v1\0%s\0%s\0%s\0' "$mode" "$target_base_revision" "$target_head_revision"
    printf 'classification\0%d\0%d\0%d\0%d\0%d\0' \
      "$changed_files" "$sensitive_count" "$unsupported_count" \
      "$review_input_bytes" "$largest_file_bytes"
    if [[ "$mode" == uncommitted ]]; then
      printf 'status\0'
      cat "$status_z"
      while IFS= read -r -d '' path; do
        printf 'path\0%s\0index\0' "$path"
        git ls-files --stage -z -- ":(literal)$path"
        if [[ -L "$path" ]]; then
          printf 'worktree-symlink\0'
        elif [[ -f "$path" ]]; then
          if [[ -x "$path" ]]; then
            printf 'worktree-file-executable\0'
          else
            printf 'worktree-file\0'
          fi
          git hash-object --no-filters -- "$path"
        elif [[ -d "$path" ]]; then
          printf 'worktree-directory\0'
        else
          printf 'worktree-missing\0'
        fi
      done <"$paths_z"
    fi
  } >"$fingerprint_file"
  target_fingerprint=$(git hash-object --no-filters -- "$fingerprint_file")
fi

repository_state_fingerprint=skipped-unreviewable
if [[ "$preflight_large" == false && "$unsupported_count" == 0 && "$sensitive_count" == 0 ]]; then
  repository_state_fingerprint=$(codegate_repository_state_fingerprint \
    "$repo_root" "$repository_status_z" "$max_file_bytes" "$max_review_bytes")
fi

line_stats_complete=false
added_lines=0
deleted_lines=0
binary_files=0
if [[ "$preflight_large" == false && "$unsupported_count" == 0 && "$sensitive_count" == 0 ]]; then
  case "$mode" in
    uncommitted)
      if [[ -n "$head_revision" ]]; then
        {
          git diff --no-ext-diff --no-textconv --no-renames --cached --numstat "$head_revision" --
          git diff --no-ext-diff --no-textconv --no-renames --numstat --
        } >"$numstat_file"
        {
          printf '%s\n' '[staged: HEAD to index]'
          git diff --no-ext-diff --no-textconv --no-renames --cached --stat "$head_revision" --
          printf '%s\n' '[unstaged: index to worktree]'
          git diff --no-ext-diff --no-textconv --no-renames --stat --
        } >"$diffstat_file"
      else
        {
          git diff --no-ext-diff --no-textconv --no-renames --cached --numstat
          git diff --no-ext-diff --no-textconv --no-renames --numstat
        } >"$numstat_file"
        {
          printf '%s\n' '[staged: empty repository to index]'
          git diff --no-ext-diff --no-textconv --no-renames --cached --stat
          printf '%s\n' '[unstaged: index to worktree]'
          git diff --no-ext-diff --no-textconv --no-renames --stat
        } >"$diffstat_file"
      fi
      while IFS= read -r -d '' path; do
        [[ -f "$path" && ! -L "$path" ]] || continue
        git diff --no-ext-diff --no-textconv --no-index --numstat -- /dev/null "$path" >>"$numstat_file" 2>/dev/null || true
      done <"$untracked_z"
      ;;
    commit)
      if [[ "$target_base_revision" == empty-tree ]]; then
        git show --no-ext-diff --no-textconv --no-renames --root --numstat --format= "$resolved_target" -- >"$numstat_file"
        git show --no-ext-diff --no-textconv --no-renames --root --stat --format= "$resolved_target" -- >"$diffstat_file"
      else
        git diff --no-ext-diff --no-textconv --no-renames --numstat "$target_base_revision" "$resolved_target" -- >"$numstat_file"
        git diff --no-ext-diff --no-textconv --no-renames --stat "$target_base_revision" "$resolved_target" -- >"$diffstat_file"
      fi
      ;;
    base)
      git diff --no-ext-diff --no-textconv --no-renames --numstat "$target_base_revision" "$target_head_revision" -- >"$numstat_file"
      git diff --no-ext-diff --no-textconv --no-renames --stat "$target_base_revision" "$target_head_revision" -- >"$diffstat_file"
      ;;
  esac

  read -r added_lines deleted_lines binary_files <<EOF
$(awk -F '\t' '
  BEGIN { added = 0; deleted = 0; binary = 0 }
  $1 == "-" || $2 == "-" { binary++; next }
  { added += $1; deleted += $2 }
  END { printf "%d %d %d\n", added, deleted, binary }
' "$numstat_file")
EOF
  line_stats_complete=true
fi

LC_ALL=C sort -u "$languages_file" -o "$languages_file"

if [[ "$context_mode" == worktree ]]; then
  while IFS= read -r -d '' path; do
    [[ -e "$path" || -L "$path" ]] && printf '%s\0' "$path" >>"$all_files_z"
  done < <(git ls-files --cached -z)
  git ls-files -z --others --exclude-standard >>"$all_files_z"
else
  git ls-tree -r --name-only -z "$context_revision" -- >"$all_files_z"
fi

while IFS= read -r -d '' path; do
  lower_path=$(printf '%s' "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]')
  base_name=${lower_path##*/}

  if codegate_is_generated_or_vendor_path "$path"; then
    continue
  fi

  case "$base_name" in
    claude.md|agents.md|readme|readme.*|contributing|contributing.*|building|building.*)
      if context_path_is_regular "$path"; then
        codegate_print_path "$path" >>"$guidance_file"
      fi
      ;;
  esac

  case "$lower_path" in
    makefile|*/makefile|cmakelists.txt|*/cmakelists.txt|cmakepresets.json|*/cmakepresets.json|cargo.toml|*/cargo.toml|go.mod|*/go.mod|pyproject.toml|*/pyproject.toml|package.json|*/package.json|build.gradle|*/build.gradle|build.gradle.kts|*/build.gradle.kts|pom.xml|*/pom.xml|package.swift|*/package.swift|.github/workflows/*|.gitlab-ci.yml|*/.gitlab-ci.yml|scripts/build*|scripts/test*|scripts/check*|scripts/lint*|*/scripts/build*|*/scripts/test*|*/scripts/check*|*/scripts/lint*)
      if context_path_is_regular "$path"; then
        codegate_print_path "$path" >>"$validation_file"
      fi
      ;;
  esac

  case "$lower_path" in
    test/*|tests/*|spec/*|specs/*|*/test/*|*/tests/*|*/spec/*|*/specs/*|*_test.*|*.test.*|*_spec.*|*.spec.*)
      relevant=false
      for stem in "${changed_stems[@]}"; do
        if [[ -n "$stem" && "$lower_path" == *"$stem"* ]]; then
          relevant=true
          break
        fi
      done
      if { [[ "$relevant" == true ]] || path_is_changed "$path"; } && \
         context_path_is_regular "$path"; then
        codegate_print_path "$path" >>"$tests_file"
      fi
      ;;
  esac
done <"$all_files_z"

LC_ALL=C sort -u "$guidance_file" -o "$guidance_file"
LC_ALL=C sort -u "$validation_file" -o "$validation_file"
LC_ALL=C sort -u "$tests_file" -o "$tests_file"

changed_lines=$((added_lines + deleted_lines))
large_change=$preflight_large
if ((changed_lines > max_lines)); then
  large_change=true
fi

printf '%s\n' '# CodeGate discovery'
printf '%s\n' 'schema: codegate.discovery.v2'
printf '%s' 'repository_root: '
codegate_print_path "$repo_root"
printf '%s' 'branch: '
codegate_print_path "$branch"
printf 'head: %s\n' "${head_revision:-none}"
printf 'target_type: %s\n' "$mode"
printf 'target_value: %s\n' "$resolved_target"
printf 'target_description: %s\n' "$target_description"
printf 'target_base_revision: %s\n' "$target_base_revision"
printf 'target_head_revision: %s\n' "$target_head_revision"
printf 'context_mode: %s\n' "$context_mode"
printf 'context_revision: %s\n' "$context_revision"
printf 'target_fingerprint: %s\n' "$target_fingerprint"
printf 'repository_state_fingerprint: %s\n' "$repository_state_fingerprint"
printf 'changed_files: %d\n' "$changed_files"
if [[ "$paths_truncated" == true ]]; then
  printf '%s\n' 'changed_files_complete: false'
else
  printf '%s\n' 'changed_files_complete: true'
fi
printf 'added_lines: %d\n' "$added_lines"
printf 'deleted_lines: %d\n' "$deleted_lines"
printf 'binary_files: %d\n' "$binary_files"
printf 'line_stats_complete: %s\n' "$line_stats_complete"
printf 'review_input_bytes: %d\n' "$review_input_bytes"
printf 'largest_file_bytes: %d\n' "$largest_file_bytes"
printf 'byte_stats_complete: %s\n' "$byte_stats_complete"
printf 'large_change: %s\n' "$large_change"
printf 'large_change_limits: %d files, %d changed lines, %d review bytes, or %d bytes in one file\n' "$max_files" "$max_lines" "$max_review_bytes" "$max_file_bytes"
printf 'sensitive_paths: %d\n' "$sensitive_count"
printf 'generated_or_vendor_paths: %d\n' "$generated_count"
printf 'unsupported_special_paths: %d\n' "$unsupported_count"

printf '%s\n' '' '## Changed files'
if [[ "$paths_truncated" == true ]]; then
  printf '(omitted: target contains at least %d changed files and exceeds the %d-file limit)\n' "$changed_files" "$max_files"
elif [[ -s "$status_file" ]]; then
  printf '%s\n' '```text'
  cat "$status_file"
  printf '%s\n' '```'
else
  printf '%s\n' '(none)'
fi

printf '%s\n' '' '## Languages in the change'
if [[ -s "$languages_file" ]]; then
  sed 's/^/- /' "$languages_file"
else
  printf '%s\n' '- Unknown or non-source change'
fi

printf '%s\n' '' '## Applicable project guidance'
if [[ -s "$guidance_file" ]]; then
  awk 'NR <= 40 { print "- " $0 }' "$guidance_file"
else
  printf '%s\n' '- No applicable guidance file discovered in the review context'
fi

printf '%s\n' '' '## Build and validation sources'
if [[ -s "$validation_file" ]]; then
  awk 'NR <= 60 { print "- " $0 }' "$validation_file"
else
  printf '%s\n' '- No build or validation source discovered in the review context'
fi

printf '%s\n' '' '## Related tests'
if [[ -s "$tests_file" ]]; then
  awk 'NR <= 50 { print "- " $0 }' "$tests_file"
else
  printf '%s\n' '- No filename-related tests discovered in the review context; inspect test directories and CI manually'
fi

printf '%s\n' '' '## Diff stat'
if [[ -s "$diffstat_file" ]]; then
  printf '%s\n' '```text'
  cat "$diffstat_file"
  printf '%s\n' '```'
else
  printf '%s\n' '(no tracked diff stat; summary line totals include readable untracked files)'
fi

if [[ -s "$sensitive_file" ]]; then
  printf '%s\n' '' '## Sensitive paths — external review must stop'
  sed 's/^/- /' "$sensitive_file"
fi

if [[ -s "$generated_file" ]]; then
  printf '%s\n' '' '## Generated or vendored paths — verify source-of-truth before reviewing'
  sed 's/^/- /' "$generated_file"
fi

if [[ -s "$unsupported_file" ]]; then
  printf '%s\n' '' '## Unsupported links or nested repositories — external review must stop'
  sed 's/^/- /' "$unsupported_file"
fi
