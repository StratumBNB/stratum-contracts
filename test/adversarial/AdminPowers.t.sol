// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";

/// A contract wallet that, like a Safe with its default fallback handler, reverts on selectors it does not know
contract StrictWallet {
    fallback() external {
        revert("unknown selector");
    }
}

/// Admin powers. What the admin (hub owner) can and cannot do to a user's withdrawal.
///   * cannot redirect or take it (the recipient is bound by the proof; no function moves user funds);
///   * CAN block a withdrawal to a CONTRACT recipient: `hub.setAdapter(recipient, true)` sends the
///     withdrawal down the adapter path, which calls `onUnshield` on the recipient; a wallet that reverts on unknown
///     selectors (a Safe with the default handler) makes the withdrawal revert. The nullifiers are not spent (the
///     transaction reverts), so the user can prove again to another recipient. EOAs are immune (code length check).
///   * CAN make a withdrawal to a contract recipient skip the withdraw fee and the exit limits (same trick, adapter path,
///     not an exit adapter): harmless to users.
contract AdminPowersTest is VaultExitsBase {
    StrictWallet safe;

    function setUp() public {
        _setUpVault();
        _deposit(tokenA, 10_000 ether);
        safe = new StrictWallet();
    }

    function test_adminCanBlockAWithdrawalToAContractRecipient() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 100 ether, address(safe));
        vm.prank(admin);
        hub.setAdapter(address(safe), true);
        vm.expectRevert(bytes("unknown selector"));
        vault.transact(p, e);
        assertFalse(vault.isSpent(p.inputNullifiers[0]), "nothing spent: the user can prove again");
        // the admin undoes it (or the user proves to another recipient): paid
        vm.prank(admin);
        hub.setAdapter(address(safe), false);
        vault.transact(p, e);
        assertGt(tokenA.balanceOf(address(safe)), 0);
    }

    function test_adminCannotTouchAWithdrawalToAnEOA() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 100 ether, recipient);
        vm.startPrank(admin);
        hub.setAdapter(recipient, true);
        vault.setExitAdapter(recipient, true);
        vault.setToken(address(tokenA), false, true);
        hub.setDepositsPaused(true);
        vm.stopPrank();
        vault.transact(p, e);
        assertEq(tokenA.balanceOf(recipient), 100 ether - 0.3 ether, "paid at once, only the 0.3% withdraw fee");
    }
}
