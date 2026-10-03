// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FlowTracks} from "../script/FlowTracks.sol";

/// The §12 IG mini-trial: a Workshop-publishable FLOW composite (par 20,
/// optimal 20): lead 2, J(5, fast west, fast/road), jog 2, run 1, J(5, west,
/// road/goo) — study.py's calibration pick (candidate 12).
library IGMiniTrial {
    function tiles() internal pure returns (uint8 w, uint8 h, bytes memory t) {
        FlowTracks.Prog memory p;
        p.lead = 2;
        p.n = 4;
        (p.op[0], p.a[0], p.b[0], p.c[0]) = (FlowTracks.OP_J, 5, 1, 0);
        (p.op[1], p.a[1]) = (FlowTracks.OP_JOG, 2);
        (p.op[2], p.a[2]) = (FlowTracks.OP_RUN, 1);
        (p.op[3], p.a[3], p.b[3], p.c[3]) = (FlowTracks.OP_J, 5, 1, 1);
        return FlowTracks.paint(p);
    }
}
