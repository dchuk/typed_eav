#!/usr/bin/env sh
set -eu

benchmark_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH= cd -- "$benchmark_dir/../.." && pwd)

export BUNDLE_GEMFILE="${BUNDLE_GEMFILE:-$benchmark_dir/Gemfile}"
export BUNDLE_PATH="${BUNDLE_PATH:-$benchmark_dir/vendor/bundle}"

exec bundle exec ruby "$benchmark_dir/run.rb" "$@"
