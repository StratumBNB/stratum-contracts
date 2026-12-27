// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OpenTokenVerifier} from "../../contracts/OpenTokenVerifier.sol";
import {TestLaunchpad, LaunchToken} from "../mocks/TestLaunchpad.sol";
import {TestToken} from "../mocks/TestToken.sol";
import {VaultExitsBase} from "../VaultExits.t.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {MockOpenFourTokens} from "./BnbTokenVerifier.t.sol";

/// @dev Backed xStock shape: balances scale with a multiplier
contract MockRebasing is MockERC20 {
    constructor() MockERC20("Rebasing Stock", "RSTK") {}

    function multiplier() external pure returns (uint256) {
        return 1e18;
    }
}

/// @dev Ondo Global Markets shape: every transfer asks compliance() and tokenPauseManager()
contract MockOndoLike is MockERC20 {
    constructor() MockERC20("Some Stock (Tokenized)", "STKon") {}

    function compliance() external view returns (address) {
        return address(this);
    }

    function tokenPauseManager() external view returns (address) {
        return address(this);
    }
}

/// @dev ERC-3643 shape (permissioned security token)
contract MockErc3643 is MockERC20 {
    constructor() MockERC20("Permissioned", "PERM") {}

    function identityRegistry() external view returns (address) {
        return address(this);
    }
}

/// @dev ERC-1404 shape
contract MockErc1404 is MockERC20 {
    constructor() MockERC20("Restricted", "R1404") {}

    function detectTransferRestriction(address, address, uint256) external pure returns (uint8) {
        return 0;
    }
}

/// @dev an issuer blocklist (USDT / USD1 style)
contract MockBlocklist is MockERC20 {
    mapping(address => bool) public isBlacklisted;

    constructor() MockERC20("Blocklist Dollar", "BLD") {}

    function setBlocked(address a, bool b) external {
        isBlacklisted[a] = b;
    }
}

/// @dev takes 1% of every transfer
contract MockTaxed is MockERC20 {
    constructor() MockERC20("Taxed", "TAX") {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0xdead), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @notice the token rule on BSC mainnet: launchpad tokens OR any plain 18-decimal ERC-20; rebasing tokens and
///         issuer-controlled tokens (tokenized stocks, ERC-3643 / ERC-1404, allowlists) only through a listing
contract OpenTokenVerifierTest is VaultExitsBase {
    MockOpenFourTokens core;
    OpenTokenVerifier verifier;

    function setUp() public {
        _setUpVault();
        core = new MockOpenFourTokens();
        verifier = new OpenTokenVerifier(address(core), address(0));
        vm.prank(admin);
        vault.setTokenVerifier(address(verifier));
    }

    function _shield(MockERC20 t, uint256 amount) internal {
        t.mint(user, amount);
        vm.startPrank(user);
        t.approve(address(vault), type(uint256).max);
        vault.shield(IERC20(address(t)), amount, 1, 1, "");
        vm.stopPrank();
    }

    function test_anyPlainEighteenDecimalTokenIsAdmitted() public {
        MockERC20 t = new MockERC20("Random Liquid", "RND");
        t.mint(user, 1);
        assertTrue(verifier.isAllowedToken(address(t)));
        assertTrue(vault.isTokenAllowed(address(t)));
        _shield(t, 1_000e18);
    }

    function test_launchpadTokenIsAdmitted() public {
        MockERC20 t = new MockERC20("Some Meme", "SOME");
        t.mint(user, 1e27);
        core.add(address(t), address(t));
        assertTrue(verifier.isAllowedToken(address(t)));
    }

    function test_otherDecimalsNeedAListing() public {
        TestToken six = new TestToken("Six", "SIX", 6, 1e12, user, admin, 0);
        TestToken eight = new TestToken("Eight", "EIGHT", 8, 1e16, user, admin, 0);
        assertFalse(vault.isTokenAllowed(address(six)));
        assertFalse(vault.isTokenAllowed(address(eight)));
        vm.startPrank(admin);
        vault.setToken(address(eight), true, false);
        hub.setLimits(address(eight), 1e12, 1e14);
        vm.stopPrank();
        assertTrue(vault.isTokenAllowed(address(eight)), "listed explicitly");
    }

    function test_noSupplyOrNoCodeRefused() public {
        MockERC20 empty = new MockERC20("Empty", "EMPTY");
        assertFalse(verifier.isAllowedToken(address(empty)), "no supply");
        assertFalse(verifier.isAllowedToken(address(0xdead)), "no code");
    }

    function test_rebasingRefused() public {
        MockRebasing t = new MockRebasing();
        t.mint(user, 1e18);
        assertTrue(verifier.isRebasing(address(t)));
        assertTrue(verifier.needsListing(address(t)));
        assertFalse(vault.isTokenAllowed(address(t)));
        vm.startPrank(user);
        t.approve(address(vault), type(uint256).max);
        vm.expectRevert("token not allowed");
        vault.shield(IERC20(address(t)), 1e18, 1, 1, "");
        vm.stopPrank();
    }

    function test_issuerControlledTokensNeedAListing() public {
        MockERC20[3] memory ts = [MockERC20(new MockOndoLike()), MockERC20(new MockErc3643()), MockERC20(new MockErc1404())];
        for (uint256 i; i < 3; i++) {
            ts[i].mint(user, 1e18);
            assertTrue(verifier.needsListing(address(ts[i])));
            assertFalse(vault.isTokenAllowed(address(ts[i])), "never under the meme defaults");
        }
        // the stock enters with its own USD-sized limits
        vm.startPrank(admin);
        vault.setToken(address(ts[0]), true, false);
        hub.setLimits(address(ts[0]), 150e18, 3_000e18);
        vm.stopPrank();
        _shield(ts[0], 150e18);
    }

    function test_vaultOnTheBlocklistRefused() public {
        MockBlocklist t = new MockBlocklist();
        t.mint(user, 1e18);
        assertTrue(vault.isTokenAllowed(address(t)), "a blocklist alone is fine (USDT / USDC have one)");
        t.setBlocked(address(vault), true);
        assertFalse(vault.isTokenAllowed(address(t)), "a deposit would be trapped");
        t.setBlocked(address(vault), false);
        t.setBlocked(user, true);
        assertTrue(vault.isTokenAllowed(address(t)), "only the vault itself counts");
    }

    function test_feeOnTransferRefusedByTheVault() public {
        MockTaxed t = new MockTaxed();
        t.mint(user, 100e18);
        assertTrue(verifier.isAllowedToken(address(t)), "a tax is invisible to the verifier");
        vm.startPrank(user);
        t.approve(address(vault), type(uint256).max);
        vm.expectRevert("fee-on-transfer token");
        vault.shield(IERC20(address(t)), 100e18, 1, 1, "");
        vm.stopPrank();
    }

    function test_adminBlockWins() public {
        MockERC20 t = new MockERC20("Random Liquid", "RND");
        t.mint(user, 1);
        vm.prank(admin);
        vault.setToken(address(t), false, true);
        assertFalse(vault.isTokenAllowed(address(t)));
    }

    function test_probesAreBounded() public {
        // a token whose probes burn gas still answers (bounded staticcalls), no revert
        MockERC20 t = new MockERC20("Random Liquid", "RND");
        t.mint(user, 1);
        uint256 g = gasleft();
        verifier.isAllowedToken(address(t));
        assertLt(g - gasleft(), 120_000, "admission check stays cheap for a plain token");
    }
}
