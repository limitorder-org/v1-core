// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {MockERC20} from "./MockERC20.sol";
import {IOloPayCallback} from "../../src/interfaces/IOloPayCallback.sol";

/// A router's shape (GasBenchPay's BenchPayer) that makes the call it is given as is: a wallet calls `pay` with
/// calldata for `target` (the OLO EVM contract, or AsmHarness), the payer sends it, and its callback moves the
/// wallet's tokens straight to the target. No state of its own but the payer in flight; the target's return or revert
/// data comes back as is. OloAsmMemory and OloCalldataJunk send their CALLBACK-paid takes through it.
contract CallbackPayer is IOloPayCallback {
    address public immutable target;
    address private transient _from;

    constructor(address target_) {
        target = target_;
    }

    /// `data` sent to the target for msg.sender's wallet.
    function pay(bytes calldata data) external {
        _from = msg.sender;
        (bool ok, bytes memory ret) = target.call(data);
        _from = address(0);
        assembly ("memory-safe") {
            if iszero(ok) { revert(add(ret, 0x20), mload(ret)) }
            return(add(ret, 0x20), mload(ret))
        }
    }

    function oloPayCallback(address token, uint256 amount) external {
        address from = _from;
        if (msg.sender != target || from == address(0)) revert();
        MockERC20(token).transferFrom(from, target, amount);
    }
}
