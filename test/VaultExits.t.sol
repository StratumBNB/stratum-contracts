// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../contracts/vault/StratumVault.sol";
import {VaultExits} from "../contracts/vault/VaultExits.sol";
import {VaultExitsLib} from "../contracts/vault/VaultExitsLib.sol";
import {TestHub} from "./mocks/TestHub.sol";
import {TestGuard} from "./mocks/TestGuard.sol";
import {TestSanctionsOracle} from "./mocks/TestGuard.sol";
import {TestFeeSink} from "./mocks/TestGuard.sol";
import {AnyTokenVerifier} from "../contracts/AnyTokenVerifier.sol";
import {IVerifierVault} from "../contracts/interfaces/IVerifier.sol";
import {IStratumHub} from "../contracts/interfaces/IStratum.sol";
import {MockERC20} from "./mocks/Mocks.sol";

/// Answers `true` to any call. Stands in for the proof verifier without depending on its interface: these tests
/// cover what the CONTRACT guarantees about exits and limits (the proof system is tested with real proofs elsewhere).
contract YesVerifier {
    fallback() external {
        assembly {
            mstore(0, 1)
            return(0, 32)
        }
    }
}

contract RevertingOracle {
    function isSanctioned(address) external pure returns (bool) {
        revert("down");
    }
}

