#!/usr/bin/env bash
# all.sh - steps 1 to 4 in order. Run it on an empty tenant; stops at the first failure.
set -euo pipefail
cd "$(dirname "$0")"
for step in 1-vms.sh 2-mysql.sh 3-phpmyadmin.sh 4-website.sh; do
    bash "$step"
done
