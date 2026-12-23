#!/usr/bin/env bash
# Non-destructive unit recovery entry point. Callers keep sourcing this path.
# Function bodies live in chain-recovery/ by state responsibility; see its README.md.
# Load the complete shared namespace on every source, as the original file did.
# Only definitions and the two existing JQ predicates are loaded; no recovery action.
# Resolve siblings from this entry, never from cwd/current runtime (features are pinned).

source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/evidence.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/plan.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/generation.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/doc-gap.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/receipt.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/verdict.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/attempts.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/late.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/lineage.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/revalidate.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/discard.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/status.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery/cancel.sh" || return $?
