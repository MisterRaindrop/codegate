#!/usr/bin/env bash

# Shared path policy for CodeGate's deterministic scripts. Keep this file free
# of side effects so sourcing it never changes the repository under review.

codegate_is_sensitive_path() {
  local path
  path=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')

  case "$path" in
    .env.example|*/.env.example|.env.sample|*/.env.sample|.env.template|*/.env.template|id_rsa.pub|*/id_rsa.pub|id_ed25519.pub|*/id_ed25519.pub)
      return 1
      ;;
    .env|*/.env|.env.*|*/.env.*|.envrc|*/.envrc|.npmrc|*/.npmrc|.pypirc|*/.pypirc|.netrc|*/.netrc|.git-credentials|*/.git-credentials|.aws/credentials|*/.aws/credentials|.kube/config|*/.kube/config|.docker/config.json|*/.docker/config.json|.config/gh/hosts.yml|*/.config/gh/hosts.yml|.terraformrc|*/.terraformrc|.terraform.d/credentials.tfrc.json|*/.terraform.d/credentials.tfrc.json|application_default_credentials.json|*/application_default_credentials.json|*.pem|*.p12|*.pfx|*.key|*.jks|*.keystore|*.kdbx|*.tfvars|*.tfvars.json|id_rsa|*/id_rsa|id_rsa.*|*/id_rsa.*|id_ed25519|*/id_ed25519|id_ed25519.*|*/id_ed25519.*|credentials.json|*/credentials.json|credentials.yml|*/credentials.yml|credentials.yaml|*/credentials.yaml|secrets.json|*/secrets.json|secrets.yml|*/secrets.yml|secrets.yaml|*/secrets.yaml|service-account.json|*/service-account.json|service_account.json|*/service_account.json)
      return 0
      ;;
  esac
  return 1
}

codegate_is_generated_or_vendor_path() {
  local path
  path=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')

  case "$path" in
    node_modules/*|*/node_modules/*|vendor/*|*/vendor/*|third_party/*|*/third_party/*|build/*|*/build/*|dist/*|*/dist/*|generated/*|*/generated/*|*.min.js|*.min.css)
      return 0
      ;;
  esac
  return 1
}

codegate_print_path() {
  printf '%q\n' "$1"
}

# Disable every configured clean/smudge/process filter by overriding its exact
# Git config key in the current process. Read-only diff commands can otherwise
# execute repository or user filter programs through .gitattributes.
codegate_disable_git_filters() {
  local config_key config_value config_count seen_key
  local seen_filter_keys

  config_count=1
  seen_filter_keys=('')
  while IFS= read -r config_key; do
    case "$config_key" in
      filter.*.clean|filter.*.smudge|filter.*.process|filter.*.required) ;;
      *) continue ;;
    esac
    for seen_key in "${seen_filter_keys[@]}"; do
      [[ "$seen_key" == "$config_key" ]] && continue 2
    done
    seen_filter_keys+=("$config_key")
    case "$config_key" in
      *.required) config_value=false ;;
      *) config_value='' ;;
    esac
    export "GIT_CONFIG_KEY_${config_count}=$config_key"
    export "GIT_CONFIG_VALUE_${config_count}=$config_value"
    config_count=$((config_count + 1))
  done < <(git config --name-only --get-regexp '^filter\..*\.(clean|smudge|process|required)$' 2>/dev/null || true)
  export GIT_CONFIG_COUNT=$config_count
}

# Partial clones can make ordinary read commands fetch missing objects and
# write them into the object database. CodeGate v1 fails closed for every
# promisor repository rather than relying on Git-version-specific lazy-fetch
# controls.
codegate_is_promisor_repository() {
  local config_key config_value

  if git config --get extensions.partialclone >/dev/null 2>&1; then
    return 0
  fi
  if git config --get-regexp '^remote\..*\.partialclonefilter$' >/dev/null 2>&1; then
    return 0
  fi
  while read -r config_key config_value; do
    [[ "$config_value" == true ]] && return 0
  done < <(git config --bool --get-regexp '^remote\..*\.promisor$' 2>/dev/null || true)
  return 1
}

codegate_index_state_fingerprint() {
  local index_path=$1
  local index_dir shared_index

  index_dir=${index_path%/*}
  {
    if [[ -f "$index_path" ]]; then
      printf 'index\0'
      git hash-object --no-filters -- "$index_path"
    else
      printf 'index-missing\0'
    fi
    for shared_index in "$index_dir"/sharedindex.*; do
      [[ -f "$shared_index" ]] || continue
      printf 'shared\0%s\0' "${shared_index##*/}"
      git hash-object --no-filters -- "$shared_index"
    done
  } | git hash-object --no-filters --stdin
}

