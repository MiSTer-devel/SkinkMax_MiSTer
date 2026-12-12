#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The cutoffs of the random number generator's health tests
(rtl/skinkmax_rng.sv), from NIST SP 800-90B (January 2018), section 4.4:

  Repetition count test (4.4.1): C = 1 + ceil(-log2(alpha) / H)
  Adaptive proportion test (4.4.2), binary samples, a window of 1024:
    C = 1 + CRITBINOM(1024, 2^-H, 1 - alpha)
  CRITBINOM(n, p, a) is the smallest k with P(X <= k) >= a for X ~ B(n, p),
  as the standard's footnote gives it (Excel's function).

H is the noise's min-entropy per sample, and alpha the chance of a false
alarm per sample. With alpha 2^-20 this gives the standard's own Table 2
(binary, W = 1024): 941, 840, 748, 664, 589 for H 0.2, 0.4, 0.6, 0.8, 1.

  tools/rng_cutoffs.py H [-log2(alpha)]     alpha 2^-40 by default
"""

import math
import sys
from decimal import Decimal, getcontext

getcontext().prec = 80
W = 1024


def rct(h, a):
    return 1 + math.ceil(a / h)


def apt(h, a):
    p = Decimal(2) ** -Decimal(h)
    q = 1 - p
    target = 1 - Decimal(2) ** -a
    total = Decimal(0)
    for k in range(W + 1):
        total += math.comb(W, k) * p**k * q ** (W - k)
        if total >= target:
            return 1 + k
    return W + 1


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    h = float(sys.argv[1])
    a = int(sys.argv[2]) if len(sys.argv) == 3 else 40
    print(f"H {h}, alpha 2^-{a}: repetition count {rct(h, a)}, adaptive proportion {apt(h, a)} of {W}")
