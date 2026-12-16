// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title NullpoolsRouteExecutor
/// @notice Stateless helper created by the vault. It holds no funds between calls and has no
/// privileges. The vault sends it the input amount, it performs one arbitrary external call
/// chosen and signed by the user, then it sweeps every remaining unit of the two assets back
/// to the vault. The vault measures its own balance before and after, so nothing this
/// contract reports is trusted.
contract NullpoolsRouteExecutor {
    address public immutable VAULT;

    error OnlyVault();
    error CallFailed(bytes reason);
    error TransferFailed();

    constructor() {
        VAULT = msg.sender;
    }

    /// @dev Targets may refund native assets here; they are swept back at the end of execute.
    receive() external payable {}

    function execute(address tokenIn, address tokenOut, address target, bytes calldata data) external payable {
        if (msg.sender != VAULT) revert OnlyVault();

        uint256 value;
        if (tokenIn == address(0)) {
            value = msg.value;
        } else {
            // Approve exactly what we hold (handles fee-on-transfer inputs). Reset first for
            // tokens that require a zero allowance before a new one.
            uint256 held = _balance(tokenIn);
            _approve(tokenIn, target, 0);
            _approve(tokenIn, target, held);
        }

        (bool ok, bytes memory ret) = target.call{value: value}(data);
        if (!ok) revert CallFailed(ret);

        if (tokenIn != address(0)) _approve(tokenIn, target, 0);
        _sweep(tokenIn);
        _sweep(tokenOut);
    }

    function _sweep(address token) private {
        if (token == address(0)) {
            uint256 bal = address(this).balance;
            if (bal != 0) {
                (bool ok,) = VAULT.call{value: bal}("");
                if (!ok) revert TransferFailed();
            }
        } else {
            uint256 bal = _balance(token);
            if (bal != 0) {
                (bool ok, bytes memory data) = token.call(abi.encodeWithSignature("transfer(address,uint256)", VAULT, bal));
                if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
            }
        }
    }

    function _balance(address token) private view returns (uint256) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        if (!ok || data.length < 32) revert TransferFailed();
        return abi.decode(data, (uint256));
    }

    /// @dev Best effort: some tokens revert on approve(0) or return nothing; ignore failures,
    /// the final sweep protects the vault either way.
    function _approve(address token, address spender, uint256 amount) private {
        (bool ignored,) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, amount));
        ignored;
    }
}