codegate_file_size() {
  local path=$1
  local size

  if size=$(stat -f %z -- "$path" 2>/dev/null); then
    :
  elif size=$(stat -c %s -- "$path" 2>/dev/null); then
    :
  else
    size=''
  fi
  case "$size" in
    ''|*[!0-9]*) size=$(wc -c <"$path" | tr -d ' ') ;;
  esac
  printf '%s\n' "$size"
}

codegate_file_metadata() {
  local path=$1
  local metadata

  if metadata=$(stat -f '%HT:%z:%m:%c:%i:%Lp' -- "$path" 2>/dev/null); then
    :
  elif metadata=$(stat -c '%F:%s:%Y:%Z:%i:%a' -- "$path" 2>/dev/null); then
    :
  else
    metadata=''
  fi
  printf '%s\n' "${metadata:-metadata-unavailable}"
}

# Fingerprint current non-ignored Git state without reading unbounded content.
# Small changed files are content-hashed; oversized files use lstat metadata.
codegate_repository_state_fingerprint() {
  local repo_root=$1
  local status_file=$2
  local max_file_bytes=$3
  local max_total_bytes=$4

  (
    local git_dir index_path head path record size hashed_bytes link_hash
    unset GIT_INDEX_FILE
    cd "$repo_root" || exit 1
    git_dir=$(git rev-parse --absolute-git-dir) || exit 1
    index_path="$git_dir/index"
    head=$(git rev-parse --verify HEAD 2>/dev/null || printf 'none')
    git status --porcelain=v1 -z --untracked-files=all --no-renames >"$status_file"
    hashed_bytes=0

    {
      printf 'codegate.repository-state.v1\0head\0%s\0index\0' "$head"
      codegate_index_state_fingerprint "$index_path"
      printf 'status\0'
      cat "$status_file"
      while IFS= read -r -d '' record; do
        path=${record:3}
        printf 'path\0%s\0' "$path"
        if [[ -L "$path" ]]; then
          printf 'symlink\0'
          link_hash=$(readlink "$path" 2>/dev/null | git hash-object --no-filters --stdin || true)
          printf '%s\0' "${link_hash:-unreadable}"
        elif [[ -f "$path" ]]; then
          size=$(codegate_file_size "$path")
          if [[ -x "$path" ]]; then
            printf 'file-executable\0%s\0' "$size"
          else
            printf 'file\0%s\0' "$size"
          fi
          if ((size <= max_file_bytes && hashed_bytes + size <= max_total_bytes)); then
            git hash-object --no-filters -- "$path"
            hashed_bytes=$((hashed_bytes + size))
          else
            printf 'metadata\0'
            codegate_file_metadata "$path"
          fi
        elif [[ -e "$path" ]]; then
          printf 'non-regular\0'
          codegate_file_metadata "$path"
        else
          printf 'missing\0'
        fi
      done <"$status_file"
    } | git hash-object --no-filters --stdin
  )
}

codegate_use_temporary_index() {
  local destination_dir=$1
  local index_path index_dir shared_index

  index_path=$(git rev-parse --git-path index)
  case "$index_path" in
    /*) ;;
    *) index_path="$(git rev-parse --show-toplevel)/$index_path" ;;
  esac

  index_dir=${index_path%/*}
  if [[ -f "$index_path" ]]; then
    cp "$index_path" "$destination_dir/index"
  fi
  for shared_index in "$index_dir"/sharedindex.*; do
    [[ -f "$shared_index" ]] || continue
    cp "$shared_index" "$destination_dir/${shared_index##*/}"
  done

  export GIT_INDEX_FILE="$destination_dir/index"
}

codegate_safe_tmp_parent() {
  local repo_root=$1
  local candidate
  local candidate_real repo_real

  repo_real=$(cd "$repo_root" && pwd -P)
  for candidate in "${TMPDIR:-}" /tmp /var/tmp; do
    [[ -n "$candidate" && -d "$candidate" && -w "$candidate" ]] || continue
    candidate_real=$(cd "$candidate" 2>/dev/null && pwd -P) || continue
    case "$candidate_real/" in
      "$repo_real/"*) continue ;;
    esac
    printf '%s\n' "$candidate_real"
    return 0
  done
  return 1
}

# Print the first parent object ID. Return 1 for a true root commit and 2 when
# the commit records a parent that is not available in the local object store
# (for example, at a shallow-clone boundary).
codegate_first_parent() {
  local commit=$1
  local parent

  parent=$(git cat-file -p "$commit" | awk '
    BEGIN { in_headers = 1; found = 0 }
    in_headers && /^$/ { in_headers = 0; next }
    in_headers && !found && $1 == "parent" { print $2; found = 1 }
  ') || return 2
  [[ -n "$parent" ]] || return 1
  git cat-file -e "${parent}^{commit}" 2>/dev/null || return 2
  printf '%s\n' "$parent"
}
