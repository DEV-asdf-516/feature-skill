#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
javac -d build src/*/*.java
java -cp build test.TitleFieldTest
if [ "${1:-}" = catalog ]; then
  java -cp build test.TitleFieldTest 100
  java -Dcatalog.title.limit=43 -cp build test.TitleFieldTest 43
fi
