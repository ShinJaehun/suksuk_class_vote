#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/school_election_precheck.sh"

start_report postcheck
poll_report postcheck