/// Shared setup: a vault with an accept-all verifier, token A (listed) and token M (unlisted, default limits).
abstract contract VaultExitsBase is Test {
    address admin = makeAddr("admin");
    address guardianKey = makeAddr("guardian");
    address user = makeAddr("user");
    address recipient = makeAddr("recipient");

    TestHub hub;
    TestGuard guard;
    TestFeeSink feeRouter;
    StratumVault vault;
    MockERC20 tokenA;
    MockERC20 meme;
    uint256 salt;
    address oracleDown = address(new RevertingOracle());

    function _setUpVault() internal {
        guard = new TestGuard(admin);
        feeRouter = new TestFeeSink();
        hub = new TestHub(admin, address(feeRouter), address(guard));
        vault = new StratumVault(IVerifierVault(address(new YesVerifier())), IVerifierVault(address(new YesVerifier())), 32, 1000, IStratumHub(address(hub)), IVerifierVault(address(0)), 0);
        tokenA = new MockERC20("USD Coin", "USDC");
        meme = new MockERC20("Meme", "MEME");
        vm.startPrank(admin);
        vault.setToken(address(tokenA), true, false);
        vault.setTokenVerifier(address(new AnyTokenVerifier()));
        vault.setGuardian(guardianKey);
        vault.setExitLimits(address(tokenA), 1_000 ether, 5_000 ether);
        vm.stopPrank();
        tokenA.mint(user, type(uint128).max);
        meme.mint(user, type(uint128).max);
        vm.startPrank(user);
        tokenA.approve(address(vault), type(uint256).max);
        meme.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(MockERC20 t, uint256 amount) internal {
        vm.prank(user);
        vault.shield(IERC20(address(t)), amount, 1, 1, "");
    }

    function _field(string memory tag) internal returns (bytes32) {
        return bytes32(uint256(keccak256(abi.encode(tag, salt++))) % vault.FIELD_SIZE());
    }

    function _withdrawArgs(address token, uint256 amount, address to)
        internal
        returns (StratumVault.Proof memory p, StratumVault.ExtData memory e)
    {
        e.recipient = to;
        e.extAmount = -int256(amount);
        e.token = token;
        p.root = vault.getLastRoot();
        p.inputNullifiers = [_field("n"), _field("n"), _field("n")];
        p.outputCommitments = [_field("c"), _field("c"), _field("c")];
        p.publicAmount = vault.calculatePublicAmount(e.extAmount, 0);
        p.extDataHash = vault.hashExtData(e);
    }

    function _withdraw(address token, uint256 amount, address to) internal {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(token, amount, to);
        vault.transact(p, e);
    }
}

contract VaultExitsTest is VaultExitsBase {
    function setUp() public {
        _setUpVault();
        _deposit(tokenA, 50_000 ether);
    }

    function test_normalExitPaidAtOnce() public {
        _withdraw(address(tokenA), 900 ether, recipient);
        assertEq(tokenA.balanceOf(recipient), 900 ether - 2.7 ether, "paid minus 0.3%");
        assertEq(vault.exitCount(), 0);
    }

    function test_largeExitWaitsThenAnyoneReleases() public {
        _withdraw(address(tokenA), 2_000 ether, recipient);
        assertEq(tokenA.balanceOf(recipient), 0, "not paid yet");
        assertEq(vault.exitCount(), 1);
        assertEq(vault.queuedTotal(address(tokenA)), 2_000 ether);
        vm.expectRevert("exit delay");
        vault.releaseExit(0);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(makeAddr("anyone"));
        vault.releaseExit(0);
        assertEq(tokenA.balanceOf(recipient), 2_000 ether - 6 ether);
        assertEq(vault.queuedTotal(address(tokenA)), 0);
        vm.expectRevert("exit done");
        vault.releaseExit(0);
    }

    function test_windowCapQueuesTheExcess() public {
        for (uint256 i; i < 5; i++) {
            _withdraw(address(tokenA), 1_000 ether, recipient);
        }
        assertEq(vault.exitCount(), 0, "5 x 1,000 fit the 5,000 window");
        assertFalse(vault.isNormalExit(address(tokenA), 1 ether));
        _withdraw(address(tokenA), 1 ether, recipient);
        assertEq(vault.exitCount(), 1, "window exhausted: queued");
        // the window refills linearly: after 12 h, 2,500 is available again
        vm.warp(block.timestamp + 12 hours);
        assertEq(vault.exitBudget(address(tokenA)), 2_500 ether);
        _withdraw(address(tokenA), 1_000 ether, recipient);
        assertEq(vault.exitCount(), 1);
    }

    function test_guardianStopsAndResumesOnlyWaitingExits() public {
        _withdraw(address(tokenA), 2_000 ether, recipient);
        vm.prank(guardianKey);
        vault.stopExit(0);
        vm.warp(block.timestamp + 30 days); // the stop has expired by now
        vm.prank(guardianKey);
        vault.resumeExit(0);
        vault.releaseExit(0);
        assertGt(tokenA.balanceOf(recipient), 0);
        // a released exit cannot be stopped any more
        vm.prank(guardianKey);
        vm.expectRevert("exit done");
        vault.stopExit(0);
    }

    function test_stopHoldsAtMostStopMaxAndOnlyOnce() public {
        uint256 t0 = block.timestamp;
        _withdraw(address(tokenA), 2_000 ether, recipient);
        vm.warp(t0 + 20 hours);
        vm.prank(guardianKey);
        vault.stopExit(0);
        // the hold counts from the release time (t0 + EXIT_DELAY), not from the stop
        assertEq(vault.exits(0).stoppedUntil, t0 + vault.EXIT_DELAY() + vault.STOP_MAX());
        vm.warp(t0 + 30 hours); // past the exit delay but still stopped
        vm.expectRevert("exit stopped");
        vault.releaseExit(0);
        // resume + stop again is not a way to extend the hold
        vm.prank(guardianKey);
        vault.resumeExit(0);
        vm.prank(guardianKey);
        vm.expectRevert("already stopped once");
        vault.stopExit(0);
        vault.releaseExit(0);
        assertGt(tokenA.balanceOf(recipient), 0);
    }

    function test_stopExpiresWithoutAnyone() public {
        uint256 t0 = block.timestamp;
        _withdraw(address(tokenA), 2_000 ether, recipient);
        vm.warp(t0 + 23 hours);
        vm.prank(guardianKey);
        vault.stopExit(0);
        vm.warp(t0 + vault.EXIT_DELAY() + vault.STOP_MAX() - 1); // released STOP_MAX after releaseAt
        vm.expectRevert("exit stopped");
        vault.releaseExit(0);
        vm.warp(t0 + vault.EXIT_DELAY() + vault.STOP_MAX());
        vault.releaseExit(0); // nobody resumed it
        assertGt(tokenA.balanceOf(recipient), 0);
    }

    function testFuzz_noExitWaitsLongerThanDelayPlusStop(uint256 amount, uint256 stopAt) public {
        amount = bound(amount, 1_000 ether + 1, 40_000 ether);
        uint256 t0 = block.timestamp;
        _withdraw(address(tokenA), amount, recipient);
        stopAt = bound(stopAt, 0, vault.EXIT_DELAY());
        vm.warp(t0 + stopAt);
        vm.prank(guardianKey);
        vault.stopExit(0);
        vm.warp(t0 + vault.EXIT_DELAY() + vault.STOP_MAX());
        vault.releaseExit(0);
        assertGe(tokenA.balanceOf(recipient), amount - amount / 100);
    }

    function test_adminCanResumeAndReplaceGuardian() public {
        _withdraw(address(tokenA), 2_000 ether, recipient);
        vm.prank(guardianKey);
        vault.stopExit(0);
        vm.prank(admin);
        vault.resumeExit(0);
        vm.prank(admin);
        vault.setGuardian(makeAddr("guardian2"));
        vm.prank(guardianKey);
        vm.expectRevert("only guardian");
        vault.stopExit(0);
    }

    function test_onlyGuardianStops() public {
        _withdraw(address(tokenA), 2_000 ether, recipient);
        vm.expectRevert("only guardian");
        vault.stopExit(0);
        vm.prank(admin);
        vm.expectRevert("only guardian");
        vault.stopExit(0);
        vm.prank(user);
        vm.expectRevert("only guardian or admin");
        vault.resumeExit(0);
        vm.expectRevert("only admin");
        vault.setExitLimits(address(tokenA), 1, 1);
        vm.expectRevert("only admin");
        vault.setGuardian(user);
    }

    function test_guardianHasNoOtherPower() public {
        vm.startPrank(guardianKey);
        vm.expectRevert("only admin");
        vault.setExitLimits(address(tokenA), 1, 1);
        vm.expectRevert("only admin");
        vault.setToken(address(tokenA), false, true);
        vm.expectRevert("only admin");
        vault.setGuardian(guardianKey);
        vm.stopPrank();
        uint256 before = tokenA.balanceOf(address(vault));
        _withdraw(address(tokenA), 500 ether, recipient); // normal exit: the guardian has nothing to stop
        assertEq(vault.exitCount(), 0);
        assertEq(tokenA.balanceOf(address(vault)), before - 500 ether);
    }

    function test_stricterLimitsOnlyAfterNotice() public {
        vm.prank(admin);
        vault.setExitLimits(address(tokenA), 10 ether, 20 ether);
        (uint128 t, uint128 c) = vault.exitLimitsOf(address(tokenA));
        assertEq(t, 1_000 ether, "old threshold still in force");
        assertEq(c, 5_000 ether);
        (,, uint64 at) = vault.pendingExitLimits(address(tokenA));
        assertEq(at, block.timestamp + 48 hours);
        _withdraw(address(tokenA), 900 ether, recipient);
        assertEq(vault.exitCount(), 0, "still normal during the notice period");
        vm.warp(block.timestamp + 48 hours);
        (t,) = vault.exitLimitsOf(address(tokenA));
        assertEq(t, 10 ether, "new threshold after the notice");
    }

    function test_looserLimitsApplyAtOnce() public {
        vm.prank(admin);
        vault.setExitLimits(address(tokenA), 0, 0);
        (uint128 t, uint128 c) = vault.exitLimitsOf(address(tokenA));
        assertEq(t, 0);
        assertEq(c, 0);
        _withdraw(address(tokenA), 20_000 ether, recipient);
        assertEq(vault.exitCount(), 0);
    }

    function test_defaultExitLimitsForUnlistedTokens() public {
        _deposit(meme, 1_000 ether);
        vm.prank(admin);
        vault.setExitLimits(address(0), 100 ether, 0); // default: stricter -> after notice
        vm.warp(block.timestamp + 48 hours);
        _withdraw(address(meme), 500 ether, recipient);
        assertEq(vault.exitCount(), 1, "above the default threshold: queued");
        _withdraw(address(tokenA), 500 ether, recipient);
        assertEq(vault.exitCount(), 1, "token A keeps its own limits");
    }

    function test_withdrawalToAccountMarkedAdapterStillPaid() public {
        vm.prank(admin);
        hub.setAdapter(recipient, true); // hostile / mistaken admin
        _withdraw(address(tokenA), 100 ether, recipient);
        assertEq(tokenA.balanceOf(recipient), 100 ether - 0.3 ether);
    }

    // ---------------------------------------------------------------- default limits (every token capped)

    function test_unlistedTokenCannotExceedDefaultLimits() public {
        (uint128 m, uint128 c) = hub.defaultLimits();
        assertEq(m, hub.INITIAL_DEFAULT_MAX_DEPOSIT());
        assertEq(c, hub.INITIAL_DEFAULT_TVL_CAP());
        vm.prank(user);
        vm.expectRevert("amount above maxDeposit");
        vault.shield(IERC20(address(meme)), uint256(m) + 1, 1, 1, "");
        for (uint256 i; i < c / m; i++) {
            _deposit(meme, m);
        }
        vm.prank(user);
        vm.expectRevert("TVL cap reached");
        vault.shield(IERC20(address(meme)), 1, 1, 1, "");
    }

    function test_defaultLimitsCanNeverBeUnlimited() public {
        vm.startPrank(admin);
        vm.expectRevert("default limits must be finite");
        hub.setDefaultLimits(0, 0);
        vm.expectRevert("default limits must be finite");
        hub.setDefaultLimits(1 ether, 0);
        hub.setDefaultLimits(5 ether, 10 ether);
        vm.stopPrank();
        vm.prank(user);
        vm.expectRevert("amount above maxDeposit");
        vault.shield(IERC20(address(meme)), 6 ether, 1, 1, "");
    }

    function test_unlistedTokenWithZeroLimitsIsRefused() public {
        // an explicit (0, 0) for an unlisted token does not mean "unlimited"
        vm.prank(admin);
        hub.setLimits(address(meme), 0, 0);
        vm.prank(user);
        vm.expectRevert("token has no limits");
        vault.shield(IERC20(address(meme)), 1 ether, 1, 1, "");
        // a listed token may be unlimited on purpose
        vm.prank(admin);
        hub.setLimits(address(tokenA), 0, 0);
        _deposit(tokenA, 1 ether);
    }

    // ---------------------------------------------------------------- sanctions (deposits only)

    function test_sanctionedDepositorRefusedWithdrawalsOpen() public {
        address bad = makeAddr("sanctioned");
        TestSanctionsOracle list = new TestSanctionsOracle();
        vm.prank(admin);
        guard.setSanctionsOracle(address(list));
        list.set(bad, true);
        tokenA.mint(bad, 10 ether);
        vm.startPrank(bad);
        tokenA.approve(address(vault), type(uint256).max);
        vm.expectRevert("depositor not allowed");
        vault.shield(IERC20(address(tokenA)), 1 ether, 1, 1, "");
        vm.stopPrank();
        _deposit(tokenA, 1 ether); // others unaffected
        // withdrawing TO a sanctioned address is not screened (never blocked)
        _withdraw(address(tokenA), 1 ether, bad);
        assertGt(tokenA.balanceOf(bad), 0);
    }

    function test_brokenOracleFailsClosedForDepositsOnly() public {
        address oracle = address(new RevertingOracle());
        vm.prank(admin);
        guard.setSanctionsOracle(oracle);
        vm.prank(user);
        vm.expectRevert("depositor not allowed");
        vault.shield(IERC20(address(tokenA)), 1 ether, 1, 1, "");
        _withdraw(address(tokenA), 10 ether, recipient);
        assertGt(tokenA.balanceOf(recipient), 0);
    }

    // ---------------------------------------------------------------- deposits are free

    /// whatever the admin sets (any deposit fee up to the cap), a deposit charges nothing:
    /// shield, shieldTwo and a proof deposit move exactly the amount and the fee router gets nothing
    function testFuzz_depositNeverChargesAFee(uint16 shieldBps, uint16 unshieldBps, uint96 amount) public {
        shieldBps = uint16(bound(shieldBps, 0, 100));
        unshieldBps = uint16(bound(unshieldBps, 0, 100));
        amount = uint96(bound(amount, 1, 1_000 ether));
        vm.startPrank(admin);
        hub.setFees(shieldBps, unshieldBps);
        vm.stopPrank();
        address router = hub.feeRouter();
        uint256 r0 = tokenA.balanceOf(router);
        uint256 u0 = tokenA.balanceOf(user);
        _deposit(tokenA, amount);
        vm.prank(user);
        vault.shieldTwo(IERC20(address(tokenA)), StratumVault.ShieldNote(amount, 1, 1, ""), StratumVault.ShieldNote(1, 2, 2, ""));
        // a deposit through transact (proof path)
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 0, address(0));
        e.extAmount = int256(uint256(amount));
        e.recipient = address(0);
        p.publicAmount = vault.calculatePublicAmount(e.extAmount, 0);
        p.extDataHash = vault.hashExtData(e);
        vm.prank(user);
        vault.transact(p, e);
        assertEq(u0 - tokenA.balanceOf(user), uint256(amount) * 3 + 1, "the depositor paid exactly the amounts");
        assertEq(tokenA.balanceOf(router), r0, "no deposit fee");
    }


    /// A withdrawal that is normal now stays normal (paid in the same tx) after ANY single admin or guardian action
    /// taken right before it: limit changes, guardian changes, pause, fees, fee router, adapters,
    /// token blocking, deposit limits, allowlist mode, a broken sanctions oracle.
    function testFuzz_normalWithdrawalNeverBlockedByAdmin(uint256 amount, uint8 action, uint128 x, uint128 y, address z) public {
        amount = bound(amount, 1, 1_000 ether);
        vm.assume(z != address(0) && z != address(vault) && z != address(tokenA));
        assertTrue(vault.isNormalExit(address(tokenA), amount));
        _hostile(action, x, y, z);
        uint256 before = tokenA.balanceOf(recipient);
        uint256 count = vault.exitCount();
        _withdraw(address(tokenA), amount, recipient);
        assertEq(vault.exitCount(), count, "normal withdrawal was queued");
        assertGe(tokenA.balanceOf(recipient) - before, amount - amount / 100, "paid at once, fee at most 1%");
    }

    function _hostile(uint8 action, uint128 x, uint128 y, address z) internal {
        vm.startPrank(admin);
        uint8 a = action % 13;
        if (a == 0) vault.setExitLimits(address(tokenA), x, y);
        else if (a == 1) vault.setExitLimits(address(0), x, y);
        else if (a == 2) vault.setGuardian(z);
        else if (a == 3) hub.setDepositsPaused(true);
        else if (a == 4) hub.setFees(100, 100);
        else if (a == 5) hub.setFeeRouter(z);
        else if (a == 6) vault.setExitLimits(address(tokenA), 0, 0);
        else if (a == 7) hub.setAdapter(recipient, true);
        else if (a == 8) vault.setToken(address(tokenA), false, true);
        else if (a == 9) hub.setLimits(address(tokenA), 1, 1);
        else if (a == 10) guard.setAllowlistOnly(true);
        else if (a == 11) guard.setSanctionsOracle(oracleDown);
        else vault.setTokenVerifier(z);
        vm.stopPrank();
        // and the guardian stops everything it can
        vm.startPrank(vault.guardian());
        for (uint256 i; i < vault.exitCount(); i++) {
            if (!vault.exits(i).done) try vault.stopExit(i) {} catch {}
        }
        vm.stopPrank();
    }

    function testFuzz_largeExitAlwaysReleasableUnlessStopped(uint256 amount, uint256 wait) public {
        amount = bound(amount, 1_000 ether + 1, 40_000 ether);
        wait = bound(wait, 24 hours, 365 days);
        _withdraw(address(tokenA), amount, recipient);
        assertEq(vault.exitCount(), 1);
        vm.prank(admin);
        hub.setDepositsPaused(true); // admin actions do not touch queued exits
        vm.warp(block.timestamp + wait);
        vault.releaseExit(0);
        assertGe(tokenA.balanceOf(recipient), amount - amount / 100);
    }
}

