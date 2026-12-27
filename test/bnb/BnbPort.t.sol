// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, stdJson} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../../contracts/vault/StratumVault.sol";
import {StratumV3Quoter, IUniswapV3Factory} from "../../contracts/periphery/StratumV3Quoter.sol";
import {IVerifierVault} from "../../contracts/interfaces/IVerifier.sol";
import {IStratumHub} from "../../contracts/interfaces/IStratum.sol";
import {StratumVaultTest} from "../StratumVault.t.sol";
import {YesVerifier} from "../VaultExits.t.sol";

/// A v3-style pool that calls back with the PancakeSwap callback name (the Uniswap name is never called)
contract MockPancakePool {
    uint160 public sqrtP = 79228162514264337593543950336; // price 1

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint32, bool) {
        return (sqrtP, 0, 0, 0, 0, 0, true);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        // 1:1 minus 0.25%
        int256 out = (amountSpecified * 9975) / 10_000;
        (a0, a1) = zeroForOne ? (amountSpecified, -out) : (-out, amountSpecified);
        PancakeCallee(recipient).pancakeV3SwapCallback(a0, a1, data);
    }
}

interface PancakeCallee {
    function pancakeV3SwapCallback(int256, int256, bytes calldata) external;
}

contract MockV3Factory {
    mapping(bytes32 => address) public pools;

    function set(address a, address b, uint24 fee, address pool) external {
        pools[keccak256(abi.encode(a < b ? a : b, a < b ? b : a, fee))] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        return pools[keccak256(abi.encode(a < b ? a : b, a < b ? b : a, fee))];
    }
}

/// BNB Chain specifics that need no fork:
///  * hashExtData binds the chain id and the vault address (cross-chain / cross-vault replay fix), same bytes as the client library
///  * the quoter answers PancakeSwap's callback and walks the configured tiers
contract BnbPortTest is Test {
    using stdJson for string;

    function _ext() internal pure returns (StratumVault.ExtData memory e) {
        // computed by the client library (its test/fixtures-extdata-hash.json)
        e.recipient = 0x000000000000000000000000000000000000bEEF;
        e.extAmount = -123456789000000000000;
        e.token = 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd;
        e.relayer = 0x0000000000000000000000000000000000007E1A;
        e.fee = 1000000000000000;
        e.gasToken = 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd;
        e.gasFee = 250000000000000;
        e.encryptedOutput1 = hex"0102030405";
        e.encryptedOutput2 = "";
        e.encryptedGasOutput = hex"deadbeef";
        e.adapterData = hex"000000000000000000000000000000000000000000000000000000000000002a";
    }

    function _vaultAt(address at) internal returns (StratumVault v) {
        deployCodeTo(
            "contracts/vault/StratumVault.sol:StratumVault",
            abi.encode(address(new YesVerifier()), address(new YesVerifier()), uint32(32), uint32(100), address(1), address(0), uint256(0)),
            at
        );
        v = StratumVault(at);
    }

    function test_hashExtDataMatchesTheClientVector() public {
        vm.chainId(97);
        StratumVault v = _vaultAt(0x000000000000000000000000000000000000A017);
        assertEq(v.hashExtData(_ext()), 0x258e36114d1543af3fbb58d38fbe878490323000518c1cbba7e801da9d4eb4c8, "client library vector (chain 97)");
        // the encoding the client library uses: abi.encode(chainId, vault, extData) mod p
        assertEq(
            uint256(v.hashExtData(_ext())),
            uint256(keccak256(abi.encode(uint256(97), address(v), _ext()))) % v.FIELD_SIZE()
        );
        // the old, unbound hash is no longer accepted
        assertTrue(v.hashExtData(_ext()) != 0x2ceb5ccf9b34c47209f6aa4ed3804f098abc0a708abbaec2284933eaa8092c1d, "legacy hash");
    }

    function test_hashExtDataBindsChainAndVault() public {
        vm.chainId(97);
        StratumVault a = _vaultAt(address(0xA017));
        StratumVault b = _vaultAt(address(0xB017));
        bytes32 h97 = a.hashExtData(_ext());
        assertTrue(h97 != b.hashExtData(_ext()), "another vault on the same chain: another hash");
        vm.chainId(56);
        assertTrue(h97 != a.hashExtData(_ext()), "same vault address on another chain: another hash");
        vm.chainId(97);
        assertEq(h97, a.hashExtData(_ext()), "deterministic");
    }

    // ------------------------------------------------------------ quoter

    function test_quoterAnswersThePancakeCallback() public {
        MockV3Factory f = new MockV3Factory();
        MockPancakePool pool = new MockPancakePool();
        address t0 = address(0x1000);
        address t1 = address(0x2000);
        f.set(t0, t1, 2500, address(pool));
        StratumV3Quoter q = new StratumV3Quoter(IUniswapV3Factory(address(f)), [uint24(100), 500, 2500, 10000]);
        (uint24[4] memory fees, uint256[4] memory amounts) = q.quoteAllTiers(t0, t1, 1 ether);
        assertEq(fees[2], 2500, "pancake tier 0.25%");
        assertEq(amounts[0], 0);
        assertEq(amounts[1], 0);
        assertEq(amounts[2], 0.9975 ether, "quoted through pancakeV3SwapCallback");
        assertEq(amounts[3], 0);
        // the callback only answers the pool it started
        vm.expectRevert("bad pool");
        q.pancakeV3SwapCallback(1, -1, abi.encode(address(pool)));
    }

    function test_quoterKeepsTheUniswapTiers() public {
        StratumV3Quoter q = new StratumV3Quoter(IUniswapV3Factory(address(new MockV3Factory())), [uint24(100), 500, 3000, 10000]);
        uint24[4] memory t = q.feeTiers();
        assertEq(t[2], 3000);
    }




}

/// The real-proof suite once more, on chain 97: a proof bound to chain 31337 must not verify on another chain id
/// (same vault address), and must not verify on another vault (same chain).
contract ReplayBindingTest is StratumVaultTest {
    using stdJson for string;

    function test_proofOfAnotherChainIsRefused() public {
        _setup3();
        vm.chainId(97);
        StratumVault.Proof memory p = _proof("transfer");
        StratumVault.ExtData memory e = _ext("transfer");
        vm.expectRevert("Incorrect external data hash");
        vault.transact(p, e);
        vm.chainId(json.readUint(".bind.chainId"));
        vault.transact(p, e); // the right chain: fine
    }

    function test_proofOfAnotherVaultIsRefused() public {
        // a second vault with the same tree contents (same root) at another address
        (address vOpt, address vStock,) = _deployVaultVerifiers();
        StratumVault other = new StratumVault(
            IVerifierVault(vOpt), IVerifierVault(vStock), 32, 4096, IStratumHub(address(hub)), IVerifierVault(address(0)), 0
        );
        vm.startPrank(admin);
        other.setToken(TOKEN_A, true, false);
        other.setToken(WBNB, true, false);
        vm.stopPrank();
        vm.startPrank(alice);
        tokenA.approve(address(other), type(uint256).max);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert("Incorrect external data hash");
        other.transact(_proof("deposit"), _ext("deposit"));
    }
}
