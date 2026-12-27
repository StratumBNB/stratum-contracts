// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {TestHub} from "../mocks/TestHub.sol";
import {VaultSwapAdapter} from "../../contracts/vault/VaultSwapAdapter.sol";
import {TicketSwapAdapter} from "../../contracts/vault/TicketSwapAdapter.sol";
import {AsterFundingAdapter, IAsterVault} from "../../contracts/vault/AsterFundingAdapter.sol";
import {SessionFundingAdapter} from "../../contracts/vault/SessionFundingAdapter.sol";
import {MockAsterVault} from "../mocks/MockAsterVault.sol";
import {IWETH} from "../../contracts/interfaces/IExternal.sol";
import {IVerifierVault} from "../../contracts/interfaces/IVerifier.sol";
import {IStratumHub, IStratumVault} from "../../contracts/interfaces/IStratum.sol";
import {MockERC20, MockRouter, MockPermit2} from "../mocks/Mocks.sol";
import {YesVerifier} from "../VaultExits.t.sol";

/// @dev a USD1-like stable: its issuer can freeze any address; a frozen address can neither send nor receive
contract FreezableStable is ERC20 {
    mapping(address => bool) public frozen;

    constructor() ERC20("Freezable USD", "FUSD") {}

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }

    function freeze(address a) external {
        frozen[a] = true;
    }

    function _update(address from, address to, uint256 v) internal override {
        require(!frozen[from] && !frozen[to], "frozen");
        super._update(from, to, v);
    }
}

/// @dev a wrapped native with the same freeze (the session adapter only takes the wrapped native)
contract FreezableWrapped is FreezableStable {
    receive() external payable {
        _mint(msg.sender, msg.value);
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 v) external {
        _burn(msg.sender, v);
        (bool ok,) = msg.sender.call{value: v}("");
        require(ok, "send failed");
    }
}

contract TicketHarness is TicketSwapAdapter {
    constructor(IStratumHub h, StratumVault v, IWETH w, address p2) TicketSwapAdapter(h, v, w, p2, "Test Tickets", "1") {}

    function swapAndShield(IERC20 tokenIn, uint256 amount, Order calldata o, Ticket memory t) external returns (uint256, uint256) {
        return _swapAndShield(tokenIn, amount, o, t);
    }
}

