#!/bin/sh
# template.sh - start of your own placement policy for vdc-cluster (POSIX sh + awk)
#
# Copy it (cp template.sh mypolicy.sh), then change only the part between the EDIT lines:
#   weights          the parts of the score and how much each counts
#   policy_filter(i) return "" to keep node i, or a short reason to skip it
#   policy_score(i)  set P[i, "<part>"] to 0..100 for every part in weights
# Node i's values: v(i, "key", default) for numbers ("-" = unknown gives the default),
# N[i, "key"] for text. The request: R["mem"], R["vcpus"], R["disk"], R["tenant"], ...
# Every key is listed in README.md. Try it:  ./mypolicy.sh < examples/basic.txt
#                                       check: ./test-plugin.sh ./mypolicy.sh
exec awk -v weights="${MY_WEIGHTS:-mem=2 cpu=1}" '
function v(i, k, d) {            # number of node i, or d when unknown ("-" or missing)
  if (!((i, k) in N) || N[i, k] == "-" || N[i, k] == "") return d
  return N[i, k] + 0
}
function clamp(x) { return x < 0 ? 0 : (x > 100 ? 100 : x) }

# ==== EDIT from here ==================================================================
function policy_filter(i) {
  # example: skip nodes whose measured free RAM is too small (unknown counts as enough)
  if (v(i, "mem_avail", 99999) - 128 < R["mem"]) return "not enough measured RAM"
  # TODO: your own rules, e.g. steal, pressure, vCPU overcommit, disk, kvm=no, link=wg
  return ""
}

function policy_score(i) {
  # example: RAM left after this guest, and idle CPU
  P[i, "mem"] = 100 * (v(i, "mem_avail", v(i, "mem_total", 0) / 2) - R["mem"]) / v(i, "mem_total", 1)
  P[i, "cpu"] = 100 - v(i, "cpu_busy", 50)
  # TODO: more parts (add them to MY_WEIGHTS / the default above)
}
# ==== EDIT up to here =================================================================

# ---- plumbing: parse, weigh, rank, print (the same in every sh plug-in) ---------------
function kv(prefix, i,   j, p) {
  for (j = 2; j <= NF; j++) {
    p = index($j, "=")
    if (p > 1) { if (prefix == "R") R[substr($j, 1, p - 1)] = substr($j, p + 1)
                 else N[i, substr($j, 1, p - 1)] = substr($j, p + 1) }
  }
}
BEGIN {
  np = split(weights, wl, " ")
  for (k = 1; k <= np; k++) { split(wl[k], a, "="); part[k] = a[1]; W[a[1]] = a[2] + 0 }
}
/^#/ || NF == 0 { next }
$1 == "REQUEST" { kv("R"); next }
$1 == "NODE"    { n++; kv("N", n); next }
END {
  m = 0; nskip = 0
  for (i = 1; i <= n; i++) {
    if (N[i, "safe"] != "1") { skip[++nskip] = N[i, "name"] " kit: " N[i, "why"]; continue }
    r = policy_filter(i)
    if (r != "") { skip[++nskip] = N[i, "name"] " " r; continue }
    policy_score(i)
    tot = 0; ws = 0; det = ""
    for (k = 1; k <= np; k++) {
      x = clamp(P[i, part[k]]); tot += W[part[k]] * x; ws += W[part[k]]
      det = det sprintf(" %s=%d", part[k], x)
    }
    S[i] = ws > 0 ? tot / ws : 0; D[i] = det; ok[++m] = i
  }
  # best first; ties: fewer guests, then name
  for (a1 = 2; a1 <= m; a1++) {
    t = ok[a1]
    for (b = a1 - 1; b >= 1; b--) {
      o = ok[b]
      if (S[o] > S[t] || (S[o] == S[t] && (v(o, "guests", 0) < v(t, "guests", 0) ||
          (v(o, "guests", 0) == v(t, "guests", 0) && N[o, "name"] <= N[t, "name"])))) break
      ok[b + 1] = o
    }
    ok[b + 1] = t
  }
  if (m > 0) print "CHOICE", N[ok[1], "name"]
  else print "NONE no node fits " R["name"] " (" R["mem"] " MB, " R["vcpus"] " vCPU)"
  for (k = 1; k <= m; k++) printf "RANK %s %.1f%s\n", N[ok[k], "name"], S[ok[k]], D[ok[k]]
  for (k = 1; k <= nskip; k++) print "SKIP", skip[k]
  exit (m > 0 ? 0 : 2)
}'
