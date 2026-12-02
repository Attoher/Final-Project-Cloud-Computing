#!/usr/bin/env bash
# summary.sh TITLE FILE - the recap and the changed tasks of an Ansible run, in the job summary
set -euo pipefail
title=$1 file=$2
[ -s "$file" ] || exit 0
plain=$(sed 's/\x1b\[[0-9;]*m//g' "$file")      # without colours
{
    echo "### $title"
    echo
    echo "| Host | ok | changed | failed | unreachable |"
    echo "|---|---|---|---|---|"
    sed -n '/PLAY RECAP/,$p' <<<"$plain" |
        awk '/ok=/ {h=$1; for (i=2; i<=NF; i++) {split($i, kv, "="); v[kv[1]]=kv[2]}
                    print "| " h " | " v["ok"] " | " v["changed"] " | " v["failed"] " | " v["unreachable"] " |"}'
    echo
    echo "<details><summary>Changed tasks</summary>"
    echo
    echo '```'
    awk '/^TASK \[/ {t=$0; sub(/ \*+$/, "", t); shown=0}
         body && /^}/ {print "  }"; body=0; next}
         body {print "  " $0; next}
         /^changed:/ {if (!shown) print t; print "  " $0; shown=1; n++; if ($0 ~ /=> \{$/) body=1}
         END {if (!n) print "(none)"}' <<<"$plain"
    echo '```'
    echo "</details>"
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
