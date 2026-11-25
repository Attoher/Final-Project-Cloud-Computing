#!/usr/bin/env python3
"""binpack.py - placement policy "binpack" for vdc-cluster (example in Python)

Fills the fullest node that still fits, so whole spokes stay empty (fewer spokes to run,
room for big guests later). Still avoids overloaded nodes: high steal or pressure.
Built on template.py: the same input, output and helpers.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from template import main, num  # noqa: E402

WEIGHTS = {"full": 3, "steal": 1}
MARGIN = 128          # MB kept free of the measured RAM
CPU_RATIO = 4         # booked vCPUs per node CPU
MAX_STEAL = 30


def node_filter(req, n):
    if n.get("kvm") == "no":
        return "no KVM inside the spoke"
    if num(n, "mem_avail", 99999) - MARGIN < num(req, "mem"):
        return "not enough measured RAM"
    if num(n, "booked_vcpus") + num(req, "vcpus", 1) > num(n, "cpus", 1) * CPU_RATIO:
        return "vCPU overcommit limit"
    if num(n, "steal") > MAX_STEAL:
        return f"steal {num(n, 'steal'):.0f}% > {MAX_STEAL}%"
    return None


def node_score(req, n):
    total = num(n, "mem_total", 1)
    booked_free = total - num(n, "reserve", 512) - num(n, "booked_mem")
    free_after = booked_free - num(req, "mem")
    return {
        "full": 100 - 100 * free_after / total,      # the less left over, the better
        "steal": 100 - 3 * num(n, "steal", 5),
    }


if __name__ == "__main__":
    sys.exit(main(node_filter, node_score, WEIGHTS))
