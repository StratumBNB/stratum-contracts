// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPermit2} from "../interfaces/IExternal.sol";

/// @title SwapLeg2: the second leg of a two-leg adapter order
/// @notice Leg 1 (the order's normal target call) turns tokenIn into an intermediate token `mid`; leg 2 swaps ALL of
///         the `mid` that leg 1 delivered on a second whitelisted target: the adapter writes the exact amount into
///         leg 2's calldata at `amountOffset` (the amountIn word of an exact-input call, e.g. Uniswap v3
///         `exactInputSingle`, a launchpad router call, or a Universal Router v4 swap), approves exactly that
///         much (plain approve, or through Permit2 for this block only), calls, clears the approval, and requires the
///         adapter's `mid` balance to be back where it was before leg 1. So nothing of the intermediate token can stay
///         behind, and the final output is checked against the order's minOut.
/// @dev Callers check: target whitelisted, `mid` distinct from tokenIn / tokenOut, no native flags on two-leg orders.
library SwapLeg2 {
    using SafeERC20 for IERC20;

    /// @param midBefore the caller's `mid` balance measured BEFORE leg 1 ran
    /// @param usePermit2 pay leg 2 through Permit2 (Universal Router) instead of a plain approve
    /// @param permit2 the Permit2 the chain's Universal Router pulls through (Uniswap's, or PancakeSwap's own on BSC)
    function run(
        IERC20 mid,
        uint256 midBefore,
        address target,
        bytes memory callData,
        uint256 amountOffset,
        bool usePermit2,
        address permit2
    ) internal {
        uint256 got = mid.balanceOf(address(this)) - midBefore;
        require(got > 0, "leg 1 output zero");
        require(amountOffset >= 4 && amountOffset + 32 <= callData.length, "bad amount offset");
        assembly {
            mstore(add(add(callData, 32), amountOffset), got)
        }
        bool ok;
        bytes memory ret;
        if (usePermit2) {
            require(got <= type(uint160).max, "amount too large");
            mid.forceApprove(permit2, got);
            IPermit2(permit2).approve(address(mid), target, uint160(got), uint48(block.timestamp));
            (ok, ret) = target.call(callData);
            IPermit2(permit2).approve(address(mid), target, 0, 0);
            mid.forceApprove(permit2, 0);
        } else {
            mid.forceApprove(target, got);
            (ok, ret) = target.call(callData);
            mid.forceApprove(target, 0);
        }
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        require(mid.balanceOf(address(this)) == midBefore, "mid leftover");
    }
}
