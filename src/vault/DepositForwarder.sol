// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IDepositVault {
    function deposit(bytes32 account, address token, uint256 amount) external payable;
}

/// @title DepositForwarder
/// @notice A deposit address for one account and one token. Send the token (or the chain's native asset)
///         to the address this contract will have, then let anyone call `sweep()`: everything held here
///         goes into the vault, credited to the account fixed at deployment.
///
///         The address is deterministic (CREATE2 through the standard deployment proxy, salt = hash of
///         account and token), so it exists as a destination before any code is there. Deploying it also
///         sweeps once, because the constructor calls the same routine. It has no owner and no admin
///         function, and nobody can redirect funds: the vault, account and token are immutable.
///
///         This is a convenience path (for example paying from an exchange withdrawal). It does not hide
///         anything: the sender-to-forwarder transfer and the vault deposit are both public.
contract DepositForwarder {
    address public immutable VAULT;
    bytes32 public immutable ACCOUNT;
    /// @dev address(0) means the chain's native asset.
    address public immutable TOKEN;

    error NothingToSweep();
    error ApproveFailed();

    constructor(address vault, bytes32 account, address token) {
        VAULT = vault;
        ACCOUNT = account;
        TOKEN = token;
        // Deploying with nothing waiting is allowed, so the address can be claimed first.
        _sweep(false);
    }

    receive() external payable {}

    /// @notice Move the full balance into the vault. Anyone may call it; the funds can only go to the account.
    function sweep() external {
        _sweep(true);
    }

    function _sweep(bool strict) private {
        if (TOKEN == address(0)) {
            uint256 amount = address(this).balance;
            if (amount == 0) {
                if (strict) revert NothingToSweep();
                return;
            }
            IDepositVault(VAULT).deposit{value: amount}(ACCOUNT, address(0), amount);
            return;
        }
        (bool ok, bytes memory ret) = TOKEN.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        uint256 bal = ok && ret.length >= 32 ? abi.decode(ret, (uint256)) : 0;
        if (bal == 0) {
            if (strict) revert NothingToSweep();
            return;
        }
        // Approve exactly what is deposited. The vault takes all of it or the whole call reverts.
        (bool a, bytes memory r) = TOKEN.call(abi.encodeWithSignature("approve(address,uint256)", VAULT, bal));
        if (!a || (r.length != 0 && !abi.decode(r, (bool)))) revert ApproveFailed();
        IDepositVault(VAULT).deposit(ACCOUNT, TOKEN, bal);
    }
}
