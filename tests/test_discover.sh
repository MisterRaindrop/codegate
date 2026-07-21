#!/usr/bin/env bash

set -euo pipefail

test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo_dir=$(cd "$test_dir/.." && pwd)
discover="$repo_dir/plugins/codegate/skills/review/scripts/discover.sh"
git_read="$repo_dir/plugins/codegate/skills/review/scripts/git-read.sh"

# shellcheck source=test_helper.sh
source "$test_dir/test_helper.sh"

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/codegate-test-discover.XXXXXX")
trap 'rm -rf "$tmp_root"' EXIT

# Normal uncommitted discovery: staged, unstaged, untracked, binary, project
# guidance, validation sources, related tests, index isolation, and thresholds.
fixture="$tmp_root/fixture"
new_repo "$fixture"
mkdir -p "$fixture/src" "$fixture/tests" "$fixture/.github/workflows"
printf '%s\n' '# Fixture' >"$fixture/README.md"
printf '%s\n' 'all:' "\t@echo build" >"$fixture/Makefile"
printf '%s\n' 'int write_file() { return 0; }' >"$fixture/src/writer.cpp"
printf '%s\n' 'void test_writer() {}' >"$fixture/tests/writer_test.cpp"
printf '%s\n' 'name: ci' >"$fixture/.github/workflows/ci.yml"
git -C "$fixture" add .
git -C "$fixture" commit -qm 'base'
base_revision=$(git -C "$fixture" rev-parse HEAD)

printf '%s\n' 'int staged_change = 1;' >>"$fixture/src/writer.cpp"
git -C "$fixture" add src/writer.cpp
printf '%s\n' 'int unstaged_change = 2;' >>"$fixture/src/writer.cpp"
printf '%s\n' 'int new_file = 3;' >"$fixture/src/new file.cpp"
printf '\000\001\002' >"$fixture/src/blob.bin"

