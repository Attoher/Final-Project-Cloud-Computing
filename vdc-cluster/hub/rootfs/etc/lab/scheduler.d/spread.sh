#!/bin/sh
# spread.sh - placement policy "spread" for vdc-cluster (reference plug-in)
#
# Puts a new guest where there is the most real headroom: free RAM (booked and measured),
# idle CPU, little steal (a busy PC underneath) and little pressure, and away from the
# tenant's other guests and above all from guests of the same group (vm add --group).
# Unknown telemetry ("-") counts as average, so it also works before the spokes send any. POSIX sh + awk only, so it runs on the hub as it is.
#
#   ./spread.sh < examples/basic.txt            input and output format: README.md
#   SPREAD_WEIGHTS="mem=1 cpu=3" ./spread.sh < examples/noisy.txt
#
# Settings (environment):
#   SPREAD_WEIGHTS   weight per part, default "mem=3 cpu=2 steal=2 psi=2 spread=1"
#   CPU_RATIO        max booked vCPUs per node CPU (overcommit), default 4
#   MAX_STEAL        skip a node whose steal is above this %, default 30
#   MAX_PSI_MEM      skip a node whose memory pressure is above this % (avg10), default 10
#   MEAS_MARGIN      MB kept free of the measured RAM (MemAvailable already leaves out the
#                    spoke's own system, so this is smaller than the booked reserve), default 128
#   ALLOW_TCG        yes = nodes without KVM may get guests (slow), default no
exec awk -v weights="${SPREAD_WEIGHTS:-mem=3 cpu=2 steal=2 psi=2 spread=1}" \
         -v cpu_ratio="${CPU_RATIO:-4}" -v max_steal="${MAX_STEAL:-30}" \
         -v max_psi_mem="${MAX_PSI_MEM:-10}" -v allow_tcg="${ALLOW_TCG:-no}" \
         -v margin="${MEAS_MARGIN:-128}" '
function v(i, k, d) {            # number of node i, or d when unknown ("-" or missing)
  if (!((i, k) in N) || N[i, k] == "-" || N[i, k] == "") return d
  return N[i, k] + 0
}
function clamp(x) { return x < 0 ? 0 : (x > 100 ? 100 : x) }

# ---- the policy ---------------------------------------------------------------------
function policy_filter(i,   need, booked_free, meas_free) {
  need = R["mem"] + 0
  if (N[i, "kvm"] == "no" && allow_tcg != "yes") return "no KVM inside the spoke (guests would run emulated)"
  meas_free = v(i, "mem_avail", -1)
  if (meas_free >= 0 && meas_free - margin < need)
    return sprintf("measured RAM %d MB free, needs %d + %d margin", meas_free, need, margin)
  if ((v(i, "booked_vcpus", 0) + R["vcpus"]) > v(i, "cpus", 1) * cpu_ratio)
    return sprintf("vCPUs %d + %d > %d x %d", v(i, "booked_vcpus", 0), R["vcpus"], v(i, "cpus", 1), cpu_ratio)
  if (v(i, "steal", 0) > max_steal) return sprintf("steal %d%% > %d%% (the PC underneath is overloaded)", v(i, "steal", 0), max_steal)
  if (v(i, "psi_mem", 0) > max_psi_mem) return sprintf("memory pressure %.1f%% > %d%%", v(i, "psi_mem", 0), max_psi_mem)
  if (v(i, "disk_free", -1) >= 0 && v(i, "disk_free", 0) < R["disk"] * 1.2)
    return sprintf("disk %d MB free < %d MB + 20%%", v(i, "disk_free", 0), R["disk"])
  return ""
}

function policy_score(i,   total, booked_free, meas_free, free_after) {
  total = v(i, "mem_total", 1)
  booked_free = total - v(i, "reserve", 512) - v(i, "booked_mem", 0)
  meas_free = v(i, "mem_avail", -1) < 0 ? booked_free : v(i, "mem_avail", 0) - margin
  free_after = (booked_free < meas_free ? booked_free : meas_free) - R["mem"]
  P[i, "mem"]    = 100 * free_after / total                       # RAM left after this guest
  P[i, "cpu"]    = 100 - v(i, "cpu_busy", 50)                     # unknown: middle
  P[i, "steal"]  = 100 - 3 * v(i, "steal", 5)                     # 10% steal already costs a lot
  P[i, "psi"]    = 100 - 2 * (v(i, "psi_cpu", 5) + v(i, "psi_mem", 0) + v(i, "psi_io", 0))
  # away from the guests of the same tenant, and much more from those of the same group (--group)
  P[i, "spread"] = 100 / (1 + v(i, "tenant_guests", 0) + 0.5 * v(i, "host_tenant_guests", 0) \
                          + 3 * v(i, "group_guests", 0) + 1 * v(i, "host_group_guests", 0))
}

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
