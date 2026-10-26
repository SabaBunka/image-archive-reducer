#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./Scripts/prepare-sevenzip.sh
mkdir -p .build/tests .build/module-cache
swiftc -parse-as-library -D REDUCER_TESTING -target arm64-apple-macosx13.0 \
    -module-cache-path .build/module-cache source.swift Tests/ReducerTests.swift \
    -o .build/tests/ReducerTests
.build/tests/ReducerTests
