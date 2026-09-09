#!/usr/bin/env sh
set -eu

benchmark_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project="typed-eav-comparison-$$"
compose() { docker compose -p "$project" -f "$benchmark_dir/compose.yaml" "$@"; }
cleanup() { compose down --volumes --remove-orphans; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$benchmark_dir/results"
compose run --build --rm benchmark "$@"
