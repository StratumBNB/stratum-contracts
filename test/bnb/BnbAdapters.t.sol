// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {VaultSwapAdapter} from "../../contracts/vault/VaultSwapAdapter.sol";
import {AsterFundingAdapter, IAsterVault} from "../../contracts/vault/AsterFundingAdapter.sol";
import {OpenFourRouter, IOpenFourCore} from "../../contracts/periphery/OpenFourRouter.sol";
import {MockAsterVault} from "../mocks/MockAsterVault.sol";
import {TestToken} from "../mocks/TestToken.sol";
import {IWETH} from "../../contracts/interfaces/IExternal.sol";
import {IStratumHub, IStratumVault} from "../../contracts/interfaces/IStratum.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";
import {MockERC20, MockWBNB} from "../mocks/Mocks.sol";

/// OpenFour Core as measured on a BSC-testnet fork: buyByBudget spends at most the
/// budget and refunds the unspent rest to msg.sender; the bought tokens go to msg.sender; sell pulls `amount` with
/// transferFrom and pays WBNB (options bit 0) to msg.sender. `refundBps` models the rounding dust or a graduation.
contract MockOpenFourCore {
    MockWBNB public immutable wbnb;
    MockERC20 public immutable meme;
    uint256 public refundBps = 1; // 0.01% of the budget comes back
    uint256 public rate = 1000; // tokens per native unit

    constructor(MockWBNB _wbnb, MockERC20 _meme) {
        wbnb = _wbnb;
        meme = _meme;
    }

    receive() external payable {}

    function wrappedNative() external view returns (address) {
        return address(wbnb);
    }

    function setRefundBps(uint256 b) external {
        refundBps = b;
    }

    function buyByBudget(address token, uint256 maxPayAmount, uint256 minAmountOut, uint256, bytes calldata) external payable {
        require(token == address(meme) && msg.value >= maxPayAmount, "CoreErrInsufficientNative");
        uint256 refund = (maxPayAmount * refundBps) / 10_000 + (msg.value - maxPayAmount);
        uint256 spent = msg.value - refund;
        uint256 out = spent * rate;
        require(out >= minAmountOut, "CoreErrSlippage");
        meme.mint(msg.sender, out);
        (bool ok,) = msg.sender.call{value: refund}("");
        require(ok, "CoreErrNativeRefundFailed");
    }

    function sell(address token, uint256 amount, uint256 minReceiveAmount, uint256 options, bytes calldata) external {
        require(token == address(meme), "unknown");
        meme.transferFrom(msg.sender, address(this), amount);
        uint256 out = amount / rate;
        require(out >= minReceiveAmount, "CoreErrSlippage");
        require(options & 1 == 1, "native payout not modelled");
        wbnb.deposit{value: out}();
        wbnb.transfer(msg.sender, out);
    }
}

