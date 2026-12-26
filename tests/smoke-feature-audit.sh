#!/usr/bin/env bash
# Verify the offline audit against synthetic ledgers. No access to user history.
set -eu
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 -B -m unittest discover -s tests -p 'test_feature_*.py'
