// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestToken
/// @notice TESTNET ONLY. A plain ERC-20 with chosen decimals (18 like BSC USDT, 6 to exercise the 6-decimal path,
///         18 for test memes). The whole initial supply goes to `holder` (the deployer, who seeds the DEX pools).
///         The owner can mint; anyone can draw a small faucet amount once per FAUCET_COOLDOWN (0 = no faucet). The
///         owner can change the amount (setFaucetAmount), e.g. raise it once the DEX pools hold more liquidity.
///         No fee on transfer, no hooks: the vault requires received == sent.
contract TestToken is ERC20 {
    uint256 public constant FAUCET_COOLDOWN = 1 days;

    uint8 private immutable _dec;
    address public owner;
    /// @notice tokens one faucet() call hands out (raw units); 0 = faucet off
    uint256 public faucetAmount;
    mapping(address => uint256) public lastFaucet;

    event OwnerSet(address owner);
    event FaucetAmountSet(uint256 amount);

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        uint256 initialSupply,
        address holder,
        address owner_,
        uint256 faucetAmount_
    ) ERC20(name_, symbol_) {
        _dec = decimals_;
        owner = owner_;
        faucetAmount = faucetAmount_;
        if (initialSupply > 0) _mint(holder, initialSupply);
        emit OwnerSet(owner_);
        emit FaucetAmountSet(faucetAmount_);
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        require(msg.sender == owner, "only owner");
        _mint(to, amount);
    }

    function setOwner(address o) external {
        require(msg.sender == owner, "only owner");
        owner = o;
        emit OwnerSet(o);
    }

    /// @notice the owner sets what one faucet() call hands out (raw units; 0 turns the faucet off)
    function setFaucetAmount(uint256 amount) external {
        require(msg.sender == owner, "only owner");
        faucetAmount = amount;
        emit FaucetAmountSet(amount);
    }

    /// @notice testnet faucet: `faucetAmount` to the caller, at most once per FAUCET_COOLDOWN
    function faucet() external {
        require(faucetAmount > 0, "faucet off");
        uint256 last = lastFaucet[msg.sender];
        require(last == 0 || block.timestamp >= last + FAUCET_COOLDOWN, "faucet cooldown");
        lastFaucet[msg.sender] = block.timestamp;
        _mint(msg.sender, faucetAmount);
    }
}
