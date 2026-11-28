import itertools, json, time
from compare import *

SEEDS = range(8)
def composite(a, ref):
    ratios = [a["rms"]/ref["rms"], a["max"]/ref["max"], a["wobble"]/ref["wobble"],
              a["latency"]/ref["latency"], a["recovery"]/ref["recovery"],
              (1-a["in_tol"])/(1-ref["in_tol"])]
    pen = 0.5 * max(0.0, a["overshoot"]/0.01 - 1.0)
    return sum(ratios)/len(ratios) + pen, ratios
