// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {VaultSwapAdapter} from "../contracts/vault/VaultSwapAdapter.sol";
import {IWETH} from "../contracts/interfaces/IExternal.sol";
import {IStratumHub, IStratumVault} from "../contracts/interfaces/IStratum.sol";
import {MockERC20, MockExactInRouter, MockRouter, MockPermit2, MockPermit2ExactInRouter} from "./mocks/Mocks.sol";

contract TwoLegMockHub {
    address public owner;
    address public feeRouter;

    constructor(address o, address f) {
        (owner, feeRouter) = (o, f);
    }
}

/// @dev Stand-in for StratumVault's adapter flow: sends `amount` to the adapter, calls onUnshield, takes the shield
contract TwoLegMockVault {
    struct Shield {
        address token;
        uint256 amount;
        uint256 notePubkey;
    }

    Shield public last;
    uint256 public shields;

    function isTokenAllowed(address) external pure returns (bool) {
        return true;
    }

    function unshield(VaultSwapAdapter adapter, IERC20 token, uint256 amount, bytes calldata data) external {
        token.transfer(address(adapter), amount);
        adapter.onUnshield(token, amount, data);
    }

    function shield(IERC20 token, uint256 amount, uint256 notePubkey, uint256, bytes calldata) external {
        token.transferFrom(msg.sender, address(this), amount);
        last = Shield(address(token), amount, notePubkey);
        shields++;
    }
}