/// Regression test. The bug, fixed before launch: every adapter paid its fee to hub.feeRouter() with a plain
/// safeTransfer. With the treasury frozen in the input token (USD1 and other issuer-run stables can freeze any
/// address), every private swap of that token, every Aster funding in it and every session funding reverted, although
/// a plain withdrawal (StratumVault._collectUnshieldFee: try-transfer) worked.
/// The fix: the adapters try the fee transfer; if the treasury cannot take it, the fee stays with the user (swap input,
/// Aster deposit, session funds), exactly as a withdrawal does.
contract FrozenTreasuryTest is Test {
    address admin = makeAddr("admin");
    address treasury = makeAddr("treasury");
    address account = makeAddr("asterAccount");
    address session = makeAddr("session");
    TestHub hub;
    StratumVault vault;
    FreezableStable usd1;
    FreezableWrapped wnative;
    MockERC20 out;
    MockRouter router;
    VaultSwapAdapter swap;
    TicketHarness ticket;
    AsterFundingAdapter aster;
    MockAsterVault asterVault;
    SessionFundingAdapter sessionAdapter;

    function setUp() public {
        hub = new TestHub(admin, treasury, address(0));
        vault = new StratumVault(
            IVerifierVault(address(new YesVerifier())), IVerifierVault(address(new YesVerifier())), 32, 4096,
            IStratumHub(address(hub)), IVerifierVault(address(0)), 0
        );
        usd1 = new FreezableStable();
        wnative = new FreezableWrapped();
        vm.deal(address(wnative), 100 ether);
        out = new MockERC20("Out", "OUT");
        router = new MockRouter();
        router.setTokenIn(IERC20(address(usd1)));
        address p2 = address(new MockPermit2());
        swap = new VaultSwapAdapter(IStratumHub(address(hub)), IStratumVault(address(vault)), IWETH(address(wnative)), p2);
        ticket = new TicketHarness(IStratumHub(address(hub)), vault, IWETH(address(wnative)), p2);
        address[] memory cur = new address[](1);
        cur[0] = address(usd1);
        asterVault = new MockAsterVault(admin, cur);
        aster = new AsterFundingAdapter(IStratumHub(address(hub)), address(vault), IAsterVault(address(asterVault)));
        sessionAdapter = new SessionFundingAdapter(IStratumHub(address(hub)), address(vault), IWETH(address(wnative)));
        vm.startPrank(admin);
        hub.setFees(0, 30);
        hub.setAdapter(address(swap), true);
        hub.setAdapter(address(ticket), true);
        vault.setToken(address(out), true, false);
        swap.setTarget(address(router), true);
        ticket.setTarget(address(router), true);
        aster.setCurrency(address(usd1), true);
        vm.stopPrank();
        usd1.freeze(treasury); // the issuer freezes the protocol treasury
    }

    function _swapOrder() internal view returns (VaultSwapAdapter.Order memory o) {
        o.target = address(router);
        o.callData = abi.encodeCall(MockRouter.swap, (address(usd1), address(out), 0));
        o.tokenOut = IERC20(address(out));
        o.minOut = 1;
        o.notePubkey = 1;
        o.blinding = 2;
    }

    function _ticketOrder() internal view returns (TicketSwapAdapter.Order memory o) {
        o.target = address(router);
        o.callData = abi.encodeCall(MockRouter.swap, (address(usd1), address(out), 0));
        o.tokenOut = address(out);
        o.minOut = 1;
    }

    function test_frozenTreasuryDoesNotBlockPrivateSwaps() public {
        usd1.mint(address(swap), 1_000e18); // the vault unshielded 1,000 USD1 to the adapter
        vm.prank(address(vault));
        swap.onUnshield(IERC20(address(usd1)), 1_000e18, abi.encode(_swapOrder()));
        assertEq(usd1.balanceOf(address(router)), 1_000e18, "the whole amount was swapped: the fee stayed with the user");
        assertEq(out.balanceOf(address(vault)), 2_000e18, "output shielded");
        assertEq(usd1.balanceOf(treasury), 0);
        assertEq(usd1.balanceOf(address(swap)), 0, "nothing left in the adapter");
    }

    function test_frozenTreasuryDoesNotBlockTicketSwaps() public {
        usd1.mint(address(ticket), 1_000e18);
        TicketSwapAdapter.Ticket memory t;
        t.notePubkey = 1;
        t.blinding = 2;
        (uint256 got, uint256 fee) = ticket.swapAndShield(IERC20(address(usd1)), 1_000e18, _ticketOrder(), t);
        assertEq(fee, 0, "fee not taken");
        assertEq(got, 2_000e18);
        assertEq(usd1.balanceOf(address(router)), 1_000e18);
        assertEq(usd1.balanceOf(address(ticket)), 0);
    }

    function test_frozenTreasuryDoesNotBlockAsterFunding() public {
        usd1.mint(address(aster), 1_000e18);
        vm.prank(address(vault));
        aster.onUnshield(IERC20(address(usd1)), 1_000e18, abi.encode(account, uint256(1)));
        assertEq(asterVault.credited(address(usd1), account), 1_000e18, "the whole amount was deposited");
        assertEq(usd1.balanceOf(treasury), 0);
        assertEq(usd1.balanceOf(address(aster)), 0);
    }

    function test_frozenTreasuryDoesNotBlockSessionFunding() public {
        wnative.freeze(treasury);
        vm.deal(address(this), 1 ether);
        wnative.deposit{value: 1 ether}();
        wnative.transfer(address(sessionAdapter), 1 ether);
        vm.prank(address(vault));
        sessionAdapter.onUnshield(IERC20(address(wnative)), 1 ether, abi.encode(session));
        assertEq(session.balance, 1 ether, "the whole amount reached the session key");
        assertEq(wnative.balanceOf(address(sessionAdapter)), 0);
    }

    /// an unfrozen treasury still gets every fee (the change only matters when the transfer fails)
    function test_treasuryStillPaidWhenItCanReceive() public {
        FreezableStable fresh = new FreezableStable();
        router.setTokenIn(IERC20(address(fresh)));
        vm.prank(admin);
        aster.setCurrency(address(fresh), true);
        vm.prank(admin);
        asterVault.setCurrency(address(fresh), true);

        fresh.mint(address(swap), 1_000e18);
        VaultSwapAdapter.Order memory o = _swapOrder();
        o.callData = abi.encodeCall(MockRouter.swap, (address(fresh), address(out), 0));
        vm.prank(address(vault));
        swap.onUnshield(IERC20(address(fresh)), 1_000e18, abi.encode(o));
        assertEq(fresh.balanceOf(treasury), 3e18, "0.3% swap fee");

        fresh.mint(address(aster), 1_000e18);
        vm.prank(address(vault));
        aster.onUnshield(IERC20(address(fresh)), 1_000e18, abi.encode(account, uint256(1)));
        assertEq(fresh.balanceOf(treasury), 6e18, "+ 0.3% funding fee");
        assertEq(asterVault.credited(address(fresh), account), 997e18);
    }
}
