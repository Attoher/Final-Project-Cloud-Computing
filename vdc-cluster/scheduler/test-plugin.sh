#!/bin/sh
# test-plugin.sh PLUGIN [INPUT...] - does a placement plug-in keep the rules of README.md?
#
#   ./test-plugin.sh ./spread.sh                  every examples/*.txt except requests.txt
#   ./test-plugin.sh ./mypolicy.py my-case.txt
#
# Checks per input: it answers within the time limit, prints CHOICE or NONE (exit 0 / 2),
# chooses only a node that is in the input with safe=1, prints only known line types, and
# gives the same answer twice. POSIX sh: runs on the hub and on any PC.
plugin=${1:?usage: $0 PLUGIN [INPUT...]}
shift
[ -x "$plugin" ] || { echo "not executable: $plugin (chmod +x)"; exit 1; }
here=$(dirname "$0")
if [ $# -eq 0 ]; then
  set --
  for f in "$here"/examples/*.txt; do
    case $f in */requests.txt) ;; *) set -- "$@" "$f" ;; esac
  done
fi
LIMIT=${SCHED_TIMEOUT:-5}
tmp=${TMPDIR:-/tmp}/test-plugin.$$
fails=0

for f in "$@"; do
  problems=""
  t0=$(date +%s)
  timeout "$LIMIT" "$plugin" <"$f" >"$tmp.out" 2>"$tmp.err"; rc=$?
  t1=$(date +%s)
  if [ "$rc" = 124 ] || [ "$rc" = 143 ]; then problems="$problems; no answer within ${LIMIT}s"; fi
  choice=$(awk '$1 == "CHOICE" {print $2}' "$tmp.out")
  nchoice=$(grep -c '^CHOICE ' "$tmp.out")
  nnone=$(grep -c '^NONE' "$tmp.out")
  if [ "$nchoice" -gt 1 ]; then problems="$problems; more than one CHOICE line"; fi
  if [ "$nchoice" = 1 ] && [ "$nnone" -gt 0 ]; then problems="$problems; both CHOICE and NONE"; fi
  if [ "$nchoice" = 0 ] && [ "$nnone" = 0 ]; then problems="$problems; neither CHOICE nor NONE"; fi
  if [ "$nchoice" = 1 ] && [ "$rc" != 0 ]; then problems="$problems; CHOICE but exit status $rc (should be 0)"; fi
  if [ "$nnone" -gt 0 ] && [ "$rc" != 2 ]; then problems="$problems; NONE but exit status $rc (should be 2)"; fi
  if [ -n "$choice" ]; then
    line=$(awk -v c="$choice" '$1 == "NODE" { for (j = 2; j <= NF; j++) if ($j == "name=" c) print }' "$f")
    if [ -z "$line" ]; then problems="$problems; chose $choice, which is not in the input"
    else
      case " $line " in *" safe=1 "*) ;; *) problems="$problems; chose $choice, which the kit marks safe=0";; esac
    fi
  fi
  bad=$(grep -v -E '^(CHOICE|NONE|RANK|SKIP)( |$)' "$tmp.out" | grep -v '^[[:space:]]*$' | head -n 1)
  if [ -n "$bad" ]; then problems="$problems; unknown output line: $bad"; fi
  again=$(timeout "$LIMIT" "$plugin" <"$f" 2>/dev/null | awk '$1 == "CHOICE" {print $2}')
  if [ "$again" != "$choice" ]; then problems="$problems; second run chose '${again:-none}' (not deterministic)"; fi

  if [ -n "$problems" ]; then
    echo "FAIL  $(basename "$f"): ${problems#; }"
    if [ -s "$tmp.err" ]; then sed 's/^/        stderr: /' "$tmp.err" | head -n 5; fi
    fails=$((fails + 1))
  else
    echo "ok    $(basename "$f"): ${choice:-NONE}  ($((t1 - t0))s)"
  fi
done
rm -f "$tmp.out" "$tmp.err"
if [ "$fails" != 0 ]; then echo "$fails input(s) failed"; exit 1; fi
echo "all inputs passed"
