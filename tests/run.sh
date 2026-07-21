#!/usr/bin/env bash

set -euo pipefail

test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

bash "$test_dir/test_discover.sh"
bash "$test_dir/test_codex_review.sh"

printf '%s\n' 'All CodeGate tests passed.'
