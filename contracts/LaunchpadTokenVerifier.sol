// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ITokenVerifier} from "./interfaces/IStratum.sol";

/// @dev OpenFour Core's public `tokens` mapping getter (four.meme's open launchpad on BSC)
interface IOpenFourTokens {
    function tokens(address token)
        external
        view
        returns (
            uint32 version,
            address creator,
            uint256 presetId,
            address token_,
            string memory name,
            string memory symbol,
            uint256 maxSupply,
            uint256 saleAmount,
            uint256 raiseAmount,
            address quoteAsset,
            address vault,
            address curveModule,
            address tradeModule,
            address migrateModule,
            address tokenModule,
            address customData,
            uint256 createBlock,
            bool exists,
            bool paused,
            bool antiSniperEnabled
        );
}

/// @dev TestLaunchpad's pool getter (testnet stand-in launchpad)
interface ITestLaunchpadPools {
    function pools(address token) external view returns (uint256 quoteReserve, uint256 tokenReserve);
}

/// @title LaunchpadTokenVerifier
/// @notice Admits a token without an admin listing ONLY if a launchpad created it: OpenFour Core knows it
///         (`tokens(t).exists` and the record names the same token) or the testnet TestLaunchpad launched it.
///         On BSC every major (USDT, USDC, BUSD, FDUSD, ETH, BTCB, ...) has 18 decimals, so the usual rule
///         "any 18-decimal token" would admit them all under the raw meme-sized default limits; here they enter only
///         through an explicit listing (`vault.setToken`) with USD-sized limits. For launchpad
///         tokens the first private buy of a new meme is its listing (default limits, 18 decimals only).
///         Every lookup is a bounded-gas try/catch: a misbehaving launchpad makes this return false, never revert.
contract LaunchpadTokenVerifier is ITokenVerifier {
    uint256 internal constant LOOKUP_GAS = 200_000;

    IOpenFourTokens public immutable openFourCore; // 0 = none on this chain
    ITestLaunchpadPools public immutable testLaunchpad; // 0 = none on this chain

    constructor(address _openFourCore, address _testLaunchpad) {
        require(_openFourCore != address(0) || _testLaunchpad != address(0), "no launchpad");
        require(_openFourCore == address(0) || _openFourCore.code.length > 0, "openfour core: no code");
        require(_testLaunchpad == address(0) || _testLaunchpad.code.length > 0, "launchpad: no code");
        openFourCore = IOpenFourTokens(_openFourCore);
        testLaunchpad = ITestLaunchpadPools(_testLaunchpad);
    }

    function isAllowedToken(address token) external view virtual returns (bool) {
        if (token.code.length == 0 || !_eighteenDecimals(token)) return false;
        return _fromOpenFour(token) || _fromTestLaunchpad(token);
    }

    function _eighteenDecimals(address token) internal view returns (bool) {
        try IERC20Metadata(token).totalSupply{gas: LOOKUP_GAS}() returns (uint256 supply) {
            if (supply == 0) return false;
        } catch {
            return false;
        }
        try IERC20Metadata(token).decimals{gas: LOOKUP_GAS}() returns (uint8 d) {
            return d == 18;
        } catch {
            return false;
        }
    }

    function _fromOpenFour(address token) internal view returns (bool) {
        if (address(openFourCore) == address(0)) return false;
        // read the two words we need from the head of the (large) tuple: [3] token, [17] exists
        (bool ok, bytes memory r) =
            address(openFourCore).staticcall{gas: LOOKUP_GAS}(abi.encodeCall(IOpenFourTokens.tokens, (token)));
        if (!ok || r.length < 20 * 32) return false;
        uint256 t;
        uint256 exists;
        assembly {
            t := mload(add(r, 128)) // 32 (length) + 3 * 32
            exists := mload(add(r, 576)) // 32 + 17 * 32
        }
        return exists == 1 && t == uint256(uint160(token));
    }

    function _fromTestLaunchpad(address token) internal view returns (bool) {
        if (address(testLaunchpad) == address(0)) return false;
        try testLaunchpad.pools{gas: LOOKUP_GAS}(token) returns (uint256, uint256 tokenReserve) {
            return tokenReserve > 0;
        } catch {
            return false;
        }
    }
}