/// AsterFundingAdapter, OpenFourRouter (through VaultSwapAdapter) and the test tokens, on a vault with an accept-all
/// verifier (the proof system is covered by the real-proof suites)
contract BnbAdaptersTest is VaultExitsBase {
    address constant ASTER_NATIVE = 0xfdAE1bA7C826aBDc4c99903c8056f82a1A04a615;

    MockAsterVault aster;
    AsterFundingAdapter funding;
    address account = makeAddr("one-time aster account");
    address treasury = makeAddr("treasury");

    MockWBNB wbnb;
    MockERC20 memeToken;
    MockOpenFourCore core;
    OpenFourRouter router;
    VaultSwapAdapter swap;

    function setUp() public {
        _setUpVault();
        address[] memory cur = new address[](2);
        cur[0] = address(tokenA);
        cur[1] = ASTER_NATIVE;
        aster = new MockAsterVault(admin, cur);
        funding = new AsterFundingAdapter(IStratumHub(address(hub)), address(vault), IAsterVault(address(aster)));

        wbnb = new MockWBNB();
        memeToken = new MockERC20("Test Frog", "TFROG");
        memeToken.mint(address(0xb0b), 1); // non-zero supply for the token verifier
        core = new MockOpenFourCore(wbnb, memeToken);
        vm.deal(address(core), 100 ether);
        router = new OpenFourRouter(IOpenFourCore(address(core)), IStratumHub(address(hub)));
        swap = new VaultSwapAdapter(IStratumHub(address(hub)), IStratumVault(address(vault)), IWETH(address(wbnb)), address(0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768));

        vm.startPrank(admin);
        hub.setFeeRouter(treasury); // on BSC testnet the fee router is the treasury wallet (it takes native dust too)
        hub.setFees(0, 30); // the 0.3% withdraw fee, also charged by the Aster funding adapter
        funding.setCurrency(address(tokenA), true);
        hub.setAdapter(address(funding), true);
        vault.setExitAdapter(address(funding), true);
        vault.setToken(address(wbnb), true, false);
        hub.setAdapter(address(swap), true);
        swap.setTarget(address(router), true);
        vm.stopPrank();

        _deposit(tokenA, 50_000 ether);
        vm.deal(user, 100 ether);
        vm.startPrank(user);
        wbnb.deposit{value: 50 ether}();
        wbnb.approve(address(vault), type(uint256).max);
        vault.shield(IERC20(address(wbnb)), 50 ether, 1, 1, "");
        vm.stopPrank();
    }

    function _adapterTx(address token, uint256 amount, address adapter, bytes memory data) internal {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(token, amount, adapter);
        e.adapterData = data;
        p.extDataHash = vault.hashExtData(e);
        vault.transact(p, e);
    }

    // ------------------------------------------------------------ Aster funding

    function test_asterFundingCreditsTheOneTimeAccount() public {
        uint256 routerBefore = tokenA.balanceOf(treasury);
        _adapterTx(address(tokenA), 100 ether, address(funding), abi.encode(account, uint256(1)));
        uint256 fee = (100 ether * 30) / 10_000; // the withdraw fee, 0.3%
        assertEq(fee, hub.unshieldFee(account, 100 ether), "same fee as a direct withdrawal");
        assertEq(aster.credited(address(tokenA), account), 100 ether - fee, "credited on Aster for the account");
        assertEq(tokenA.balanceOf(address(aster)), 100 ether - fee, "Aster vault holds it");
        assertEq(tokenA.balanceOf(treasury) - routerBefore, fee, "fee to the fee router");
        assertEq(tokenA.balanceOf(address(funding)), 0, "adapter keeps nothing");
        assertEq(tokenA.balanceOf(account), 0, "the account never holds the tokens on BSC");
        assertEq(tokenA.allowance(address(funding), address(aster)), 0, "approval cleared");
    }

    function test_asterFundingObeysTheExitLimits() public {
        // listed limits 1,000 per exit / 5,000 per day: an exit adapter cannot be queued, it reverts above them
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 1_001 ether, address(funding));
        e.adapterData = abi.encode(account, uint256(1));
        p.extDataHash = vault.hashExtData(e);
        vm.expectRevert();
        vault.transact(p, e);
    }

    /// Aster's vault answers without taking the money: the funding reverts, nothing stays in the adapter
    function test_asterFundingNotPulledReverts() public {
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 10 ether, address(funding));
        e.adapterData = abi.encode(account, uint256(1));
        p.extDataHash = vault.hashExtData(e);
        vm.mockCall(address(aster), abi.encodeWithSelector(MockAsterVault.depositFor.selector), "");
        vm.expectRevert("deposit not pulled");
        vault.transact(p, e);
    }

    function test_asterFundingRefusesBadInput() public {
        // a contract cannot sign Aster API requests: the account must be a plain address
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(tokenA), 10 ether, address(funding));
        e.adapterData = abi.encode(address(vault), uint256(1));
        p.extDataHash = vault.hashExtData(e);
        vm.expectRevert("account must be a plain address");
        vault.transact(p, e);
        // a token the admin did not list
        _deposit(meme, 1_000 ether);
        (p, e) = _withdrawArgs(address(meme), 10 ether, address(funding));
        e.adapterData = abi.encode(account, uint256(1));
        p.extDataHash = vault.hashExtData(e);
        vm.expectRevert("currency not listed");
        vault.transact(p, e);
        // only the vault calls onUnshield
        vm.expectRevert("only vault");
        funding.onUnshield(IERC20(address(tokenA)), 1, abi.encode(account, uint256(1)));
    }

    function test_asterFundingAdminOnly() public {
        vm.expectRevert("only admin");
        funding.setCurrency(address(meme), true);
        vm.expectRevert("only admin");
        funding.rescue(address(tokenA), user, 1);
    }

    /// @dev funding perps is never a cheaper way out than a withdrawal (it charges hub.unshieldFee)
    function test_asterFundingChargesTheWithdrawFee() public {
        assertEq(funding.fundingFee(account, 1_000 ether), hub.unshieldFee(account, 1_000 ether));
        vm.prank(admin);
        hub.setFees(0, 80);
        assertEq(funding.fundingFee(account, 1_000 ether), 8 ether, "follows the hub's withdraw fee");
        // a hub answering more than 1% is capped; a hub that cannot answer costs nothing (never blocks the exit)
        vm.mockCall(address(hub), abi.encodeWithSelector(hub.unshieldFee.selector), abi.encode(500 ether));
        assertEq(funding.fundingFee(account, 1_000 ether), 10 ether, "capped at 1%");
        vm.clearMockedCalls();
        vm.mockCallRevert(address(hub), abi.encodeWithSelector(hub.unshieldFee.selector), "down");
        assertEq(funding.fundingFee(account, 1_000 ether), 0, "no fee when the hub cannot answer");
        vm.clearMockedCalls();
        // end to end at 0.8%
        uint256 before = tokenA.balanceOf(treasury);
        _adapterTx(address(tokenA), 100 ether, address(funding), abi.encode(account, uint256(1)));
        assertEq(tokenA.balanceOf(treasury) - before, 0.8 ether);
        assertEq(aster.credited(address(tokenA), account), 99.2 ether);
    }

    function test_mockAsterVaultMatchesTheRealInterface() public {
        // the selectors the real BSC vault exposes (docs/adapters.md)
        assertEq(MockAsterVault.depositFor.selector, bytes4(keccak256("depositFor(address,address,uint256,uint256)")));
        assertEq(MockAsterVault.deposit.selector, bytes4(keccak256("deposit(address,uint256,uint256)")));
        assertEq(MockAsterVault.depositNative.selector, bytes4(keccak256("depositNative(uint256)")));
        // unsupported currency: CurrencyNotSupport, like the real one
        vm.prank(user);
        vm.expectRevert(MockAsterVault.CurrencyNotSupport.selector);
        aster.depositFor(address(meme), account, 1, 1);
        // native through the placeholder
        vm.prank(user);
        aster.depositFor{value: 1 ether}(ASTER_NATIVE, account, 1 ether, 1000);
        assertEq(aster.credited(ASTER_NATIVE, account), 1 ether);
        // the validators' payout back to the account
        vm.prank(admin);
        aster.payout(ASTER_NATIVE, account, account, 0.4 ether);
        assertEq(account.balance, 0.4 ether);
        assertEq(aster.credited(ASTER_NATIVE, account), 0.6 ether);
    }

    // ------------------------------------------------------------ OpenFour router (memes)

    function _memeOrder(bytes memory callData, bool nativeIn, address tokenOut, uint256 minOut)
        internal
        pure
        returns (bytes memory)
    {
        VaultSwapAdapter.Order memory o;
        o.target = address(0); // set by the caller
        o.callData = callData;
        o.nativeIn = nativeIn;
        o.tokenOut = IERC20(tokenOut);
        o.minOut = minOut;
        o.notePubkey = 7;
        o.blinding = 8;
        return abi.encode(o);
    }

    function _order(bytes memory callData, bool nativeIn, address tokenOut, uint256 minOut) internal view returns (bytes memory) {
        VaultSwapAdapter.Order memory o = abi.decode(_memeOrder(callData, nativeIn, tokenOut, minOut), (VaultSwapAdapter.Order));
        o.target = address(router);
        return abi.encode(o);
    }

    function test_openFourBuyThroughTheSwapAdapter() public {
        uint256 amount = 1 ether;
        uint256 net = amount - (amount * 30) / 10_000; // 0.3% swap fee
        uint32 before = vault.nextIndex();
        uint256 treasuryBefore = treasury.balance;
        _adapterTx(address(wbnb), amount, address(swap), _order(abi.encodeCall(OpenFourRouter.buy, (address(memeToken), 1, block.timestamp)), true, address(memeToken), 1));
        uint256 dust = (net * 1) / 10_000;
        assertEq(memeToken.balanceOf(address(vault)), (net - dust) * 1000, "meme shielded back into the vault");
        assertEq(vault.nextIndex(), before + 4 + 2, "transact outputs + the shielded note");
        assertEq(treasury.balance - treasuryBefore, dust, "rounding refund to the fee router");
        assertEq(address(router).balance, 0, "router keeps nothing");
        assertEq(address(swap).balance, 0, "adapter keeps nothing");
    }

    function test_openFourPartialFillAtGraduationReverts() public {
        core.setRefundBps(5_000); // the curve ran out: half the budget came back
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(wbnb), 1 ether, address(swap));
        e.adapterData = _order(abi.encodeCall(OpenFourRouter.buy, (address(memeToken), 1, block.timestamp)), true, address(memeToken), 1);
        p.extDataHash = vault.hashExtData(e);
        vm.expectRevert("partial fill");
        vault.transact(p, e);
    }

    function test_openFourSellThroughTheSwapAdapter() public {
        // a meme note in the vault (admitted by the verifier under the default limits)
        memeToken.mint(user, 10_000 ether);
        vm.startPrank(user);
        memeToken.approve(address(vault), type(uint256).max);
        vault.shield(IERC20(address(memeToken)), 10_000 ether, 1, 1, "");
        vm.stopPrank();
        uint256 amount = 1_000 ether;
        uint256 net = amount - (amount * 30) / 10_000;
        uint256 wBefore = wbnb.balanceOf(address(vault));
        vm.deal(address(core), 100 ether);
        _adapterTx(
            address(memeToken),
            amount,
            address(swap),
            _order(abi.encodeCall(OpenFourRouter.sell, (address(memeToken), net, 1, block.timestamp)), false, address(wbnb), 1)
        );
        assertEq(wbnb.balanceOf(address(vault)) - wBefore, net / 1000, "WBNB shielded back");
        assertEq(memeToken.balanceOf(address(router)), 0);
        assertEq(memeToken.allowance(address(router), address(core)), 0, "approval cleared");
    }

    /// regression: a proof for a curve trade dies with its deadline,
    /// so nobody holding it can run it later at a stale minOut
    function test_openFourStaleOrderReverts() public {
        uint256 deadline = block.timestamp + 120;
        (StratumVault.Proof memory p, StratumVault.ExtData memory e) = _withdrawArgs(address(wbnb), 1 ether, address(swap));
        e.adapterData = _order(abi.encodeCall(OpenFourRouter.buy, (address(memeToken), 1, deadline)), true, address(memeToken), 1);
        p.extDataHash = vault.hashExtData(e);
        vm.warp(deadline + 1);
        vm.expectRevert("expired");
        vault.transact(p, e);
        vm.expectRevert("expired");
        router.sell(address(memeToken), 1, 0, deadline);
    }

    function test_openFourRouterRefusesStrangers() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(router).call{value: 1}("");
        assertFalse(ok, "only Core may send native");
    }

    // ------------------------------------------------------------ test tokens

    function test_testTokensDecimalsAndFaucet() public {
        TestToken usdt = new TestToken("Test USDT", "USDT", 18, 1_000e18, address(this), admin, 1_000e18);
        TestToken usdc = new TestToken("Test USDC", "USDC", 6, 1_000e6, address(this), admin, 1_000e6);
        assertEq(usdt.decimals(), 18);
        assertEq(usdc.decimals(), 6);
        vm.warp(1_800_000_000);
        vm.prank(user);
        usdt.faucet();
        assertEq(usdt.balanceOf(user), 1_000e18);
        vm.prank(user);
        vm.expectRevert("faucet cooldown");
        usdt.faucet();
        vm.warp(block.timestamp + 1 days);
        vm.prank(user);
        usdt.faucet();
        assertEq(usdt.balanceOf(user), 2_000e18);
        vm.expectRevert("only owner");
        usdc.mint(user, 1);
        vm.prank(admin);
        usdc.mint(user, 5e6);
        assertEq(usdc.balanceOf(user), 5e6);
    }
}
