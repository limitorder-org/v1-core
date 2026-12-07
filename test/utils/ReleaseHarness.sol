// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBookExt} from "../../src/OloBookExt.sol";
import {Brutalizer} from "./Brutalizer.sol";

/// OloBookExt with its one assembly leaf, `_noAmountWords`, reachable from tests. The harness lists nothing and is
/// never called by an OLO EVM contract.
contract ReleaseHarness is OloBookExt, Brutalizer {
    /// `_noAmountWords` after `_arm` when `brutal` is set, `_checkMemory` after it: the two words read through the
    /// pointer, the pointer itself and the calldata's size. `tail` lets a test make the calldata as long as it likes,
    /// and a caller may append bytes past the ABI encoding as well.
    function h_noAmountWords(bool brutal, uint256 seed, bytes calldata tail)
        external
        pure
        returns (uint256 word0, uint256 word1, uint256 at, uint256 size)
    {
        tail;
        Armed memory armed;
        if (brutal) armed = _arm(seed);
        uint256[2] calldata words = _noAmountWords();
        word0 = words[0];
        word1 = words[1];
        if (brutal) _checkMemory(armed);
        assembly ("memory-safe") {
            at := words
        }
        size = msg.data.length;
    }
}
