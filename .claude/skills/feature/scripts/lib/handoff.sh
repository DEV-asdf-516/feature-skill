#!/usr/bin/env bash
# Runner-only handoff modules, resolved from this runtime even when the project changes cwd.

source "$(dirname "${BASH_SOURCE[0]}")/handoff/binding.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff/questions.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff/action.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff/progress.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff/references.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/handoff/result.sh" || return $?
