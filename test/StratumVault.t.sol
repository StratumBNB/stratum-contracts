// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, stdJson, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StratumVault} from "../contracts/vault/StratumVault.sol";
import {VaultSwapAdapter} from "../contracts/vault/VaultSwapAdapter.sol";
import {TestHub} from "./mocks/TestHub.sol";
import {TestGuard} from "./mocks/TestGuard.sol";
import {TestFeeSink} from "./mocks/TestGuard.sol";
import {VaultVerifiers} from "./utils/VaultVerifiers.sol";
import {IVerifierVault} from "../contracts/interfaces/IVerifier.sol";
import {IStratumHub} from "../contracts/interfaces/IStratum.sol";
import {AnyTokenVerifier} from "../contracts/AnyTokenVerifier.sol";
import {MockERC20, MockRouter} from "./mocks/Mocks.sol";
import {VaultHarness} from "./mocks/VaultHarness.sol";

/// Multi-asset vault with REAL UltraHonk proofs (test/fixtures/vault.json, made with the client library)
contract StratumVaultTest is Test, VaultVerifiers {
    using stdJson for string;

    address constant ADAPTER = 0x000000000000000000000000000000000000Ad02;
    address constant ROUTER = 0x000000000000000000000000000000000000B001;
    address constant TOKEN_A = 0x000000000000000000000000000000000000a0A0;
    address constant TOKEN_B = 0x000000000000000000000000000000000000b0b0;
    address constant WBNB = 0x000000000000000000000000000000000000e3e3;
    address constant RELAYER = 0x0000000000000000000000000000000000007E1A;
    address constant RECIPIENT = 0x000000000000000000000000000000000000bEEF;

    address admin = makeAddr("admin");
    address alice = makeAddr("alice");
    address carol = makeAddr("carol");

    TestHub hub;
    TestGuard guard;
    TestFeeSink feeRouter;
    StratumVault vault;
    MockERC20 tokenA;
    MockERC20 tokenB;
    MockERC20 wbnb;
    string json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/vault.json"));
        guard = new TestGuard(admin);
        feeRouter = new TestFeeSink();
        hub = new TestHub(admin, address(feeRouter), address(guard));
        deployCodeTo("test/mocks/Mocks.sol:MockERC20", abi.encode("USD Coin", "USDC"), TOKEN_A);
        deployCodeTo("test/mocks/Mocks.sol:MockERC20", abi.encode("Meme", "MEME"), TOKEN_B);
        deployCodeTo("test/mocks/Mocks.sol:MockERC20", abi.encode("Wrapped BNB", "WBNB"), WBNB);
        tokenA = MockERC20(TOKEN_A);
        tokenB = MockERC20(TOKEN_B);
        wbnb = MockERC20(WBNB);

        // VaultHarness = StratumVault + test-only entry points for the gas breakdown
        (address vOpt, address vStock, bool startStock) = _deployVaultVerifiers();
        // the proofs are bound to a chain id and a vault address (hashExtData, cross-chain replay fix): the vault goes
        // exactly where the fixture assumed, on that chain id
        vm.chainId(json.readUint(".bind.chainId"));
        address at = json.readAddress(".bind.vault");
        deployCodeTo(
            "test/mocks/VaultHarness.sol:VaultHarness",
            abi.encode(vOpt, vStock, uint32(32), uint32(4096), address(hub), address(_batchVerifier()), _batchSize()),
            at
        );
        vault = VaultHarness(at);
        if (startStock) {
            vm.prank(admin);
            vault.useStockVerifier(); // VAULT_VERIFIER=stock: the whole suite runs on the stock verifier
        }
        deployCodeTo("test/mocks/Mocks.sol:MockRouter", "", ROUTER);
        MockRouter(ROUTER).setTokenIn(IERC20(TOKEN_A));
        deployCodeTo("contracts/vault/VaultSwapAdapter.sol:VaultSwapAdapter", abi.encode(address(hub), address(vault), WBNB, 0x000000000022D473030F116dDEE9F6B43aC78BA3), ADAPTER);

        vm.startPrank(admin);
        vault.setToken(TOKEN_A, true, false);
        vault.setToken(WBNB, true, false);
        vault.setTokenVerifier(address(new AnyTokenVerifier())); // TOKEN_B gets in as a verified token
        hub.setAdapter(ADAPTER, true);
        VaultSwapAdapter(payable(ADAPTER)).setTarget(ROUTER, true);
        vm.stopPrank();

        tokenA.mint(alice, 1000 ether);
        tokenA.mint(carol, 1000 ether);
        wbnb.mint(alice, 10 ether);
        tokenB.mint(address(0xb0b), 1); // non-zero supply for the verifier
    }

    // ------------------------------------------------------------ helpers

    /// Economy lane off, as in the BNB Chain deployment
    function _batchVerifier() internal virtual returns (IVerifierVault) {
        return IVerifierVault(address(0));
    }

    function _batchSize() internal virtual returns (uint256) {
        return 0;
    }


    function _proof(string memory k) internal view returns (StratumVault.Proof memory p) {
        string memory a = string.concat(".", k, ".args");
        p.proof = json.readBytes(string.concat(a, ".proof"));
        p.root = json.readBytes32(string.concat(a, ".root"));
        bytes32[] memory n = json.readBytes32Array(string.concat(a, ".inputNullifiers"));
        bytes32[] memory oc = json.readBytes32Array(string.concat(a, ".outputCommitments"));
        p.inputNullifiers = [n[0], n[1], n[2]];
        p.outputCommitments = [oc[0], oc[1], oc[2]];
        p.publicAmount = json.readUint(string.concat(a, ".publicAmount"));
        p.extDataHash = json.readBytes32(string.concat(a, ".extDataHash"));
    }

    function _ext(string memory k) internal view returns (StratumVault.ExtData memory e) {
        string memory x = string.concat(".", k, ".extData");
        e.recipient = json.readAddress(string.concat(x, ".recipient"));
        e.extAmount = json.readInt(string.concat(x, ".extAmount"));
        e.token = json.readAddress(string.concat(x, ".token"));
        e.relayer = json.readAddress(string.concat(x, ".relayer"));
        e.fee = json.readUint(string.concat(x, ".fee"));
        e.gasToken = json.readAddress(string.concat(x, ".gasToken"));
        e.gasFee = json.readUint(string.concat(x, ".gasFee"));
        e.encryptedOutput1 = json.readBytes(string.concat(x, ".encryptedOutput1"));
        e.encryptedOutput2 = json.readBytes(string.concat(x, ".encryptedOutput2"));
        e.encryptedGasOutput = json.readBytes(string.concat(x, ".encryptedGasOutput"));
        e.adapterData = json.readBytes(string.concat(x, ".adapterData"));
    }

    function _shield(address who, IERC20 token, string memory k) internal {
        vm.startPrank(who);
        token.approve(address(vault), type(uint256).max);
        vault.shield(
            token,
            json.readUint(string.concat(".", k, ".amount")),
            json.readUint(string.concat(".", k, ".notePubkey")),
            json.readUint(string.concat(".", k, ".blinding")),
            json.readBytes(string.concat(".", k, ".encryptedOutput"))
        );
        vm.stopPrank();
    }

    /// transact with a gas log: execution gas + EIP-2028 calldata gas (what the relayer pays on top of 21k)
    function _measured(string memory label, StratumVault.Proof memory p, StratumVault.ExtData memory e) internal {
        bytes memory cd = abi.encodeCall(StratumVault.transact, (p, e));
        uint256 cdGas;
        for (uint256 i; i < cd.length; i++) cdGas += cd[i] == 0 ? 4 : 16;
        vault.transact(p, e);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint(string.concat(label, " execution gas"), used);
        emit log_named_uint(string.concat(label, " calldata gas"), cdGas);
        emit log_named_uint(string.concat(label, " tx gas (21k + calldata + execution)"), 21_000 + cdGas + used);
        emit log_named_uint(string.concat(label, " calldata bytes"), cd.length);
    }

    function test_gasReport() public {
        _setup3();
        StratumVault.Proof memory p = _proof("transfer");
        StratumVault.ExtData memory e = _ext("transfer");
        assertTrue(vault.verifyProof(p, e));
        emit log_named_uint("verifyProof gas", vm.lastCallGas().gasTotalUsed);
        emit log_named_uint("proof bytes", p.proof.length);
        _measured("transfer", p, e);
        _measured("withdraw", _proof("withdraw"), _ext("withdraw"));
        _measured("swap", _proof("swap"), _ext("swap"));
    }

    function test_gasBreakdown() public {
        _setup3();
        VaultHarness h = VaultHarness(address(vault));
        string[3] memory ks = [string("transfer"), "withdraw", "swap"];
        for (uint256 i; i < 3; i++) {
            StratumVault.Proof memory p = _proof(ks[i]);
            StratumVault.ExtData memory e = _ext(ks[i]);
            uint256 snap = vm.snapshotState();
            h.gasChecks(p, e);
            emit log_named_uint(string.concat(ks[i], " checks (root, extDataHash, publicAmount)"), vm.lastCallGas().gasTotalUsed);
            vault.verifyProof(p, e);
            emit log_named_uint(string.concat(ks[i], " verifyProof"), vm.lastCallGas().gasTotalUsed);
            h.gasNullifiers(p.inputNullifiers);
            emit log_named_uint(string.concat(ks[i], " nullifiers (3 checks + writes + events)"), vm.lastCallGas().gasTotalUsed);
            h.gasTree(p.outputCommitments);
            emit log_named_uint(string.concat(ks[i], " tree (4 leaves, 1 root)"), vm.lastCallGas().gasTotalUsed);
            h.gasCommitmentEvents(p.outputCommitments, e);
            emit log_named_uint(string.concat(ks[i], " commitment events"), vm.lastCallGas().gasTotalUsed);
            vm.revertToState(snap);
            _measured(ks[i], p, e);
        }
    }

    function _deposit() internal {
        vm.startPrank(alice);
        tokenA.approve(address(vault), type(uint256).max);
        vault.transact(_proof("deposit"), _ext("deposit"));
        vm.stopPrank();
    }

    function _setup3() internal {
        _deposit();
        _shield(alice, IERC20(WBNB), "shieldGas");
        _shield(carol, IERC20(TOKEN_A), "shield");
    }

    // ------------------------------------------------------------ tests

    function test_fullFlowOneTreeManyTokens() public {
        // 1. deposit 100 A with a proof: deposits are free
        _deposit();
        assertEq(tokenA.balanceOf(address(vault)), 100 ether);
        assertEq(tokenA.balanceOf(address(feeRouter)), 0, "no deposit fee");
        assertEq(vault.nextIndex(), 4); // 3 outputs + padding

        // 2-3. proofless shields of two different tokens into the same tree
        _shield(alice, IERC20(WBNB), "shieldGas");
        _shield(carol, IERC20(TOKEN_A), "shield");
        assertEq(vault.nextIndex(), 8);
        assertEq(wbnb.balanceOf(address(vault)), 1 ether);
        assertEq(tokenA.balanceOf(address(vault)), 150 ether);

        // 4. hidden-asset transfer: the token is not in the transaction, the relayer is paid in WBNB
        StratumVault.ExtData memory t = _ext("transfer");
        assertEq(t.token, address(0), "transfer must not name its token");
        assertEq(t.gasToken, WBNB);
        vm.recordLogs();
        vm.prank(RELAYER);
        vault.transact(_proof("transfer"), t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            for (uint256 j; j < logs[i].topics.length; j++) {
                assertTrue(logs[i].topics[j] != bytes32(uint256(uint160(TOKEN_A))), "token A appears in a log topic");
            }
        }
        assertEq(tokenA.balanceOf(address(vault)), 150 ether, "no A moved");
        assertEq(wbnb.balanceOf(RELAYER), 0.00997 ether, "relayer paid from the gas note, minus the 0.3% withdraw fee");

        // double spend fails
        vm.expectRevert("Input is already spent");
        vault.transact(_proof("transfer"), _ext("transfer"));

        // 5. Bob withdraws 40 A: relayer 1 A, protocol 0.3% of 39, recipient the rest
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        assertEq(tokenA.balanceOf(RELAYER), 0.997 ether, "relayer fee minus the 0.3% withdraw fee");
        assertEq(tokenA.balanceOf(RECIPIENT), 39 ether - 0.117 ether);
        assertEq(tokenA.balanceOf(address(vault)), 110 ether);

        // 6. Carol swaps 50 A -> B, the output goes back into the same vault
        vault.transact(_proof("swap"), _ext("swap"));
        assertEq(tokenA.balanceOf(address(vault)), 60 ether);
        assertEq(tokenB.balanceOf(address(vault)), 99.7 ether);
        assertEq(tokenA.balanceOf(ADAPTER), 0);
        assertEq(tokenB.balanceOf(ADAPTER), 0);
    }

    function test_withdrawalSurvivesTreasuryTheTokenRefuses() public {
        _setup3();
        vault.transact(_proof("transfer"), _ext("transfer"));
        // the token froze the fee receiver: the user is paid in full and no fee is taken
        vm.mockCallRevert(address(tokenA), abi.encodeWithSelector(IERC20.transfer.selector, address(feeRouter)), "frozen");
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        assertEq(tokenA.balanceOf(RECIPIENT), 39 ether);
        assertEq(tokenA.balanceOf(address(feeRouter)), 0);
    }

    function test_cannotWithdrawAnotherToken() public {
        _setup3();
        vault.transact(_proof("transfer"), _ext("transfer"));
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        vault.transact(_proof("swap"), _ext("swap"));
        // honest proof withdraws Alice's 60 A; relabelled as B the verifier refuses it
        StratumVault.Proof memory p = _proof("badAsset");
        StratumVault.ExtData memory e = _ext("badAsset");
        assertTrue(vault.verifyProof(p, e), "honest proof verifies");
        e.token = TOKEN_B;
        assertFalse(vault.verifyProof(p, e), "same notes cannot pay out another token");
        // and through transact the relabel is caught even earlier
        vm.expectRevert("Incorrect external data hash");
        vault.transact(p, e);
    }

    function test_tamperedExtDataRejected() public {
        _setup3();
        vault.transact(_proof("transfer"), _ext("transfer"));
        StratumVault.ExtData memory e = _ext("withdraw");
        e.recipient = makeAddr("attacker");
        StratumVault.Proof memory p = _proof("withdraw");
        vm.expectRevert("Incorrect external data hash");
        vault.transact(p, e);
    }

    function test_gasFeeCannotBeRaised() public {
        _setup3();
        StratumVault.ExtData memory e = _ext("transfer");
        e.gasFee = 0.5 ether; // relayer tries to take more WBNB
        StratumVault.Proof memory p = _proof("transfer");
        vm.expectRevert("Incorrect external data hash");
        vault.transact(p, e);
    }

    /// a tree of the attacker's own would prove notes nobody deposited: refused before the proof is looked at
    function test_unknownRootRejected() public {
        _setup3();
        StratumVault.Proof memory p = _proof("withdraw");
        StratumVault.ExtData memory e = _ext("withdraw");
        bytes32 real = p.root;
        bytes32[2] memory roots = [bytes32(uint256(real) ^ 1), bytes32(0)];
        for (uint256 i; i < 2; i++) {
            p.root = roots[i];
            vm.expectRevert("Invalid merkle root");
            vault.transact(p, e);
        }
    }

    function test_forgedProofRejected() public {
        _setup3();
        StratumVault.Proof memory p = _proof("transfer");
        p.proof[100] = p.proof[100] ^ 0x01;
        StratumVault.ExtData memory e = _ext("transfer");
        assertFalse(vault.verifyProof(p, e));
        vm.expectRevert("Invalid transaction proof");
        vault.transact(p, e);
        // a truncated proof is refused too
        p = _proof("transfer");
        bytes memory shortProof = new bytes(p.proof.length - 32);
        for (uint256 i; i < shortProof.length; i++) shortProof[i] = p.proof[i];
        p.proof = shortProof;
        assertFalse(vault.verifyProof(p, e));
    }

    function test_proofBoundToEveryPublicInput() public {
        _setup3();
        StratumVault.Proof memory p = _proof("transfer");
        StratumVault.ExtData memory e = _ext("transfer");
        assertTrue(vault.verifyProof(p, e), "honest proof verifies");
        StratumVault.Proof memory q = _proof("transfer");
        q.extDataHash = bytes32(uint256(q.extDataHash) ^ 1);
        assertFalse(vault.verifyProof(q, e), "extDataHash");
        q = _proof("transfer");
        q.root = vault.zeros(32);
        assertFalse(vault.verifyProof(q, e), "root");
        q = _proof("transfer");
        q.inputNullifiers[2] = bytes32(uint256(q.inputNullifiers[2]) ^ 1);
        assertFalse(vault.verifyProof(q, e), "gas nullifier");
        q = _proof("transfer");
        q.outputCommitments[0] = bytes32(uint256(q.outputCommitments[0]) ^ 1);
        assertFalse(vault.verifyProof(q, e), "output commitment");
        q = _proof("transfer");
        q.publicAmount = 1;
        assertFalse(vault.verifyProof(q, e), "public amount");
        StratumVault.ExtData memory f = _ext("transfer");
        f.gasToken = TOKEN_A;
        assertFalse(vault.verifyProof(p, f), "gas asset");
        f = _ext("transfer");
        f.gasFee = e.gasFee + 1;
        assertFalse(vault.verifyProof(p, f), "gas fee");
    }

    function test_nonCanonicalPublicInputRejected() public {
        _setup3();
        StratumVault.Proof memory p = _proof("transfer");
        StratumVault.ExtData memory e = _ext("transfer");
        // the same nullifier + p would be a second spend of the note if the verifier reduced it mod p
        p.inputNullifiers[0] = bytes32(uint256(p.inputNullifiers[0]) + vault.FIELD_SIZE());
        assertFalse(vault.verifyProof(p, e));
    }

    function test_rootHistoryWindow() public {
        StratumVault v = new StratumVault(vault.optimizedVerifier(), vault.stockVerifier(), 32, 3, IStratumHub(address(hub)), IVerifierVault(address(0)), 0);
        vm.startPrank(admin);
        v.setToken(TOKEN_A, true, false);
        vm.stopPrank();
        bytes32 r0 = v.getLastRoot();
        assertEq(r0, v.zeros(32));
        assertTrue(v.isKnownRoot(r0));
        vm.startPrank(carol);
        tokenA.approve(address(v), type(uint256).max);
        v.shield(IERC20(TOKEN_A), 1 ether, 1, 1, "");
        bytes32 r1 = v.getLastRoot();
        v.shield(IERC20(TOKEN_A), 1 ether, 2, 2, "");
        assertTrue(v.isKnownRoot(r0), "still within the last 3 roots");
        v.shield(IERC20(TOKEN_A), 1 ether, 3, 3, "");
        vm.stopPrank();
        assertFalse(v.isKnownRoot(r0), "4th root back is too old");
        assertTrue(v.isKnownRoot(r1));
        assertFalse(v.isKnownRoot(bytes32(uint256(123))));
        assertFalse(v.isKnownRoot(0));
        assertEq(v.rootHistorySize(), 3);
    }

    function test_treeMatchesClient() public view {
        // Poseidon2 on-chain = client library poseidonV2 (@zkpassport/poseidon2) = Noir Poseidon2::hash
        assertEq(vault.hashLeftRight(bytes32(uint256(1)), bytes32(uint256(2))), json.readBytes32(".vectors.p2_1_2"));
        assertEq(vault.zeros(32), json.readBytes32(".vectors.emptyRoot"));
        for (uint256 i; i < 32; i++) assertEq(vault.hashLeftRight(vault.zeros(i), vault.zeros(i)), vault.zeros(i + 1));
    }

    function test_tokenAllowlist() public {
        MockERC20 rando = new MockERC20("Rando", "RND");
        rando.mint(alice, 1 ether);
        vm.prank(admin);
        vault.setTokenVerifier(address(0));
        vm.startPrank(alice);
        rando.approve(address(vault), 1 ether);
        vm.expectRevert("token not allowed");
        vault.shield(IERC20(address(rando)), 1 ether, 1, 1, "");
        vm.stopPrank();
        assertFalse(vault.isTokenAllowed(address(0)));
    }

    function test_blockedTokenStillWithdraws() public {
        _setup3();
        vault.transact(_proof("transfer"), _ext("transfer"));
        vm.prank(admin);
        vault.setToken(TOKEN_A, false, true);
        vm.startPrank(carol);
        vm.expectRevert("token not allowed");
        vault.shield(IERC20(TOKEN_A), 1 ether, 1, 1, "");
        vm.stopPrank();
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        assertEq(tokenA.balanceOf(RECIPIENT), 39 ether - 0.117 ether);
    }


    function test_pauseBlocksDepositsButNotWithdrawals() public {
        _setup3();
        vault.transact(_proof("transfer"), _ext("transfer"));
        vm.prank(admin);
        hub.setDepositsPaused(true);
        vm.startPrank(carol);
        vm.expectRevert("deposits paused");
        vault.shield(IERC20(TOKEN_A), 1 ether, 1, 1, "");
        vm.stopPrank();
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        assertGt(tokenA.balanceOf(RECIPIENT), 0);
    }

    function test_perTokenTvlCap() public {
        vm.prank(admin);
        hub.setLimits(TOKEN_A, 0, 120 ether);
        _deposit();
        vm.startPrank(carol);
        tokenA.approve(address(vault), type(uint256).max);
        vm.expectRevert("TVL cap reached");
        vault.shield(IERC20(TOKEN_A), 50 ether, 1, 1, "");
        vm.stopPrank();
        // the cap is per token: WBNB still goes in
        _shield(alice, IERC20(WBNB), "shieldGas");
    }

    function test_allowlistOnlyMode() public {
        address[] memory a = new address[](1);
        a[0] = alice;
        vm.startPrank(admin);
        guard.setAllowlistOnly(true);
        guard.setAllowlisted(a, true);
        vm.stopPrank();
        _deposit();
        vm.startPrank(carol);
        tokenA.approve(address(vault), type(uint256).max);
        vm.expectRevert("depositor not allowed");
        vault.shield(IERC20(TOKEN_A), 1 ether, 1, 1, "");
        vm.stopPrank();
    }

    function test_onlyVaultCanCallAdapter() public {
        vm.expectRevert("only vault");
        VaultSwapAdapter(payable(ADAPTER)).onUnshield(IERC20(TOKEN_A), 1, "");
    }

    function test_economyLaneOffByDefault() public {
        if (address(vault.batchVerifier()) != address(0)) return;
        StratumVault.BatchItem[] memory items = new StratumVault.BatchItem[](1);
        StratumVault.ExtData[] memory exts = new StratumVault.ExtData[](1);
        vm.expectRevert("economy lane off");
        vault.transactBatch("", items, exts);
    }

    function test_shieldTwoNotes() public {
        vm.startPrank(alice);
        wbnb.approve(address(vault), type(uint256).max);
        vault.shieldTwo(
            IERC20(WBNB),
            StratumVault.ShieldNote(2 ether, 11, 12, hex"01"),
            StratumVault.ShieldNote(0.1 ether, 13, 14, hex"02")
        );
        vm.stopPrank();
        assertEq(wbnb.balanceOf(address(vault)), 2.1 ether);
        assertEq(vault.nextIndex(), 2);
        vm.expectRevert("bad amount");
        vault.shieldTwo(IERC20(WBNB), StratumVault.ShieldNote(1, 1, 1, ""), StratumVault.ShieldNote(0, 1, 1, ""));
    }

    function test_shieldCommitmentMatchesClient() public {
        vm.recordLogs();
        _shield(carol, IERC20(TOKEN_A), "shield");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 expected = json.readBytes32(".shield.commitment");
        bool seen;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == keccak256("NewCommitment(bytes32,uint256,bytes)")) {
                (bytes32 c,,) = abi.decode(logs[i].data, (bytes32, uint256, bytes));
                if (c == expected) seen = true;
            }
        }
        assertTrue(seen, "on-chain P2(amount, pubkey, P2(blinding, token)) = client library commitment");
    }

    // ------------------------------------------------------------ verifiers: optimized active, stock as fallback

    event VerifierSwitched(address indexed verifier);
    event VerifierSwitchAnnounced(address indexed verifier, uint64 effectiveAt);
    event VerifierSwitchCancelled(address indexed verifier);

    string[4] txKeys = ["deposit", "transfer", "withdraw", "swap"];

    /// a vault with this suite's two verifiers that starts as every deploy does (optimized active), whatever
    /// VAULT_VERIFIER says
    function _freshVault() internal returns (StratumVault) {
        return new StratumVault(
            vault.optimizedVerifier(), vault.stockVerifier(), 32, 4096, IStratumHub(address(hub)), IVerifierVault(address(0)), 0
        );
    }

    function _toStock(StratumVault v) internal {
        vm.prank(admin);
        v.useStockVerifier();
    }

    function test_verifiers_fixedAtDeploy() public {
        IVerifierVault o = vault.optimizedVerifier();
        IVerifierVault s = vault.stockVerifier();
        assertTrue(address(o) != address(0) && address(s) != address(0) && o != s);
        // both are real UltraHonk verifiers of the vault circuit
        assertTrue(o.verify(_proof("transfer").proof, _pub("transfer")));
        assertTrue(s.verify(_proof("transfer").proof, _pub("transfer")));

        StratumVault v = _freshVault();
        assertEq(address(v.activeVerifier()), address(o), "optimized from the start");
        assertEq(address(v.verifier()), address(o));
        assertEq(v.optimizedVerifierFrom(), 0);
        assertEq(v.VERIFIER_SWITCH_DELAY(), 7 days);
        assertEq(v.rootHistorySize(), 4096);

        IStratumHub h = IStratumHub(address(hub));
        IVerifierVault none = IVerifierVault(address(0));
        vm.expectRevert("bad verifiers");
        new StratumVault(none, s, 32, 4096, h, none, 0);
        vm.expectRevert("bad verifiers");
        new StratumVault(o, none, 32, 4096, h, none, 0);
        vm.expectRevert("bad verifiers");
        new StratumVault(o, o, 32, 4096, h, none, 0);
        vm.expectRevert("bad verifiers"); // an address without code (e.g. a typo in the deploy) is refused
        new StratumVault(o, IVerifierVault(makeAddr("eoa")), 32, 4096, h, none, 0);
    }

    function test_verifierSwitch_onlyAdmin() public {
        StratumVault v = _freshVault();
        address[3] memory who = [alice, makeAddr("guardian"), address(this)];
        vm.prank(admin);
        v.setGuardian(who[1]);
        for (uint256 i; i < 3; i++) {
            vm.startPrank(who[i]);
            vm.expectRevert("only admin");
            v.useStockVerifier();
            vm.expectRevert("only admin");
            v.announceOptimizedVerifier();
            vm.expectRevert("only admin");
            v.cancelOptimizedVerifier();
            vm.stopPrank();
        }
        assertEq(address(v.activeVerifier()), address(v.optimizedVerifier()));
    }

    function test_verifierSwitch_instantFallbackDelayedReturn() public {
        StratumVault v = _freshVault();
        address o = address(v.optimizedVerifier());
        address s = address(v.stockVerifier());

        // optimized -> stock: at once
        vm.expectEmit(address(v));
        emit VerifierSwitched(s);
        _toStock(v);
        assertEq(address(v.activeVerifier()), s);
        assertEq(address(v.verifier()), s);
        assertEq(v.optimizedVerifierFrom(), type(uint64).max);

        // stock -> optimized: announced, visible to everyone, in force exactly 7 days later
        uint64 at = uint64(block.timestamp + 7 days);
        vm.expectEmit(address(v));
        emit VerifierSwitchAnnounced(o, at);
        vm.prank(admin);
        v.announceOptimizedVerifier();
        assertEq(v.optimizedVerifierFrom(), at, "the pending switch is public");
        vm.warp(at - 1);
        assertEq(address(v.activeVerifier()), s, "still stock one second before");
        vm.warp(at);
        assertEq(address(v.activeVerifier()), o, "optimized from the announced time");
        assertEq(address(v.verifier()), o);

        // and back to stock at once again
        _toStock(v);
        assertEq(address(v.activeVerifier()), s);
    }

    function test_verifierSwitch_cancel() public {
        StratumVault v = _freshVault();
        address s = address(v.stockVerifier());
        vm.startPrank(admin);
        vm.expectRevert("stock not active or already announced");
        v.announceOptimizedVerifier(); // optimized already active
        vm.expectRevert("nothing announced");
        v.cancelOptimizedVerifier();
        v.useStockVerifier();
        vm.expectRevert("nothing announced");
        v.cancelOptimizedVerifier();
        v.announceOptimizedVerifier();
        vm.expectRevert("stock not active or already announced");
        v.announceOptimizedVerifier(); // a second announcement does not restart the clock
        vm.warp(block.timestamp + 3 days);
        vm.expectEmit(address(v));
        emit VerifierSwitchCancelled(address(v.optimizedVerifier()));
        v.cancelOptimizedVerifier();
        vm.stopPrank();
        vm.warp(block.timestamp + 30 days);
        assertEq(address(v.activeVerifier()), s, "a cancelled switch never happens");
        assertEq(v.optimizedVerifierFrom(), type(uint64).max);

        // once in force it cannot be "cancelled" (the admin falls back with useStockVerifier instead)
        vm.startPrank(admin);
        v.announceOptimizedVerifier();
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert("nothing announced");
        v.cancelOptimizedVerifier();
        vm.stopPrank();
        assertEq(address(v.activeVerifier()), address(v.optimizedVerifier()));
    }

    function test_verifierSwitch_fallbackDropsAnnouncement() public {
        StratumVault v = _freshVault();
        _toStock(v);
        vm.prank(admin);
        v.announceOptimizedVerifier();
        vm.warp(block.timestamp + 1 days);
        _toStock(v); // emergency again while the switch back is pending: it is dropped
        vm.warp(block.timestamp + 30 days);
        assertEq(address(v.activeVerifier()), address(v.stockVerifier()));
    }

    /// reference model of the switch, driven by random admin actions and time steps
    function testFuzz_verifierSwitchModel(uint8[16] calldata ops, uint32[16] calldata dts) public {
        StratumVault v = _freshVault();
        uint256 from; // model: optimized active iff now >= from (max = stock until announced)
        for (uint256 i; i < 16; i++) {
            uint8 op = ops[i] % 4; // 3 = no admin action
            bool stockNow = block.timestamp < from;
            vm.startPrank(admin);
            if (op == 0) {
                v.useStockVerifier();
                from = type(uint64).max;
            } else if (op == 1) {
                if (from == type(uint64).max) {
                    v.announceOptimizedVerifier();
                    from = block.timestamp + 7 days;
                } else {
                    vm.expectRevert("stock not active or already announced");
                    v.announceOptimizedVerifier();
                }
            } else if (op == 2) {
                if (stockNow && from != type(uint64).max) {
                    v.cancelOptimizedVerifier();
                    from = type(uint64).max;
                } else {
                    vm.expectRevert("nothing announced");
                    v.cancelOptimizedVerifier();
                }
            }
            vm.stopPrank();
            vm.warp(block.timestamp + uint256(dts[i]) % 10 days);
            IVerifierVault want = block.timestamp >= from ? v.optimizedVerifier() : v.stockVerifier();
            assertEq(address(v.activeVerifier()), address(want));
            assertEq(address(v.verifier()), address(want));
            // never anything but the two verifiers fixed at deploy
            assertTrue(want == vault.optimizedVerifier() || want == vault.stockVerifier());
        }
    }

    /// the 12 public inputs of fixture `k`, as verifyProof builds them
    function _pub(string memory k) internal view returns (bytes32[] memory pub) {
        StratumVault.Proof memory p = _proof(k);
        StratumVault.ExtData memory e = _ext(k);
        pub = new bytes32[](12);
        pub[0] = p.root;
        pub[1] = bytes32(p.publicAmount);
        pub[2] = bytes32(uint256(uint160(e.token)));
        pub[3] = bytes32(e.gasFee);
        pub[4] = bytes32(uint256(uint160(e.gasToken)));
        pub[5] = p.extDataHash;
        for (uint256 i; i < 3; i++) {
            pub[6 + i] = p.inputNullifiers[i];
            pub[9 + i] = p.outputCommitments[i];
        }
    }

    function test_verifierSwitch_sameProofsUnderBoth() public {
        StratumVault v = _freshVault();
        StratumVault.Proof[4] memory ps;
        StratumVault.ExtData[4] memory es;
        for (uint256 k; k < 4; k++) {
            ps[k] = _proof(txKeys[k]);
            es[k] = _ext(txKeys[k]);
        }
        for (uint256 round; round < 3; round++) {
            // round 0: optimized, 1: stock, 2: optimized again after the announced delay
            if (round == 1) _toStock(v);
            if (round == 2) {
                vm.prank(admin);
                v.announceOptimizedVerifier();
                vm.warp(block.timestamp + 7 days);
            }
            address active = address(v.activeVerifier());
            assertEq(active, round == 1 ? address(v.stockVerifier()) : address(v.optimizedVerifier()));
            for (uint256 k; k < 4; k++) {
                StratumVault.Proof memory p = ps[k];
                StratumVault.ExtData memory e = es[k];
                vm.expectCall(active, abi.encodeWithSelector(IVerifierVault.verify.selector));
                assertTrue(v.verifyProof(p, e), "valid proof accepted");
                // tampered proof byte, tampered public input, another transaction's proof: refused
                bytes memory good = p.proof;
                p.proof = bytes.concat(good);
                p.proof[100 + 37 * k] ^= 0x01;
                assertFalse(v.verifyProof(p, e), "tampered proof");
                p.proof = good;
                p.publicAmount ^= 1;
                assertFalse(v.verifyProof(p, e), "tampered public amount");
                p.publicAmount ^= 1;
                p.proof = ps[(k + 1) % 4].proof;
                assertFalse(v.verifyProof(p, e), "proof of another transaction");
                p.proof = good;
            }
        }
    }

    function testFuzz_verifierSwitch_tamperedProofFailsUnderBoth(uint256 k, uint256 pos, uint8 x) public {
        StratumVault v = _freshVault();
        x = uint8(bound(x, 1, 255));
        StratumVault.Proof memory p = _proof(txKeys[k % 4]);
        StratumVault.ExtData memory e = _ext(txKeys[k % 4]);
        pos = bound(pos, 0, p.proof.length - 1);
        p.proof[pos] = p.proof[pos] ^ bytes1(x);
        assertFalse(v.verifyProof(p, e), "optimized");
        _toStock(v);
        assertFalse(v.verifyProof(p, e), "stock");
    }

    function test_verifierSwitch_transactUnderStock() public {
        _toStock(vault);
        IVerifierVault s = vault.stockVerifier();
        vm.expectCall(address(s), abi.encodeWithSelector(IVerifierVault.verify.selector));
        _setup3(); // the deposit is a proof transaction
        vm.expectCall(address(s), abi.encodeWithSelector(IVerifierVault.verify.selector));
        vault.transact(_proof("transfer"), _ext("transfer"));
        assertEq(wbnb.balanceOf(RELAYER), 0.00997 ether);
        vm.expectCall(address(s), abi.encodeWithSelector(IVerifierVault.verify.selector));
        vault.transact(_proof("withdraw"), _ext("withdraw"));
        emit log_named_uint("withdraw gas, stock verifier", vm.lastCallGas().gasTotalUsed);
        assertEq(tokenA.balanceOf(RECIPIENT), 39 ether - 0.117 ether);

        // back to optimized after the announced week: the next transaction uses it
        vm.prank(admin);
        vault.announceOptimizedVerifier();
        vm.warp(block.timestamp + 7 days);
        vm.expectCall(address(vault.optimizedVerifier()), abi.encodeWithSelector(IVerifierVault.verify.selector));
        vault.transact(_proof("swap"), _ext("swap"));
        assertEq(tokenB.balanceOf(address(vault)), 99.7 ether);
    }

    function test_vaultFitsEip170() public {
        StratumVault v = _freshVault();
        emit log_named_uint("StratumVault runtime bytes", address(v).code.length);
        assertLe(address(v).code.length, 24_576, "EIP-170");
    }
}
