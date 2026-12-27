// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LaunchpadTokenVerifier} from "../../contracts/LaunchpadTokenVerifier.sol";
import {TestLaunchpad, LaunchToken} from "../mocks/TestLaunchpad.sol";
import {TestToken} from "../mocks/TestToken.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";
import {MockERC20} from "../mocks/Mocks.sol";

/// @dev OpenFour Core's `tokens(address)` getter: the same 20-field tuple as the live Core (strings included)
contract MockOpenFourTokens {
    struct RuntimeConfig {
        uint32 version;
        address creator;
        uint256 presetId;
        address token;
        string name;
        string symbol;
        uint256 maxSupply;
        uint256 saleAmount;
        uint256 raiseAmount;
        address quoteAsset;
        address vault;
        address curveModule;
        address tradeModule;
        address migrateModule;
        address tokenModule;
        address customData;
        uint256 createBlock;
        bool exists;
        bool paused;
        bool antiSniperEnabled;
    }

    mapping(address => RuntimeConfig) internal cfg;
    bool public broken;

    function add(address token, address recorded) external {
        RuntimeConfig storage c = cfg[token];
        c.version = 1;
        c.token = recorded;
        c.name = "Some Meme";
        c.symbol = "SOME";
        c.maxSupply = 1e27;
        c.exists = true;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    /// @dev returns the members of the tuple (what a getter of `mapping(address => RuntimeConfig) public` returns)
    function tokens(address token) external view returns (bytes memory) {
        require(!broken, "core down");
        bytes memory enc = abi.encode(cfg[token]); // [offset 0x20][tuple]: drop the offset word
        assembly {
            return(add(enc, 64), sub(mload(enc), 32))
        }
    }
}

/// @notice On BSC every major is 18 decimals, so "any 18-decimal token" would admit them
///         under the meme limits. LaunchpadTokenVerifier admits only launchpad tokens; majors need a listing.
contract BnbTokenVerifierTest is VaultExitsBase {
    MockOpenFourTokens core;
    TestLaunchpad launchpad;
    LaunchpadTokenVerifier verifier;
    TestToken usdt; // stands for BSC USDT / USDC / BUSD / ETH / BTCB: 18 decimals, not a launchpad token

    function setUp() public {
        _setUpVault();
        core = new MockOpenFourTokens();
        launchpad = new TestLaunchpad(address(new LaunchToken()), makeAddr("fees"));
        verifier = new LaunchpadTokenVerifier(address(core), address(launchpad));
        usdt = new TestToken("Tether USD", "USDT", 18, 1e30, user, admin, 0);
        vm.prank(admin);
        vault.setTokenVerifier(address(verifier));
    }

    function test_majorsAreNotAdmittedByTheVerifier() public {
        assertFalse(verifier.isAllowedToken(address(usdt)), "an 18-decimal major is not a launchpad token");
        assertFalse(vault.isTokenAllowed(address(usdt)));
        assertFalse(vault.isTokenAllowed(address(meme)), "any other 18-decimal token neither");
        vm.startPrank(user);
        usdt.approve(address(vault), type(uint256).max);
        vm.expectRevert();
        vault.shield(IERC20(address(usdt)), 50_000_000e18, 1, 1, "");
        vm.stopPrank();
    }

    function test_listedMajorGetsItsOwnLimits() public {
        vm.startPrank(admin);
        vault.setToken(address(usdt), true, false);
        hub.setLimits(address(usdt), 50_000e18, 1_000_000e18); // $50k / $1M, not the meme defaults
        vm.stopPrank();
        assertTrue(vault.isTokenAllowed(address(usdt)));
        vm.startPrank(user);
        usdt.approve(address(vault), type(uint256).max);
        vault.shield(IERC20(address(usdt)), 50_000e18, 1, 1, "");
        vm.expectRevert();
        vault.shield(IERC20(address(usdt)), 50_001e18, 1, 1, "");
        vm.stopPrank();
    }

    function test_openFourTokenIsAdmitted() public {
        MockERC20 t = new MockERC20("Some Meme", "SOME");
        t.mint(user, 1e27);
        assertFalse(verifier.isAllowedToken(address(t)));
        core.add(address(t), address(t));
        assertTrue(verifier.isAllowedToken(address(t)), "known to OpenFour Core");
        assertTrue(vault.isTokenAllowed(address(t)), "its first private buy is its listing");
        vm.startPrank(user);
        t.approve(address(vault), type(uint256).max);
        vault.shield(IERC20(address(t)), 1_000e18, 1, 1, "");
        vm.stopPrank();
    }

    function test_openFourRecordMustNameTheSameToken() public {
        MockERC20 t = new MockERC20("Some Meme", "SOME");
        t.mint(user, 1);
        core.add(address(t), address(usdt)); // a record that names another token
        assertFalse(verifier.isAllowedToken(address(t)));
    }

    function test_testLaunchpadTokenIsAdmitted() public {
        address t = launchpad.launch("Test Moon", "TMOON");
        assertTrue(verifier.isAllowedToken(t));
        assertFalse(verifier.isAllowedToken(launchpad.predictToken("Never", "NVR")), "not launched");
    }

    function test_brokenLaunchpadNeverReverts() public {
        MockERC20 t = new MockERC20("Some Meme", "SOME");
        t.mint(user, 1);
        core.add(address(t), address(t));
        core.setBroken(true);
        assertFalse(verifier.isAllowedToken(address(t)), "core down: refused, no revert");
        assertFalse(verifier.isAllowedToken(address(0xdead)), "no code");
    }

    function test_onlyEighteenDecimals() public {
        TestToken six = new TestToken("Six", "SIX", 6, 1e12, user, admin, 0);
        core.add(address(six), address(six));
        assertFalse(verifier.isAllowedToken(address(six)), "default limits are 18-decimal raw amounts");
    }

    function test_constructorChecks() public {
        vm.expectRevert("no launchpad");
        new LaunchpadTokenVerifier(address(0), address(0));
        vm.expectRevert("openfour core: no code");
        new LaunchpadTokenVerifier(address(0xbeef), address(0));
        LaunchpadTokenVerifier onlyCore = new LaunchpadTokenVerifier(address(core), address(0));
        assertFalse(onlyCore.isAllowedToken(launchpad.launch("Test Star", "TSTAR")));
    }
}
