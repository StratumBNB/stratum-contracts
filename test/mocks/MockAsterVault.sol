// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title MockAsterVault
/// @notice TESTNET ONLY stand-in for Aster's BSC deposit vault (mainnet 0x128463A60784c4D3f46c23Af3f65Ed859Ba87974),
///         which takes no user deposits on BSC testnet. Same deposit entry points and semantics as the real one
///         (docs/adapters.md):
///           depositFor(currency, forAddress, amount, broker)  credit `forAddress` (payable: native via placeholder)
///           deposit(currency, amount, broker)                 credit msg.sender
///           depositNative(broker)                             credit msg.sender with msg.value
///         Unsupported currencies revert with CurrencyNotSupport(). The off-chain Aster ledger is modelled by
///         `credited`; the owner plays the validators' withdrawal payout with `payout`.
contract MockAsterVault {
    using SafeERC20 for IERC20;

    /// @notice the currency placeholder Aster uses for native BNB (msg.value == amount)
    address public constant NATIVE = 0xfdAE1bA7C826aBDc4c99903c8056f82a1A04a615;

    address public owner;
    mapping(address => bool) public supported;
    /// @notice currency => account => amount credited (the mock's view of the Aster account balance)
    mapping(address => mapping(address => uint256)) public credited;

    error CurrencyNotSupport();
    error BadAmount();

    event Deposit(address indexed currency, address indexed account, address indexed from, uint256 amount, uint256 broker);
    event Payout(address indexed currency, address indexed account, address indexed to, uint256 amount);
    event CurrencySet(address indexed currency, bool supported);

    constructor(address _owner, address[] memory currencies) {
        owner = _owner;
        for (uint256 i; i < currencies.length; i++) {
            supported[currencies[i]] = true;
            emit CurrencySet(currencies[i], true);
        }
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "only owner");
        _;
    }

    function setCurrency(address currency, bool on) external onlyOwner {
        supported[currency] = on;
        emit CurrencySet(currency, on);
    }

    function setOwner(address o) external onlyOwner {
        owner = o;
    }

    function depositFor(address currency, address forAddress, uint256 amount, uint256 broker) external payable {
        _deposit(currency, forAddress, amount, broker);
    }

    function deposit(address currency, uint256 amount, uint256 broker) external {
        _deposit(currency, msg.sender, amount, broker);
    }

    function depositNative(uint256 broker) external payable {
        _deposit(NATIVE, msg.sender, msg.value, broker);
    }

    /// @notice the validators' withdrawal payout: debit `account` and pay `to` (Aster pays the account's own address)
    function payout(address currency, address account, address to, uint256 amount) external onlyOwner {
        credited[currency][account] -= amount;
        if (currency == NATIVE) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "send failed");
        } else {
            IERC20(currency).safeTransfer(to, amount);
        }
        emit Payout(currency, account, to, amount);
    }

    function _deposit(address currency, address account, uint256 amount, uint256 broker) internal {
        if (!supported[currency]) revert CurrencyNotSupport();
        if (amount == 0 || account == address(0)) revert BadAmount();
        if (currency == NATIVE) {
            if (msg.value != amount) revert BadAmount();
        } else {
            if (msg.value != 0) revert BadAmount();
            IERC20(currency).safeTransferFrom(msg.sender, address(this), amount);
        }
        credited[currency][account] += amount;
        emit Deposit(currency, account, msg.sender, amount, broker);
    }
}