/// Two-leg orders of VaultSwapAdapter (SwapLeg2): tokenIn -leg 1-> mid -leg 2-> tokenOut in one unshield.
contract TwoLegSwapTest is Test {
    address admin = makeAddr("admin");
    address feeRouter = makeAddr("feeRouter");

    TwoLegMockVault vault;
    VaultSwapAdapter adapter;
    MockERC20 wbnb;
    MockERC20 cake;
    MockERC20 meme;
    MockExactInRouter pancake; // leg WBNB <-> CAKE
    MockExactInRouter launchpad; // leg CAKE <-> MEME
    MockExactInRouter rogue; // not whitelisted

    uint256 constant AMOUNT = 1 ether;
    uint256 constant NET = AMOUNT - (AMOUNT * 30) / 10_000; // after the 0.3% adapter fee
    uint256 constant OFFSET = 68; // amountIn word of MockExactInRouter.swapExactIn

    function setUp() public {
        vault = new TwoLegMockVault();
        wbnb = new MockERC20("Wrapped BNB", "WBNB");
        cake = new MockERC20("PancakeSwap Token", "CAKE");
        meme = new MockERC20("Meme", "MEME");
        adapter = new VaultSwapAdapter(
            IStratumHub(address(new TwoLegMockHub(admin, feeRouter))), IStratumVault(address(vault)), IWETH(address(wbnb)), 0x000000000022D473030F116dDEE9F6B43aC78BA3
        );
        pancake = new MockExactInRouter();
        launchpad = new MockExactInRouter();
        rogue = new MockExactInRouter();
        pancake.setRate(280, 1); // 1 WBNB = 280 CAKE
        launchpad.setRate(1000, 1); // 1 CAKE = 1000 MEME
        vm.startPrank(admin);
        adapter.setTarget(address(pancake), true);
        adapter.setTarget(address(launchpad), true);
        vm.stopPrank();
        wbnb.mint(address(vault), 100 ether);
        meme.mint(address(vault), 1_000_000 ether);
    }

    // ------------------------------------------------------------ helpers

    function _call(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut) internal view returns (bytes memory) {
        return abi.encodeCall(MockExactInRouter.swapExactIn, (tokenIn, tokenOut, amountIn, minOut, address(adapter)));
    }

    function _buyOrder(uint256 minOut) internal view returns (VaultSwapAdapter.Order memory o) {
        o.target = address(pancake);
        o.callData = _call(address(wbnb), address(cake), NET, 0);
        o.tokenOut = IERC20(address(meme));
        o.minOut = minOut;
        o.notePubkey = 42;
        o.encryptedOutput = hex"c0ffee";
        o.mid = IERC20(address(cake));
        o.target2 = address(launchpad);
        o.callData2 = _call(address(cake), address(meme), 0, minOut); // amountIn written by the adapter
        o.amountOffset2 = OFFSET;
    }

    function _sellOrder(uint256 amountIn, uint256 minOut) internal view returns (VaultSwapAdapter.Order memory o) {
        o.target = address(launchpad);
        o.callData = _call(address(meme), address(cake), amountIn - (amountIn * 30) / 10_000, 0);
        o.tokenOut = IERC20(address(wbnb));
        o.minOut = minOut;
        o.notePubkey = 7;
        o.mid = IERC20(address(cake));
        o.target2 = address(pancake);
        o.callData2 = _call(address(cake), address(wbnb), 0, minOut);
        o.amountOffset2 = OFFSET;
    }

    function _run(IERC20 tokenIn, uint256 amount, VaultSwapAdapter.Order memory o) internal returns (uint256 gasUsed) {
        bytes memory data = abi.encode(o);
        uint256 g0 = gasleft();
        vault.unshield(adapter, tokenIn, amount, data);
        gasUsed = g0 - gasleft();
    }

    function _assertAdapterEmpty() internal view {
        assertEq(wbnb.balanceOf(address(adapter)), 0, "WBNB left in adapter");
        assertEq(cake.balanceOf(address(adapter)), 0, "CAKE left in adapter");
        assertEq(meme.balanceOf(address(adapter)), 0, "MEME left in adapter");
        assertEq(wbnb.allowance(address(adapter), address(pancake)), 0);
        assertEq(cake.allowance(address(adapter), address(launchpad)), 0);
        assertEq(cake.allowance(address(adapter), address(pancake)), 0);
        assertEq(meme.allowance(address(adapter), address(launchpad)), 0);
    }

    // ------------------------------------------------------------ happy paths

    function test_twoLegBuy_shieldsFinalOutput() public {
        uint256 expected = NET * 280 * 1000;
        uint256 gasUsed = _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(expected));
        (address token, uint256 amount, uint256 key) = vault.last();
        assertEq(token, address(meme));
        assertEq(amount, expected);
        assertEq(key, 42);
        assertEq(vault.shields(), 1);
        assertEq(wbnb.balanceOf(feeRouter), AMOUNT - NET); // 0.3% fee in the input asset
        assertEq(wbnb.balanceOf(address(pancake)), NET); // all of the input spent on leg 1
        assertEq(cake.balanceOf(address(launchpad)), NET * 280); // all of leg 1's output spent on leg 2
        _assertAdapterEmpty();
        emit log_named_uint("gas: two-leg buy (mock routers, adapter only)", gasUsed);
    }

    function test_twoLegSell_shieldsWbnb() public {
        uint256 amountIn = 5_000 ether;
        uint256 net = amountIn - (amountIn * 30) / 10_000;
        launchpad.setRate(1, 1000); // 1000 MEME = 1 CAKE
        pancake.setRate(1, 280); // 280 CAKE = 1 WBNB
        uint256 expected = ((net / 1000) * 1) / 280;
        _run(IERC20(address(meme)), amountIn, _sellOrder(amountIn, expected));
        (address token, uint256 amount,) = vault.last();
        assertEq(token, address(wbnb));
        assertEq(amount, expected);
        assertEq(meme.balanceOf(feeRouter), amountIn - net);
        _assertAdapterEmpty();
    }

    function test_singleLegOrder_unchanged_and_leg2FieldsIgnored() public {
        MockRouter r = new MockRouter();
        vm.prank(admin);
        adapter.setTarget(address(r), true);
        r.setTokenIn(IERC20(address(wbnb)));
        VaultSwapAdapter.Order memory o;
        o.target = address(r);
        o.callData = abi.encodeCall(MockRouter.swap, (address(0), address(meme), 0));
        o.tokenOut = IERC20(address(meme));
        o.minOut = NET * 2;
        // garbage in the leg 2 fields: ignored while mid == 0
        o.target2 = address(rogue);
        o.callData2 = hex"deadbeef";
        o.amountOffset2 = 1;
        uint256 gasUsed = _run(IERC20(address(wbnb)), AMOUNT, o);
        (, uint256 amount,) = vault.last();
        assertEq(amount, NET * 2);
        _assertAdapterEmpty();
        emit log_named_uint("gas: single-leg order (mock router, adapter only)", gasUsed);
    }

    function test_donatedMid_isNotSwept_andDoesNotBreakTheOrder() public {
        cake.mint(address(adapter), 123); // someone sends the intermediate token to the adapter
        uint256 expected = NET * 280 * 1000;
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(expected));
        (, uint256 amount,) = vault.last();
        assertEq(amount, expected); // leg 2 swapped exactly what leg 1 delivered
        assertEq(cake.balanceOf(address(adapter)), 123); // the donation stays (admin rescue)
    }

    function testFuzz_twoLeg_exactAmounts(uint96 amount, uint16 r1, uint16 r2) public {
        vm.assume(amount > 10_000);
        r1 = uint16(bound(r1, 1, 5_000));
        r2 = uint16(bound(r2, 1, 5_000));
        pancake.setRate(r1, 7);
        launchpad.setRate(r2, 3);
        wbnb.mint(address(vault), amount);
        uint256 net = uint256(amount) - (uint256(amount) * 30) / 10_000;
        uint256 mid = (net * r1) / 7;
        vm.assume(mid > 0);
        uint256 expected = (mid * r2) / 3;
        vm.assume(expected > 0);
        VaultSwapAdapter.Order memory o = _buyOrder(expected);
        o.callData = _call(address(wbnb), address(cake), net, 0);
        _run(IERC20(address(wbnb)), amount, o);
        (, uint256 got,) = vault.last();
        assertEq(got, expected);
        _assertAdapterEmpty();
    }

    // ------------------------------------------------------------ rejections

    function test_slippage_onFinalOutput() public {
        uint256 expected = NET * 280 * 1000;
        VaultSwapAdapter.Order memory o = _buyOrder(expected + 1);
        o.callData2 = _call(address(cake), address(meme), 0, 0); // the router itself does not check
        vm.expectRevert("slippage");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_intermediateLeftover_reverts() public {
        launchpad.setPullBps(9_999); // leg 2 router leaves some of the intermediate token behind
        vm.expectRevert("mid leftover");
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(1));
    }

    function test_leg1PartialFill_reverts() public {
        pancake.setPullBps(9_000);
        vm.expectRevert("partial fill");
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(1));
    }

    function test_leg1OutputZero_reverts() public {
        pancake.setRate(0, 1);
        vm.expectRevert("leg 1 output zero");
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(1));
    }

    function test_nonWhitelistedLeg2Target_reverts() public {
        VaultSwapAdapter.Order memory o = _buyOrder(1);
        o.target2 = address(rogue);
        vm.expectRevert("target not allowed");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_nonWhitelistedLeg1Target_reverts() public {
        VaultSwapAdapter.Order memory o = _buyOrder(1);
        o.target = address(rogue);
        vm.expectRevert("target not allowed");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_nativeFlags_rejectedOnTwoLeg() public {
        VaultSwapAdapter.Order memory o = _buyOrder(1);
        o.nativeIn = true;
        vm.expectRevert("two-leg orders are ERC-20 only");
        _run(IERC20(address(wbnb)), AMOUNT, o);
        o.nativeIn = false;
        o.nativeOut = true;
        vm.expectRevert("two-leg orders are ERC-20 only");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_midMustDifferFromInAndOut() public {
        VaultSwapAdapter.Order memory o = _buyOrder(1);
        o.mid = IERC20(address(meme));
        vm.expectRevert("bad mid");
        _run(IERC20(address(wbnb)), AMOUNT, o);
        o.mid = IERC20(address(wbnb));
        vm.expectRevert("bad mid");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_badAmountOffset_reverts() public {
        VaultSwapAdapter.Order memory o = _buyOrder(1);
        o.amountOffset2 = 0; // would overwrite the selector
        vm.expectRevert("bad amount offset");
        _run(IERC20(address(wbnb)), AMOUNT, o);
        o.amountOffset2 = o.callData2.length - 31; // past the end
        vm.expectRevert("bad amount offset");
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_wrongAmountOffset_cannotOverspend() public {
        // offset pointing at minOut instead of amountIn: leg 2 swaps 0 and leaves the intermediate token -> revert
        VaultSwapAdapter.Order memory o = _buyOrder(0);
        o.minOut = 1;
        o.amountOffset2 = OFFSET + 32;
        vm.expectRevert(); // router: too little received / mid leftover
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_leg2Reentrancy_blocked() public {
        // leg 2 router calls back into the adapter while the order runs
        bytes memory inner = abi.encodeCall(VaultSwapAdapter.onUnshield, (IERC20(address(cake)), 1, abi.encode(_buyOrder(1))));
        launchpad.setReenter(address(adapter), inner);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(1));
        // and through the vault (the only allowed caller): still the same guard
        bytes memory viaVault = abi.encodeCall(
            TwoLegMockVault.unshield, (adapter, IERC20(address(wbnb)), 1, abi.encode(_buyOrder(1)))
        );
        launchpad.setReenter(address(vault), viaVault);
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        _run(IERC20(address(wbnb)), AMOUNT, _buyOrder(1));
    }

    function test_twoLegBuy_leg2ThroughPermit2() public {
        // Universal Router shape: leg 2 pulls the intermediate token through Permit2 (e.g. CAKE -> Ascend launch)
        deployCodeTo("test/mocks/Mocks.sol:MockPermit2", "", 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        MockPermit2ExactInRouter ur = new MockPermit2ExactInRouter();
        vm.prank(admin);
        adapter.setTarget(address(ur), true);
        VaultSwapAdapter.Order memory o = _buyOrder(NET * 280 * 2);
        o.target2 = address(ur);
        o.usePermit2Leg2 = true;
        _run(IERC20(address(wbnb)), AMOUNT, o);
        (, uint256 amount,) = vault.last();
        assertEq(amount, NET * 280 * 2);
        _assertAdapterEmpty();
        assertEq(cake.allowance(address(adapter), 0x000000000022D473030F116dDEE9F6B43aC78BA3), 0);
        (uint160 left,) = MockPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3).allowance(address(adapter), address(cake), address(ur));
        assertEq(left, 0); // Permit2 allowance cleared
        // the same router without the flag cannot pull (no Permit2 allowance): the order reverts
        o.usePermit2Leg2 = false;
        vm.expectRevert();
        _run(IERC20(address(wbnb)), AMOUNT, o);
    }

    function test_onlyVault() public {
        vm.expectRevert("only vault");
        adapter.onUnshield(IERC20(address(wbnb)), 1, abi.encode(_buyOrder(1)));
    }
}