// -------------------------------------------------------------------- invariant

/// Random deposits, withdrawals (normal and large), releases, time jumps, hostile admin and guardian actions.
contract ExitHandler is VaultExitsBase {
    bool public normalBlocked; // a withdrawal reported as normal was queued, reverted or underpaid
    bool public releaseBlocked; // an exit past its delay, not stopped, could not be released
    uint256 public ghostIn;
    uint256 public ghostOut;

    constructor(TestHub _hub, TestGuard _guard, StratumVault _vault, MockERC20 _a, address _admin, address _guardian) {
        hub = _hub;
        guard = _guard;
        vault = _vault;
        tokenA = _a;
        admin = _admin;
        guardianKey = _guardian;
        tokenA.mint(user, type(uint128).max);
        vm.prank(user);
        tokenA.approve(address(vault), type(uint256).max);
    }

    function deposit(uint256 amount) external {
        amount = bound(amount, 1 ether, 5_000 ether);
        vm.prank(user);
        try vault.shield(IERC20(address(tokenA)), amount, 1, 1, "") {
            ghostIn += amount;
        } catch {} // deposits MAY be refused (pause, allowlist, limits, oracle)
    }

    function withdraw(uint256 amount) external {
        uint256 free = tokenA.balanceOf(address(vault)) - vault.queuedTotal(address(tokenA));
        if (free == 0) return;
        amount = bound(amount, 1, free);
        bool normal = vault.isNormalExit(address(tokenA), amount);
        uint256 before = tokenA.balanceOf(recipient);
        uint256 count = vault.exitCount();
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), amount, recipient);
        try vault.transact(p, e) {
            if (normal) {
                if (vault.exitCount() != count || tokenA.balanceOf(recipient) - before < amount - amount / 100) normalBlocked = true;
                ghostOut += amount;
            } else if (vault.exitCount() != count + 1) {
                normalBlocked = true; // a large exit must be queued, never lost
            }
        } catch {
            normalBlocked = true; // no withdrawal may ever revert
        }
    }

    function release(uint256 id) external {
        uint256 n = vault.exitCount();
        if (n == 0) return;
        id = bound(id, 0, n - 1);
        VaultExitsLib.Exit memory x = vault.exits(id);
        bool due = !x.done && (!x.stopped || block.timestamp >= x.stoppedUntil) && block.timestamp >= x.releaseAt;
        try vault.releaseExit(id) {
            ghostOut += x.amount;
        } catch {
            if (due) releaseBlocked = true;
        }
    }

    function warp(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1 minutes, 3 days));
    }

    function hostileAdmin(uint8 action, uint128 x, uint128 y, address z) external {
        if (z == address(0) || z == address(vault) || z == address(tokenA)) z = address(0xdead);
        vm.startPrank(admin);
        uint8 a = action % 12;
        if (a == 0) vault.setExitLimits(address(tokenA), x % 10_000 ether, y % 50_000 ether);
        else if (a == 1) vault.setGuardian(z);
        else if (a == 2) hub.setDepositsPaused(x % 2 == 0);
        else if (a == 3) hub.setFees(uint16(x % 101), uint16(y % 101));
        else if (a == 4) hub.setFeeRouter(z);
        else if (a == 5) vault.setExitLimits(address(tokenA), 0, 0);
        else if (a == 6) hub.setAdapter(recipient, x % 2 == 0);
        else if (a == 7) vault.setToken(address(tokenA), x % 2 == 0, y % 2 == 0);
        else if (a == 8) hub.setLimits(address(tokenA), x, y);
        else if (a == 9) guard.setAllowlistOnly(x % 2 == 0);
        else if (a == 10) guard.setSanctionsOracle(x % 2 == 0 ? oracleDown : address(0));
        else vault.setTokenVerifier(z);
        vm.stopPrank();
    }

    function guardianStops(uint256 id, bool resume) external {
        uint256 n = vault.exitCount();
        if (n == 0) return;
        id = bound(id, 0, n - 1);
        if (vault.exits(id).done) return;
        vm.prank(vault.guardian());
        if (resume) try vault.resumeExit(id) {} catch {}
        else try vault.stopExit(id) {} catch {}
    }
}

contract VaultExitInvariants is VaultExitsBase {
    ExitHandler handler;

    function setUp() public {
        _setUpVault();
        handler = new ExitHandler(hub, guard, vault, tokenA, admin, guardianKey);
        targetContract(address(handler));
    }

    function invariant_normalWithdrawalNeverBlocked() public view {
        assertFalse(handler.normalBlocked(), "a normal withdrawal was blocked, queued or underpaid");
    }

    function invariant_dueExitAlwaysReleasable() public view {
        assertFalse(handler.releaseBlocked(), "an exit past its delay could not be released");
    }

    function invariant_vaultHoldsWhatItOwes() public view {
        assertEq(tokenA.balanceOf(address(vault)), handler.ghostIn() - handler.ghostOut(), "accounting");
        assertLe(vault.queuedTotal(address(tokenA)), tokenA.balanceOf(address(vault)), "queued exits are covered");
    }
}
