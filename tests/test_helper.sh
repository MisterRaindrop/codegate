#!/usr/bin/env bash

set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local haystack=$1
  local needle=$2
  local message=${3:-"expected output to contain: $needle"}

  [[ "$haystack" == *"$needle"* ]] || fail "$message"
}

assert_file_contains() {
  local path=$1
  local needle=$2
  grep -Fq -- "$needle" "$path" || fail "expected $path to contain: $needle"
}

assert_not_contains() {
  local haystack=$1
  local needle=$2
  local message=${3:-"expected output not to contain: $needle"}

  [[ "$haystack" != *"$needle"* ]] || fail "$message"
}

assert_file_not_contains() {
  local path=$1
  local needle=$2
  ! grep -Fq -- "$needle" "$path" || fail "expected $path not to contain: $needle"
}

assert_equals() {
  local actual=$1
  local expected=$2
  local message=${3:-"expected '$expected', got '$actual'"}

  [[ "$actual" == "$expected" ]] || fail "$message"
}

assert_nonzero() {
  local status=$1
  local message=$2
  ((status != 0)) || fail "$message"
}

new_repo() {
  local path=$1
  mkdir -p "$path"
  git -C "$path" init -q
  git -C "$path" checkout -q -b main
  git -C "$path" config user.name 'CodeGate Tests'
  git -C "$path" config user.email 'codegate-tests@example.invalid'
}