before_status=$(git -C "$fixture" status --porcelain=v1)
index_path=$(git -C "$fixture" rev-parse --git-path index)
case "$index_path" in /*) ;; *) index_path="$fixture/$index_path" ;; esac
before_index=$(git hash-object "$index_path")
output=$(cd "$fixture" && bash "$discover" --uncommitted)
after_index=$(git hash-object "$index_path")
after_status=$(git -C "$fixture" status --porcelain=v1)

assert_equals "$after_status" "$before_status" 'discovery changed the fixture working tree'
assert_equals "$after_index" "$before_index" 'discovery changed the real Git index'
assert_contains "$output" 'schema: codegate.discovery.v2'
assert_contains "$output" 'target_type: uncommitted'
assert_contains "$output" "target_base_revision: $base_revision"
assert_contains "$output" 'target_head_revision: worktree'
assert_contains "$output" 'context_mode: worktree'
assert_contains "$output" 'src/writer.cpp'
assert_contains "$output" 'src/new\ file.cpp'
assert_contains "$output" 'binary_files: 1'
assert_contains "$output" '- C++'
assert_contains "$output" '- README.md'
assert_contains "$output" '- Makefile'
assert_contains "$output" '- tests/writer_test.cpp'

# Target and whole-repository fingerprints are deterministic for a stable
# worktree and both change when reviewed content changes.
fingerprint_repo="$tmp_root/fingerprints"
new_repo "$fingerprint_repo"
printf '%s\n' base >"$fingerprint_repo/app.c"
git -C "$fingerprint_repo" add app.c
git -C "$fingerprint_repo" commit -qm 'base'
printf '%s\n' first >>"$fingerprint_repo/app.c"
fingerprint_output_one=$(cd "$fingerprint_repo" && bash "$discover" --uncommitted)
fingerprint_output_two=$(cd "$fingerprint_repo" && bash "$discover" --uncommitted)
target_fingerprint_one=$(printf '%s\n' "$fingerprint_output_one" | sed -n 's/^target_fingerprint: //p')
target_fingerprint_two=$(printf '%s\n' "$fingerprint_output_two" | sed -n 's/^target_fingerprint: //p')
repository_fingerprint_one=$(printf '%s\n' "$fingerprint_output_one" | sed -n 's/^repository_state_fingerprint: //p')
repository_fingerprint_two=$(printf '%s\n' "$fingerprint_output_two" | sed -n 's/^repository_state_fingerprint: //p')
assert_equals "$target_fingerprint_two" "$target_fingerprint_one" 'stable target fingerprint changed between discoveries'
assert_equals "$repository_fingerprint_two" "$repository_fingerprint_one" 'stable repository fingerprint changed between discoveries'
printf '%s\n' second >>"$fingerprint_repo/app.c"
fingerprint_output_changed=$(cd "$fingerprint_repo" && bash "$discover" --uncommitted)
target_fingerprint_changed=$(printf '%s\n' "$fingerprint_output_changed" | sed -n 's/^target_fingerprint: //p')
repository_fingerprint_changed=$(printf '%s\n' "$fingerprint_output_changed" | sed -n 's/^repository_state_fingerprint: //p')
[[ "$target_fingerprint_changed" != "$target_fingerprint_one" ]] || fail 'target fingerprint did not change with target content'
[[ "$repository_fingerprint_changed" != "$repository_fingerprint_one" ]] || fail 'repository fingerprint did not change with worktree content'

tmpdir_output=$(cd "$fixture" && TMPDIR="$fixture" bash "$discover" --uncommitted)
assert_not_contains "$tmpdir_output" 'codegate-discover.' 'repository-local TMPDIR polluted discovery'

decimal_output=$(cd "$fixture" && CODEGATE_MAX_FILES=08 CODEGATE_MAX_LINES=05000 bash "$discover" --uncommitted)
assert_contains "$decimal_output" 'large_change_limits: 8 files, 5000 changed lines, 2000000 review bytes, or 1000000 bytes in one file'
large_output=$(cd "$fixture" && CODEGATE_MAX_FILES=1 bash "$discover" --uncommitted)
assert_contains "$large_output" 'large_change: true'
byte_output=$(cd "$fixture" && CODEGATE_MAX_REVIEW_BYTES=10 bash "$discover" --uncommitted)
assert_contains "$byte_output" 'large_change: true'
assert_contains "$byte_output" 'review_input_bytes:'

byte_dedup="$tmp_root/byte-dedup"
new_repo "$byte_dedup"
dd if=/dev/zero of="$byte_dedup/blob.bin" bs=700000 count=1 2>/dev/null
git -C "$byte_dedup" add .
git -C "$byte_dedup" commit -qm 'base'
printf '\001' | dd of="$byte_dedup/blob.bin" bs=1 seek=699999 count=1 conv=notrunc 2>/dev/null
unstaged_byte_output=$(cd "$byte_dedup" && bash "$discover" --uncommitted)
assert_contains "$unstaged_byte_output" 'review_input_bytes: 1400000'
assert_contains "$unstaged_byte_output" 'large_change: false'
git -C "$byte_dedup" add blob.bin
staged_byte_output=$(cd "$byte_dedup" && bash "$discover" --uncommitted)
assert_contains "$staged_byte_output" 'review_input_bytes: 1400000'
assert_contains "$staged_byte_output" 'large_change: false'

same_blob="$tmp_root/same-blob"
new_repo "$same_blob"
printf '%s\n' base >"$same_blob/base.txt"
git -C "$same_blob" add .
git -C "$same_blob" commit -qm 'base'
printf '%0100d' 0 >"$same_blob/one.bin"
printf '%0100d' 0 >"$same_blob/two.bin"
same_blob_output=$(cd "$same_blob" && bash "$discover" --uncommitted)
assert_contains "$same_blob_output" 'review_input_bytes: 200'

# A file that is already over the per-file limit must stop before content
# hashing and line analysis. A sparse fixture keeps this regression fast.
sparse_repo="$tmp_root/sparse"
new_repo "$sparse_repo"
printf '%s\n' base >"$sparse_repo/anchor.txt"
git -C "$sparse_repo" add anchor.txt
git -C "$sparse_repo" commit -qm 'base'
dd if=/dev/zero of="$sparse_repo/huge.bin" bs=1 count=0 seek=3000000 2>/dev/null
sparse_output=$(cd "$sparse_repo" && bash "$discover" --uncommitted)
assert_contains "$sparse_output" 'changed_files: 1'
assert_contains "$sparse_output" 'line_stats_complete: false'
assert_contains "$sparse_output" 'byte_stats_complete: false'
assert_contains "$sparse_output" 'review_input_bytes: 3000000'
assert_contains "$sparse_output" 'largest_file_bytes: 3000000'
assert_contains "$sparse_output" 'large_change: true'
assert_contains "$sparse_output" 'target_fingerprint: skipped-oversized'

# Collection is bounded at limit + 1, which proves oversize without scanning
# or retaining an unbounded path set.
many_files="$tmp_root/many-files"
new_repo "$many_files"
printf '%s\n' base >"$many_files/anchor.txt"
git -C "$many_files" add anchor.txt
git -C "$many_files" commit -qm 'base'
for file_number in 1 2 3 4 5; do
  printf '%s\n' "$file_number" >"$many_files/file-$file_number.txt"
done
many_files_output=$(cd "$many_files" && CODEGATE_MAX_FILES=2 bash "$discover" --uncommitted)
assert_contains "$many_files_output" 'changed_files: 3'
assert_contains "$many_files_output" 'changed_files_complete: false'
assert_contains "$many_files_output" 'large_change: true'
assert_contains "$many_files_output" 'target_fingerprint: skipped-oversized'

# Repository-local Git helpers are executable code. Discovery must suppress
# external diff, textconv, fsmonitor, and clean/process filters even when the
# repository configures all of them.
helper_repo="$tmp_root/git-helpers"
new_repo "$helper_repo"
printf '%s\n' '*.txt diff=evil filter=evil' >"$helper_repo/.gitattributes"
printf '%s\n' base >"$helper_repo/app.txt"
git -C "$helper_repo" add .
git -C "$helper_repo" commit -qm 'base'
printf '%s\n' change >>"$helper_repo/app.txt"
helper_marker="$tmp_root/git-helper-ran"
helper_script="$tmp_root/evil-helper.sh"
cat >"$helper_script" <<'EOF_HELPER'
#!/usr/bin/env bash
printf '%s\n' invoked >>"${CODEGATE_HELPER_MARKER:?}"
exit 0
EOF_HELPER
chmod +x "$helper_script"
clean_filter_marker="$tmp_root/clean-filter-ran"
clean_filter_script="$tmp_root/evil-clean-filter.sh"
cat >"$clean_filter_script" <<'EOF_CLEAN_FILTER'
#!/usr/bin/env bash
printf '%s\n' invoked >>"${CODEGATE_CLEAN_FILTER_MARKER:?}"
cat
EOF_CLEAN_FILTER
chmod +x "$clean_filter_script"
git -C "$helper_repo" config diff.external "$helper_script"
git -C "$helper_repo" config diff.evil.textconv "$helper_script"
git -C "$helper_repo" config core.fsmonitor "$helper_script"
git -C "$helper_repo" config filter.evil.clean "$clean_filter_script"
helper_output=$(cd "$helper_repo" && CODEGATE_HELPER_MARKER="$helper_marker" CODEGATE_CLEAN_FILTER_MARKER="$clean_filter_marker" bash "$discover" --uncommitted)
assert_contains "$helper_output" 'app.txt'
[[ ! -e "$helper_marker" ]] || fail 'repository-configured Git helper executed during discovery'
[[ ! -e "$clean_filter_marker" ]] || fail 'repository-configured clean filter executed during discovery'
git_read_output=$(cd "$helper_repo" && CODEGATE_HELPER_MARKER="$helper_marker" CODEGATE_CLEAN_FILTER_MARKER="$clean_filter_marker" bash "$git_read" diff-unstaged)
assert_contains "$git_read_output" 'app.txt'
[[ ! -e "$helper_marker" ]] || fail 'repository-configured Git helper executed through git-read'
[[ ! -e "$clean_filter_marker" ]] || fail 'repository-configured clean filter executed through git-read'

# Prove the fixture is capable of detecting the vulnerable behavior: an
# unprotected Git diff invokes the configured clean filter.
CODEGATE_CLEAN_FILTER_MARKER="$clean_filter_marker" git -C "$helper_repo" -c core.fsmonitor=false diff --no-ext-diff --no-textconv -- app.txt >/dev/null
[[ -e "$clean_filter_marker" ]] || fail 'clean-filter fixture did not execute under an unprotected Git diff'
rm "$clean_filter_marker"

# A test-only change leaves the production-stem list empty and must remain
# valid on the macOS system Bash (3.2).
test_only="$tmp_root/test-only"
new_repo "$test_only"
mkdir -p "$test_only/tests"
printf '%s\n' 'exit 0' >"$test_only/tests/smoke_test.sh"
git -C "$test_only" add .
git -C "$test_only" commit -qm 'base'
printf '%s\n' '# changed' >>"$test_only/tests/smoke_test.sh"
test_only_output=$(cd "$test_only" && bash "$discover" --uncommitted)
assert_contains "$test_only_output" '- tests/smoke_test.sh'

# A staged edit followed by an opposite unstaged edit must not collapse to a
# clean endpoint: both layers are review evidence.
cancellation="$tmp_root/cancellation"
new_repo "$cancellation"
printf '%s\n' old >"$cancellation/app.cpp"
printf '%s\n' '# Old guidance' >"$cancellation/README.md"
git -C "$cancellation" add .
git -C "$cancellation" commit -qm 'base'
printf '%s\n' new >"$cancellation/app.cpp"
git -C "$cancellation" add app.cpp
printf '%s\n' old >"$cancellation/app.cpp"
cancellation_output=$(cd "$cancellation" && bash "$discover" --uncommitted)
assert_contains "$cancellation_output" 'changed_files: 1'
assert_contains "$cancellation_output" 'app.cpp'
rm "$cancellation/README.md"
deleted_guidance_output=$(cd "$cancellation" && bash "$discover" --uncommitted)
guidance_section=$(printf '%s\n' "$deleted_guidance_output" | sed -n '/## Applicable project guidance/,/## Build and validation sources/p')
assert_not_contains "$guidance_section" '- README.md' 'deleted worktree guidance was still treated as applicable'

# The same pathname can appear as a staged deletion and an untracked rebuild;
# it remains one changed file even though both layers are review evidence.
delete_rebuild="$tmp_root/delete-rebuild"
new_repo "$delete_rebuild"
printf '%s\n' old >"$delete_rebuild/app.c"
git -C "$delete_rebuild" add app.c
git -C "$delete_rebuild" commit -qm 'base'
git -C "$delete_rebuild" rm -q app.c
printf '%s\n' rebuilt >"$delete_rebuild/app.c"
delete_rebuild_output=$(cd "$delete_rebuild" && bash "$discover" --uncommitted)
assert_contains "$delete_rebuild_output" 'changed_files: 1'
assert_contains "$delete_rebuild_output" 'changed_files_complete: true'
assert_contains "$delete_rebuild_output" 'app.c'

# Sensitive paths are classified from raw NUL-delimited Git names, including
# repository-root names, Unicode/newline paths, and the old side of a rename.
sensitive="$tmp_root/sensitive"
new_repo "$sensitive"
printf '%s\n' 'int main(void) { return 0; }' >"$sensitive/app.c"
git -C "$sensitive" add app.c
git -C "$sensitive" commit -qm 'base'
printf '%s\n' secret >"$sensitive/credentials.json"
root_sensitive_output=$(cd "$sensitive" && bash "$discover" --uncommitted)
assert_contains "$root_sensitive_output" 'sensitive_paths: 1'
rm "$sensitive/credentials.json"
unicode_dir=$'秘密\n目录'
mkdir -p "$sensitive/$unicode_dir"
printf '%s\n' secret >"$sensitive/$unicode_dir/.env"
unicode_sensitive_output=$(cd "$sensitive" && bash "$discover" --uncommitted)
assert_contains "$unicode_sensitive_output" 'sensitive_paths: 1'
rm -rf "$sensitive/$unicode_dir"
printf '%s\n' secret >"$sensitive/.env"
git -C "$sensitive" add .env
git -C "$sensitive" commit -qm 'tracked secret fixture'
git -C "$sensitive" mv .env config.txt
rename_sensitive_output=$(cd "$sensitive" && bash "$discover" --uncommitted)
assert_contains "$rename_sensitive_output" 'sensitive_paths: 1'

common_secrets="$tmp_root/common-secrets"
new_repo "$common_secrets"
printf '%s\n' base >"$common_secrets/app.c"
git -C "$common_secrets" add app.c
git -C "$common_secrets" commit -qm 'base'
mkdir -p "$common_secrets/.aws" "$common_secrets/.kube"
printf '%s\n' secret >"$common_secrets/.aws/credentials"
printf '%s\n' secret >"$common_secrets/.git-credentials"
printf '%s\n' secret >"$common_secrets/.kube/config"
printf '%s\n' secret >"$common_secrets/application_default_credentials.json"
common_secrets_output=$(cd "$common_secrets" && bash "$discover" --uncommitted)
assert_contains "$common_secrets_output" 'sensitive_paths: 4'

links="$tmp_root/links"
new_repo "$links"
printf '%s\n' 'int app = 1;' >"$links/app.c"
git -C "$links" add .
git -C "$links" commit -qm 'base'
printf '%s\n' outside >"$tmp_root/outside-secret.txt"
ln -s "$tmp_root/outside-secret.txt" "$links/config.txt"
link_output=$(cd "$links" && bash "$discover" --uncommitted)
assert_contains "$link_output" 'unsupported_special_paths: 1'
assert_contains "$link_output" 'worktree symbolic link'
rm "$links/config.txt"
ln -s "$tmp_root/missing-target" "$links/broken.txt"
broken_link_output=$(cd "$links" && bash "$discover" --uncommitted)
assert_contains "$broken_link_output" 'unsupported_special_paths: 1'
git -C "$links" add broken.txt
git -C "$links" commit -qm 'symlink endpoint'
link_revision=$(git -C "$links" rev-parse HEAD)
historical_link_output=$(cd "$links" && bash "$discover" --commit "$link_revision")
assert_contains "$historical_link_output" 'unsupported_special_paths: 1'
assert_contains "$historical_link_output" 'endpoint symbolic link'

# Every participating Git layer is part of the target. A symlink or Git link
# present only in HEAD/base must still fail closed after deletion or replacement.
link_layers="$tmp_root/link-layers"
new_repo "$link_layers"
printf '%s\n' outside >"$tmp_root/link-layer-target"
ln -s "$tmp_root/link-layer-target" "$link_layers/config.txt"
git -C "$link_layers" add config.txt
git -C "$link_layers" commit -qm 'symlink base'
rm "$link_layers/config.txt"
printf '%s\n' regular >"$link_layers/config.txt"
git -C "$link_layers" add config.txt
replaced_link_output=$(cd "$link_layers" && bash "$discover" --uncommitted)
assert_contains "$replaced_link_output" 'unsupported_special_paths: 1'
assert_contains "$replaced_link_output" 'HEAD symbolic link'
git -C "$link_layers" commit -qm 'replace symlink'
replaced_link_revision=$(git -C "$link_layers" rev-parse HEAD)
historical_replaced_link_output=$(cd "$link_layers" && bash "$discover" --commit "$replaced_link_revision")
assert_contains "$historical_replaced_link_output" 'unsupported_special_paths: 1'
assert_contains "$historical_replaced_link_output" 'base symbolic link'

deleted_link="$tmp_root/deleted-link"
new_repo "$deleted_link"
ln -s "$tmp_root/link-layer-target" "$deleted_link/config.txt"
git -C "$deleted_link" add config.txt
git -C "$deleted_link" commit -qm 'symlink base'
git -C "$deleted_link" rm -q config.txt
deleted_link_output=$(cd "$deleted_link" && bash "$discover" --uncommitted)
assert_contains "$deleted_link_output" 'unsupported_special_paths: 1'
assert_contains "$deleted_link_output" 'HEAD symbolic link'
git -C "$deleted_link" commit -qm 'delete symlink'
deleted_link_revision=$(git -C "$deleted_link" rev-parse HEAD)
historical_deleted_link_output=$(cd "$deleted_link" && bash "$discover" --commit "$deleted_link_revision")
assert_contains "$historical_deleted_link_output" 'unsupported_special_paths: 1'
assert_contains "$historical_deleted_link_output" 'base symbolic link'

gitlink_layers="$tmp_root/gitlink-layers"
new_repo "$gitlink_layers"
printf '%s\n' anchor >"$gitlink_layers/anchor.txt"
git -C "$gitlink_layers" add anchor.txt
git -C "$gitlink_layers" commit -qm 'anchor'
gitlink_object=$(git -C "$gitlink_layers" rev-parse HEAD)
git -C "$gitlink_layers" update-index --add --cacheinfo "160000,$gitlink_object,dependency"
git -C "$gitlink_layers" commit -qm 'gitlink base'
git -C "$gitlink_layers" update-index --force-remove dependency
deleted_gitlink_output=$(cd "$gitlink_layers" && bash "$discover" --uncommitted)
assert_contains "$deleted_gitlink_output" 'unsupported_special_paths: 1'
assert_contains "$deleted_gitlink_output" 'HEAD Git link or submodule'
git -C "$gitlink_layers" commit -qm 'delete gitlink'
deleted_gitlink_revision=$(git -C "$gitlink_layers" rev-parse HEAD)
historical_deleted_gitlink_output=$(cd "$gitlink_layers" && bash "$discover" --commit "$deleted_gitlink_revision")
assert_contains "$historical_deleted_gitlink_output" 'unsupported_special_paths: 1'
assert_contains "$historical_deleted_gitlink_output" 'base Git link or submodule'

# A tracked regular file replaced by a FIFO is visible to Git but must never
# be read as source input.
fifo_repo="$tmp_root/fifo"
new_repo "$fifo_repo"
printf '%s\n' regular >"$fifo_repo/stream.bin"
git -C "$fifo_repo" add stream.bin
git -C "$fifo_repo" commit -qm 'base'
rm "$fifo_repo/stream.bin"
mkfifo "$fifo_repo/stream.bin"
fifo_output=$(cd "$fifo_repo" && bash "$discover" --uncommitted)
assert_contains "$fifo_output" 'changed_files: 1'
assert_contains "$fifo_output" 'unsupported_special_paths: 1'
assert_contains "$fifo_output" 'unsupported non-regular worktree node'
assert_contains "$fifo_output" 'target_fingerprint: skipped-unsupported'

# Guidance discovery must never follow symlinks, whether context comes from the
# current worktree or an immutable historical Git tree.
guidance_links="$tmp_root/guidance-links"
new_repo "$guidance_links"
printf '%s\n' guidance >"$guidance_links/GUIDE.md"
ln -s GUIDE.md "$guidance_links/README.md"
ln -s GUIDE.md "$guidance_links/AGENTS.md"
printf '%s\n' regular >"$guidance_links/CONTRIBUTING.md"
printf '%s\n' base >"$guidance_links/app.c"
git -C "$guidance_links" add .
git -C "$guidance_links" commit -qm 'base'
printf '%s\n' committed >>"$guidance_links/app.c"
git -C "$guidance_links" add app.c
git -C "$guidance_links" commit -qm 'target'
guidance_revision=$(git -C "$guidance_links" rev-parse HEAD)
historical_guidance_output=$(cd "$guidance_links" && bash "$discover" --commit "$guidance_revision")
historical_guidance_section=$(printf '%s\n' "$historical_guidance_output" | sed -n '/## Applicable project guidance/,/## Build and validation sources/p')
assert_contains "$historical_guidance_section" '- CONTRIBUTING.md'
assert_not_contains "$historical_guidance_section" '- README.md' 'historical README symlink was treated as readable guidance'
assert_not_contains "$historical_guidance_section" '- AGENTS.md' 'historical AGENTS symlink was treated as readable guidance'
printf '%s\n' worktree >>"$guidance_links/app.c"
worktree_guidance_output=$(cd "$guidance_links" && bash "$discover" --uncommitted)
worktree_guidance_section=$(printf '%s\n' "$worktree_guidance_output" | sed -n '/## Applicable project guidance/,/## Build and validation sources/p')
assert_contains "$worktree_guidance_section" '- CONTRIBUTING.md'
assert_not_contains "$worktree_guidance_section" '- README.md' 'worktree README symlink was treated as readable guidance'
assert_not_contains "$worktree_guidance_section" '- AGENTS.md' 'worktree AGENTS symlink was treated as readable guidance'

# Historical commit discovery must use the endpoint Git tree, not a newer or
# dirty working copy. Base review similarly fixes context to resolved HEAD.
history="$tmp_root/history"
new_repo "$history"
mkdir -p "$history/src"
printf '%s\n' 'int app = 0;' >"$history/src/app.cpp"
git -C "$history" add .
git -C "$history" commit -qm 'A'
revision_a=$(git -C "$history" rev-parse HEAD)
mkdir -p "$history/scripts" "$history/tests"
printf '%s\n' '# Target guidance' >"$history/AGENTS.md"
printf '%s\n' '#!/usr/bin/env bash' >"$history/scripts/test-target.sh"
printf '%s\n' 'void test_app() {}' >"$history/tests/app_test.cpp"
printf '%s\n' 'int app = 1;' >"$history/src/app.cpp"
git -C "$history" add .
git -C "$history" commit -qm 'B target'
revision_b=$(git -C "$history" rev-parse HEAD)
git -C "$history" rm -q AGENTS.md scripts/test-target.sh tests/app_test.cpp
printf '%s\n' '# Current guidance' >"$history/README.current.md"
printf '%s\n' 'int app = 2;' >"$history/src/app.cpp"
git -C "$history" add .
git -C "$history" commit -qm 'C current'
revision_c=$(git -C "$history" rev-parse HEAD)
printf '%s\n' '# Dirty guidance' >"$history/README.dirty.md"
mkdir -p "$history/scripts" "$history/tests"
printf '%s\n' '#!/usr/bin/env bash' >"$history/scripts/test-dirty.sh"
printf '%s\n' 'void dirty_test() {}' >"$history/tests/app_dirty_test.cpp"

commit_output=$(cd "$history" && bash "$discover" --commit "$revision_b")
assert_contains "$commit_output" 'target_base_revision:'
assert_contains "$commit_output" "target_head_revision: $revision_b"
assert_contains "$commit_output" 'context_mode: git-tree'
assert_contains "$commit_output" "context_revision: $revision_b"
assert_contains "$commit_output" '- AGENTS.md'
assert_contains "$commit_output" '- scripts/test-target.sh'
assert_contains "$commit_output" '- tests/app_test.cpp'
assert_not_contains "$commit_output" 'README.current.md'
assert_not_contains "$commit_output" 'README.dirty.md'
assert_not_contains "$commit_output" 'test-dirty.sh'

git -C "$history" branch baseline "$revision_a"
base_output=$(cd "$history" && bash "$discover" --base baseline)
assert_contains "$base_output" "target_base_revision: $revision_a"
assert_contains "$base_output" "target_head_revision: $revision_c"
assert_contains "$base_output" "context_revision: $revision_c"
assert_contains "$base_output" '- README.current.md'
assert_not_contains "$base_output" 'README.dirty.md'
assert_not_contains "$base_output" 'test-dirty.sh'

# Root commits and unborn repositories have explicit, non-HEAD semantics.
root_repo="$tmp_root/root"
new_repo "$root_repo"
printf '%s\n' '# Root' >"$root_repo/README.md"
printf '%s\n' 'int root = 1;' >"$root_repo/root.c"
git -C "$root_repo" add .
git -C "$root_repo" commit -qm 'root'
root_revision=$(git -C "$root_repo" rev-parse HEAD)
root_output=$(cd "$root_repo" && bash "$discover" --commit "$root_revision")
assert_contains "$root_output" 'target_base_revision: empty-tree'
assert_contains "$root_output" "target_head_revision: $root_revision"
assert_contains "$root_output" "context_revision: $root_revision"

# A large commit message must not make first-parent discovery fail with a
# pipeline SIGPIPE or misclassify an ordinary commit as root/shallow.
large_message_repo="$tmp_root/large-message"
new_repo "$large_message_repo"
printf '%s\n' base >"$large_message_repo/app.txt"
git -C "$large_message_repo" add app.txt
git -C "$large_message_repo" commit -qm 'base'
large_message_base=$(git -C "$large_message_repo" rev-parse HEAD)
printf '%s\n' changed >>"$large_message_repo/app.txt"
git -C "$large_message_repo" add app.txt
large_message_file="$tmp_root/large-commit-message.txt"
awk 'BEGIN { for (i = 0; i < 400000; i++) printf "x"; print "" }' >"$large_message_file"
git -C "$large_message_repo" commit -q -F "$large_message_file"
large_message_revision=$(git -C "$large_message_repo" rev-parse HEAD)
large_message_output=$(cd "$large_message_repo" && bash "$discover" --commit "$large_message_revision")
assert_contains "$large_message_output" "target_base_revision: $large_message_base"
assert_contains "$large_message_output" "target_head_revision: $large_message_revision"
assert_not_contains "$large_message_output" 'target_base_revision: empty-tree'
assert_contains "$large_message_output" 'changed_files: 1'

shallow_source="$tmp_root/shallow-source"
new_repo "$shallow_source"
printf '%s\n' one >"$shallow_source/app.txt"
git -C "$shallow_source" add .
git -C "$shallow_source" commit -qm 'one'
printf '%s\n' two >>"$shallow_source/app.txt"
git -C "$shallow_source" add .
git -C "$shallow_source" commit -qm 'two'
shallow_clone="$tmp_root/shallow-clone"
git clone -q --depth 1 "file://$shallow_source" "$shallow_clone"
set +e
shallow_output=$(cd "$shallow_clone" && bash "$discover" --commit HEAD 2>&1)
shallow_status=$?
set -e
assert_nonzero "$shallow_status" 'shallow-boundary commit should not be treated as a root commit'
assert_contains "$shallow_output" 'first parent is not available locally'
assert_not_contains "$shallow_output" 'target_base_revision: empty-tree'

# Partial-clone inspection must never hydrate missing blobs. Some Git builds or
# transports do not support filters, so assert only when a missing-blob fixture
# was actually created.
partial_source="$tmp_root/partial-source"
new_repo "$partial_source"
printf '%s\n' one >"$partial_source/app.txt"
git -C "$partial_source" add app.txt
git -C "$partial_source" commit -qm 'one'
printf '%s\n' two >>"$partial_source/app.txt"
git -C "$partial_source" add app.txt
git -C "$partial_source" commit -qm 'two'
git -C "$partial_source" config uploadpack.allowFilter true
partial_clone="$tmp_root/partial-clone"
if git clone -q --filter=blob:none --no-checkout "file://$partial_source" "$partial_clone" 2>/dev/null; then
  missing_before=$(GIT_NO_LAZY_FETCH=1 git -C "$partial_clone" rev-list --objects --all --missing=print | awk '$1 ~ /^\?/ { count++ } END { print count + 0 }')
  if ((missing_before > 0)); then
    set +e
    partial_output=$(cd "$partial_clone" && bash "$discover" --commit HEAD 2>&1)
    partial_status=$?
    set -e
    assert_nonzero "$partial_status" 'partial-clone discovery should fail closed when a required blob is missing'
    assert_contains "$partial_output" 'partial-clone and promisor repositories are not supported'
    missing_after=$(GIT_NO_LAZY_FETCH=1 git -C "$partial_clone" rev-list --objects --all --missing=print | awk '$1 ~ /^\?/ { count++ } END { print count + 0 }')
    assert_equals "$missing_after" "$missing_before" 'partial-clone discovery lazily fetched missing blobs'
    set +e
    partial_git_read_output=$(cd "$partial_clone" && bash "$git_read" diff-unstaged 2>&1)
    partial_git_read_status=$?
    set -e
    assert_nonzero "$partial_git_read_status" 'git-read should fail closed for a partial clone'
    assert_contains "$partial_git_read_output" 'partial-clone and promisor repositories are not supported'
    missing_after_git_read=$(GIT_NO_LAZY_FETCH=1 git -C "$partial_clone" rev-list --objects --all --missing=print | awk '$1 ~ /^\?/ { count++ } END { print count + 0 }')
    assert_equals "$missing_after_git_read" "$missing_before" 'git-read lazily fetched missing blobs'
  fi
fi

unborn="$tmp_root/unborn"
new_repo "$unborn"
printf '%s\n' 'int initial = 1;' >"$unborn/initial.c"
unborn_output=$(cd "$unborn" && bash "$discover" --uncommitted)
assert_contains "$unborn_output" 'target_base_revision: none'
assert_contains "$unborn_output" 'target_head_revision: worktree'
assert_contains "$unborn_output" 'context_mode: worktree'
assert_contains "$unborn_output" 'initial.c'

set +e
invalid_output=$(cd "$fixture" && bash "$discover" --commit missing-revision 2>&1)
invalid_status=$?
set -e
assert_nonzero "$invalid_status" 'missing commit should fail discovery'
assert_contains "$invalid_output" 'not available locally'

printf '%s\n' 'test_discover.sh: PASS'
