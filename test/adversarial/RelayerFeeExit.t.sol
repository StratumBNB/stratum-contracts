// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";

/// Attack test: the relayer fee is a second, unlimited way out of the vault.
///
/// `ExtData.fee` (paid in `token` from the main notes) and `ExtData.gasFee` (paid in `gasToken` from the gas note) are
/// bounded only by MAX_FEE = 2^248, and the circuit only checks value conservation (sum_in - fee = sum_out). A proof
/// with extAmount = 0 and fee = the whole note therefore moves the whole note to `relayer`, an address the prover
/// picks, with:
///   * no large-exit delay, no threshold, no 24 h window, nothing for the guardian to stop (VaultExits is bypassed);
///   * no protocol (unshield) fee.
/// Given a forged proof (verifier or circuit bug), the exit limits are the vault's last defence, and this path skips
/// them entirely. Given a VALID proof (any wallet can build it: the circuit permits fee = whole note), every user can
/// withdraw any amount instantly and fee-free by naming their own address as `relayer`.
///
/// The rule in force: a relayer payment pays the withdraw fee like a withdrawal (the fee-free
/// withdrawal is gone). It is deliberately NOT put under the exit limits: relayer fees can be self-paid for free, so a
/// budget they consume could be exhausted for free and would stall every relayed transaction; and a forged proof can
/// already route a whole note around the limits through a swap adapter. The relayer-fee path
/// stays a documented residual for forged proofs (test_residual_*).
///
/// The verifier here accepts everything (as in test/VaultExits.t.sol): the tests show what the CONTRACT enforces beyond
/// the proof.
contract RelayerFeeExitTest is VaultExitsBase {
    address attacker = makeAddr("attacker");

    function setUp() public {
        _setUpVault();
        // tokenA: threshold 1,000 / window 5,000 (VaultExitsBase); withdraw fee 0.3% to the fee router
        vm.prank(admin);
        hub.setFees(0, 30);
        _deposit(tokenA, 50_000 ether);
    }

    function _feeArgs(address token, uint256 fee, address relayer_)
        internal
        returns (StratumVault.Proof memory p, StratumVault.ExtData memory e)
    {
        e.token = token;
        e.fee = fee;
        e.relayer = relayer_;
        p.root = vault.getLastRoot();
        p.inputNullifiers = [_field("n"), _field("n"), _field("n")];
        p.outputCommitments = [_field("c"), _field("c"), _field("c")];
        p.publicAmount = vault.calculatePublicAmount(0, fee);
        p.extDataHash = vault.hashExtData(e);
    }

    function _gasFeeArgs(address gasToken, uint256 gasFee, address relayer_)
        internal
        returns (StratumVault.Proof memory p, StratumVault.ExtData memory e)
    {
        e.gasToken = gasToken;
        e.gasFee = gasFee;
        e.relayer = relayer_;
        p.root = vault.getLastRoot();
        p.inputNullifiers = [_field("n"), _field("n"), _field("n")];
        p.outputCommitments = [_field("c"), _field("c"), _field("c")];
        p.publicAmount = 0;
        p.extDataHash = vault.hashExtData(e);
    }

    /// the reference: a normal withdrawal of 50,000 (above the 1,000 threshold) waits in the queue
    function test_reference_largeWithdrawalIsQueued() public {
        _withdraw(address(tokenA), 50_000 ether, recipient);
        assertEq(tokenA.balanceOf(recipient), 0, "large withdrawal waits");
        assertEq(vault.exitCount(), 1);
    }

    /// a "relayer fee" of the whole note pays the withdraw fee like a withdrawal of the same amount
    function test_relayerFeePaysTheWithdrawFee() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _feeArgs(address(tokenA), 50_000 ether, attacker);
        vault.transact(p, e);
        uint256 pf = (50_000 ether * 30) / 10_000;
        assertEq(tokenA.balanceOf(address(feeRouter)), pf, "withdraw fee charged");
        assertEq(tokenA.balanceOf(attacker), 50_000 ether - pf);
    }

    function test_gasFeePaysTheWithdrawFee() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _gasFeeArgs(address(tokenA), 50_000 ether, attacker);
        vault.transact(p, e);
        uint256 pf = (50_000 ether * 30) / 10_000;
        assertEq(tokenA.balanceOf(address(feeRouter)), pf, "withdraw fee charged");
        assertEq(tokenA.balanceOf(attacker), 50_000 ether - pf);
    }

    /// RESIDUAL (documented, not fixed): given a forged proof the relayer-fee path is not under the exit limits; with
    /// a valid proof it only spends the prover's own notes
    function test_residual_relayerFeeIsNotUnderExitLimits() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _feeArgs(address(tokenA), 50_000 ether, attacker);
        vault.transact(p, e);
        assertEq(vault.exitCount(), 0, "nothing queued");
        assertEq(tokenA.balanceOf(address(vault)), 0);
    }

    /// a normal relayer fee is still paid at once, minus the withdraw fee
    function test_smallRelayerFeePaidAtOnce() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _feeArgs(address(tokenA), 1 ether, attacker);
        vault.transact(p, e);
        assertEq(tokenA.balanceOf(attacker), 1 ether - (1 ether * 30) / 10_000);
        assertEq(vault.exitCount(), 0);
    }
}
