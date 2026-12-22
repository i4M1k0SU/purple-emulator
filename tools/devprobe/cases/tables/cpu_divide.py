"""SDIV and UDIV, ARM and Thumb, for the build of traps
(cases/cpu_traps.m): armv7s's, which the A6 has and armv7 has not, so a
processor without them raises SIGILL. Run on cpu_alu.py's inputs and said
by r0: a quotient rounded toward zero, 0 for a divisor of 0 (an A-profile
processor does not trap), and INT_MIN for INT_MIN / -1.
"""

from __future__ import annotations

from asmgen import arm, thumb

FUNCTIONS = [
    arm("a_sdiv", "sdiv r0, r1, r2"),
    arm("a_udiv", "udiv r0, r1, r2"),
    thumb("t_sdiv", "sdiv r0, r1, r2"),
    thumb("t_udiv", "udiv r0, r1, r2"),
]
