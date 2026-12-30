#!/usr/bin/env bash
# 임시 프로젝트에 실제 스모크 실행기 한 벌을 준비한다.
copy_smoke_runner() { # source-tests-dir target-tests-dir
  mkdir -p "$2" && cp "$1/run-smokes.sh" "$2/" && cp -R "$1/run-smokes" "$2/"
}
