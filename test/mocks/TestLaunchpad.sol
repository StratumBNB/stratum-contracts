// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";

/// @notice Clone-able launch token (EIP-1167 clones of one master, like Launchpad launches)
contract LaunchToken is ERC20 {
    string private _n;
    string private _s;
    bool private _init;

    constructor() ERC20("", "") {
        _init = true; // the master itself is never initialized
    }

    function initialize(string calldata n, string calldata s, uint256 supply, address to) external {
        require(!_init, "initialized");
        _init = true;
        _n = n;
        _s = s;
        _mint(to, supply);
    }

    function name() public view override returns (string memory) {
        return _n;
    }

    function symbol() public view override returns (string memory) {
        return _s;
    }
}

/// @title TestLaunchpad
/// @notice TESTNET ONLY bonding-curve launchpad (a stand-in for mainnet launchpads): launches are EIP-1167 clones,
///         trades are exact-input against the native coin, 1% fee, swapExactIn shape (amount, minOut, recipient,
///         deadline, native input as msg.value). Pricing: constant product with a virtual native reserve.
///         VIRTUAL_BNB keeps its name (ABI); it is the virtual reserve of the chain's native coin.
contract TestLaunchpad {
    uint256 public constant SUPPLY = 1_000_000_000 ether;
    uint256 public constant VIRTUAL_BNB = 10 ether;
    uint256 public constant FEE_BPS = 100;

    address public immutable master;
    address public immutable feeTo;

    struct Pool {
        uint256 quoteReserve; // virtual + real native coin
        uint256 tokenReserve;
    }

    mapping(address => Pool) public pools;

    event Launched(address indexed token, string name, string symbol);
    event Trade(address indexed token, bool buy, uint256 amountIn, uint256 amountOut);

    constructor(address _master, address _feeTo) {
        master = _master;
        feeTo = _feeTo;
    }

    function predictToken(string calldata n, string calldata s) external view returns (address) {
        return Clones.predictDeterministicAddress(master, keccak256(abi.encode(n, s)));
    }

    function launch(string calldata n, string calldata s) external returns (address token) {
        token = Clones.cloneDeterministic(master, keccak256(abi.encode(n, s)));
        LaunchToken(token).initialize(n, s, SUPPLY, address(this));
        pools[token] = Pool(VIRTUAL_BNB, SUPPLY);
        emit Launched(token, n, s);
    }

    function quoteExactIn(address token, bool buy, uint256 amountIn) public view returns (uint256 out) {
        Pool memory p = pools[token];
        require(p.tokenReserve > 0, "unknown token");
        if (buy) {
            uint256 inNet = amountIn - (amountIn * FEE_BPS) / 10_000;
            out = (inNet * p.tokenReserve) / (p.quoteReserve + inNet);
        } else {
            uint256 gross = (amountIn * p.quoteReserve) / (p.tokenReserve + amountIn);
            out = gross - (gross * FEE_BPS) / 10_000;
        }
    }

    function swapExactIn(address token, bool buy, uint256 amountIn, uint256 minOut, address recipient, uint256 deadline)
        external
        payable
        returns (uint256 out)
    {
        require(block.timestamp <= deadline, "expired");
        Pool storage p = pools[token];
        require(p.tokenReserve > 0, "unknown token");
        if (buy) {
            require(msg.value == amountIn, "value != amountIn");
            uint256 fee = (amountIn * FEE_BPS) / 10_000;
            uint256 inNet = amountIn - fee;
            out = (inNet * p.tokenReserve) / (p.quoteReserve + inNet);
            require(out >= minOut, "slippage");
            p.quoteReserve += inNet;
            p.tokenReserve -= out;
            _send(feeTo, fee);
            LaunchToken(token).transfer(recipient, out);
        } else {
            require(msg.value == 0, "no value on sell");
            uint256 gross = (amountIn * p.quoteReserve) / (p.tokenReserve + amountIn);
            require(gross <= p.quoteReserve - VIRTUAL_BNB, "insufficient real liquidity");
            uint256 fee = (gross * FEE_BPS) / 10_000;
            out = gross - fee;
            require(out >= minOut, "slippage");
            LaunchToken(token).transferFrom(msg.sender, address(this), amountIn);
            p.quoteReserve -= gross;
            p.tokenReserve += amountIn;
            _send(feeTo, fee);
            _send(recipient, out);
        }
        emit Trade(token, buy, amountIn, out);
    }

    function _send(address to, uint256 v) internal {
        (bool ok,) = to.call{value: v}("");
        require(ok, "send failed");
    }
}
