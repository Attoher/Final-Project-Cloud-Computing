#!/bin/sh
# firstfit.sh - the simplest policy: the first node the kit allows, in input order.
# No telemetry at all. A baseline to compare the other policies with (simulate.py).
exec awk '
/^#/ || NF == 0 { next }
$1 == "NODE" {
  name = ""; safe = ""; why = ""
  for (j = 2; j <= NF; j++) {
    p = index($j, "="); k = substr($j, 1, p - 1); x = substr($j, p + 1)
    if (k == "name") name = x; else if (k == "safe") safe = x; else if (k == "why") why = x
  }
  if (safe == "1" && choice == "") { choice = name; rank = rank "RANK " name " 100 first=100\n" }
  else if (safe != "1") skips = skips "SKIP " name " kit: " why "\n"
}
END {
  if (choice == "") { print "NONE no node the kit allows"; printf "%s", skips; exit 2 }
  print "CHOICE", choice; printf "%s%s", rank, skips
}'
