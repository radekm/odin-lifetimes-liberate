#!/usr/bin/env bash
# Usage: ./build.sh [test]
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
flags=(-vet -strict-style)

if [[ "${1:-}" == test ]]; then
	odin test src "${flags[@]}" -out:build/liberate-test -define:ODIN_TEST_THREADS=1
else
	odin build src "${flags[@]}" -o:speed -out:build/liberate
fi
