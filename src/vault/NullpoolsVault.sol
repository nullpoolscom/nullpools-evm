// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IMLDSAVerifier} from "./IMLDSAVerifier.sol";
import {NullpoolsRouteExecutor} from "./NullpoolsRouteExecutor.sol";

/// @title NullpoolsVault
/// @notice Ownerless, non-upgradeable shared vault. An account id is keccak256 of the prepared
/// ML-DSA-44 public-key blob (20,545 bytes). Funds move only with a valid ML-DSA signature from
/// that key. The blob is deployed once as a data contract, by anyone, inside the first action.
/// @dev DRAFT, phase 1 (deposit, withdraw, relayer fee). Not audited and not yet compiled
/// or tested against a real verifier. There is no owner, no proxy, no pause and no admin
/// function. Anything configurable is an immutable set in the constructor.
///
/// Known limits (documented, not hidden):
/// - Fee-on-transfer tokens are rejected on deposit (balance delta must equal amount).
/// - Rebasing tokens break the ledger-equals-balance invariant; do not deposit them.
/// - Token issuers with a blacklist can freeze this contract's balance of their token.
/// - Per-asset deposit caps are not implemented in this phase.
contract NullpoolsVault {
    /// @notice Length of the prepared public-key blob the verifier reads from code.
    uint256 public constant KEY_BLOB_LENGTH = 20_545;

    /// @notice account id => data contract holding that account's prepared key (0 = not registered).
    mapping(bytes32 => address) public keyOf;

    /// @notice Native asset marker.
    address public constant NATIVE = address(0);

    /// @notice Relayer fee hard cap in basis points of the withdrawn amount (1%).
    uint256 public constant MAX_RELAYER_FEE_BPS = 100;

    bytes32 public constant WITHDRAW_TYPEHASH = keccak256(
        "Withdraw(uint256 chainId,address vault,bytes32 account,address token,uint256 amount,address to,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );

    bytes32 public constant SWAP_TYPEHASH = keccak256(
        "Swap(uint256 chainId,address vault,bytes32 account,address tokenIn,address tokenOut,uint256 amountIn,uint256 minOut,bytes32 routeHash,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );

    /// @notice ML-DSA verifier adapter. Immutable by design.
    IMLDSAVerifier public immutable VERIFIER;

    /// @notice Stateless helper that performs the user-signed route call. Created in the constructor.
    NullpoolsRouteExecutor public immutable EXECUTOR;

    /// @notice account id => token => balance owed to that account.
    mapping(bytes32 => mapping(address => uint256)) public balanceOf;

    /// @notice token => total of all account balances. Must equal the vault's token balance.
    mapping(address => uint256) public totalClaims;

    /// @dev account id => nonce word => used-nonce bitmap.
    mapping(bytes32 => mapping(uint256 => uint256)) private _nonceBitmap;

    uint256 private _locked = 1;

    struct Withdraw {
        bytes32 account;
        address token;
        uint256 amount; // amount the recipient receives
        address to;
        uint256 relayerFee; // paid in `token` on top of `amount`, debited from the account
        address relayer; // address(0) = any relayer may execute
        uint256 nonce;
        uint256 deadline;
    }

    event Deposited(bytes32 indexed account, address indexed token, uint256 amount, address indexed depositor);
    event Withdrawn(
        bytes32 indexed account,
        address indexed token,
        address to,
        uint256 amount,
        address relayer,
        uint256 relayerFee,
        uint256 nonce
    );
    struct Swap {
        bytes32 account;
        address tokenIn;
        address tokenOut;
        uint256 amountIn; // maximum input spent on the route
        uint256 minOut; // minimum output credited, else revert
        bytes32 routeHash; // keccak256(abi.encode(target, data)) chosen by the user
        uint256 relayerFee; // paid in tokenIn on top of the spent input
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    event Swapped(
        bytes32 indexed account,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 spent,
        uint256 received,
        address relayer,
        uint256 relayerFee,
        uint256 nonce
    );
    event KeyRegistered(bytes32 indexed account, address blob);
    event NonceCancelled(bytes32 indexed account, uint256 nonce);

    error Reentrancy();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroAccount();
    error WrongNativeValue();
    error NativeValueNotAllowed();
    error TransferAmountMismatch();
    error TransferFailed();
    error Expired();
    error WrongRelayer();
    error NonceUsed();
    error PublicKeyMismatch();
    error BadSignature();
    error FeeTooHigh();
    error InsufficientBalance();
    error SameToken();
    error BadRoute();
    error BadTarget();
    error SpentTooMuch();
    error BalanceDecreased();
    error SlippageExceeded();
    error NativeNotAccepted();
    error KeyNotRegistered();
    error BadKeyBlob();
    error KeyDeployFailed();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(IMLDSAVerifier verifier) {
        if (address(verifier) == address(0)) revert ZeroAddress();
        VERIFIER = verifier;
        EXECUTOR = new NullpoolsRouteExecutor();
    }

    /// @dev Only the executor may send native assets (route refunds and outputs).
    receive() external payable {
        if (msg.sender != address(EXECUTOR)) revert NativeNotAccepted();
    }

    // ---------------------------------------------------------------------
    // Deposit (permissionless; no signature needed to add funds)
    // ---------------------------------------------------------------------

    /// @notice Credit `account` with `amount` of `token`. Use token = address(0) for native.
    function deposit(bytes32 account, address token, uint256 amount) external payable nonReentrant {
        if (account == bytes32(0)) revert ZeroAccount();
        if (amount == 0) revert ZeroAmount();

        if (token == NATIVE) {
            if (msg.value != amount) revert WrongNativeValue();
        } else {
            if (msg.value != 0) revert NativeValueNotAllowed();
            uint256 beforeBal = _erc20Balance(token);
            _safeTransferFrom(token, msg.sender, address(this), amount);
            if (_erc20Balance(token) - beforeBal != amount) revert TransferAmountMismatch();
        }

        balanceOf[account][token] += amount;
        totalClaims[token] += amount;
        emit Deposited(account, token, amount, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Withdraw (signed by the account's ML-DSA key, submitted by any relayer)
    // ---------------------------------------------------------------------

    /// @notice Execute a signed withdrawal. Anyone may submit; the relayer fee goes to msg.sender.
    /// @param order The withdrawal terms the account owner signed.
    /// @param keyBlob Prepared key blob. Pass empty if the account is already registered.
    /// @param signature ML-DSA signature over `withdrawDigest(order)`.
    function withdraw(Withdraw calldata order, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        if (order.to == address(0)) revert ZeroAddress();
        if (order.amount == 0) revert ZeroAmount();
        if (block.timestamp > order.deadline) revert Expired();
        if (order.relayer != address(0) && order.relayer != msg.sender) revert WrongRelayer();
        if (order.relayerFee * 10_000 > order.amount * MAX_RELAYER_FEE_BPS) revert FeeTooHigh();
        address blob = _ensureKey(order.account, keyBlob);

        // Check-and-set the nonce before the (expensive) signature check so replays fail early.
        _useNonce(order.account, order.nonce);

        if (!VERIFIER.verify(blob, abi.encodePacked(withdrawDigest(order)), signature)) revert BadSignature();

        uint256 total = order.amount + order.relayerFee;
        uint256 bal = balanceOf[order.account][order.token];
        if (bal < total) revert InsufficientBalance();

        unchecked {
            balanceOf[order.account][order.token] = bal - total;
            totalClaims[order.token] -= total;
        }

        _payout(order.token, order.to, order.amount);
        if (order.relayerFee != 0) _payout(order.token, msg.sender, order.relayerFee);

        emit Withdrawn(order.account, order.token, order.to, order.amount, msg.sender, order.relayerFee, order.nonce);
    }

    // ---------------------------------------------------------------------
    // Swap (signed route executed through the stateless executor)
    // ---------------------------------------------------------------------

    /// @notice Execute a signed swap. The route (target and calldata) is bound to the signature
    /// through `routeHash`, so the relayer cannot change it. Input spent and output received are
    /// measured from the vault's own balances, never taken from the route's return values.
    function swap(
        Swap calldata o,
        address target,
        bytes calldata data,
        bytes calldata keyBlob,
        bytes calldata signature
    ) external nonReentrant {
        if (o.tokenIn == o.tokenOut) revert SameToken();
        if (o.amountIn == 0) revert ZeroAmount();
        if (block.timestamp > o.deadline) revert Expired();
        if (o.relayer != address(0) && o.relayer != msg.sender) revert WrongRelayer();
        if (o.relayerFee * 10_000 > o.amountIn * MAX_RELAYER_FEE_BPS) revert FeeTooHigh();
        if (target == address(0) || target == address(this) || target == address(EXECUTOR)) revert BadTarget();
        if (keccak256(abi.encode(target, data)) != o.routeHash) revert BadRoute();

        address blob = _ensureKey(o.account, keyBlob);
        _useNonce(o.account, o.nonce);
        if (!VERIFIER.verify(blob, abi.encodePacked(swapDigest(o)), signature)) revert BadSignature();

        uint256 bal = balanceOf[o.account][o.tokenIn];
        if (bal < o.amountIn + o.relayerFee) revert InsufficientBalance();

        uint256 inBefore = _held(o.tokenIn);
        uint256 outBefore = _held(o.tokenOut);

        if (o.tokenIn == NATIVE) {
            EXECUTOR.execute{value: o.amountIn}(o.tokenIn, o.tokenOut, target, data);
        } else {
            _safeTransfer(o.tokenIn, address(EXECUTOR), o.amountIn);
            EXECUTOR.execute(o.tokenIn, o.tokenOut, target, data);
        }

        uint256 inAfter = _held(o.tokenIn);
        uint256 outAfter = _held(o.tokenOut);
        if (inAfter > inBefore) revert BalanceDecreased();
        uint256 spent = inBefore - inAfter;
        if (spent > o.amountIn) revert SpentTooMuch();
        if (outAfter < outBefore) revert BalanceDecreased();
        uint256 received = outAfter - outBefore;
        if (received < o.minOut || received == 0) revert SlippageExceeded();

        uint256 debit = spent + o.relayerFee;
        unchecked {
            balanceOf[o.account][o.tokenIn] = bal - debit;
            totalClaims[o.tokenIn] -= debit;
        }
        balanceOf[o.account][o.tokenOut] += received;
        totalClaims[o.tokenOut] += received;

        if (o.relayerFee != 0) _payout(o.tokenIn, msg.sender, o.relayerFee);

        emit Swapped(o.account, o.tokenIn, o.tokenOut, spent, received, msg.sender, o.relayerFee, o.nonce);
    }

    /// @notice Burn a nonce so a signed-but-unsent order can no longer be executed.
    /// @dev Same authorization as any other action: a signature over the cancel digest.
    function cancelNonce(bytes32 account, uint256 nonce, bytes calldata keyBlob, bytes calldata signature)
        external
    {
        address blob = _ensureKey(account, keyBlob);
        _useNonce(account, nonce);
        if (!VERIFIER.verify(blob, abi.encodePacked(cancelDigest(account, nonce)), signature)) revert BadSignature();
        emit NonceCancelled(account, nonce);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function withdrawDigest(Withdraw calldata o) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                WITHDRAW_TYPEHASH,
                block.chainid,
                address(this),
                o.account,
                o.token,
                o.amount,
                o.to,
                o.relayerFee,
                o.relayer,
                o.nonce,
                o.deadline
            )
        );
    }

    function swapDigest(Swap calldata o) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                SWAP_TYPEHASH,
                block.chainid,
                address(this),
                o.account,
                o.tokenIn,
                o.tokenOut,
                o.amountIn,
                o.minOut,
                o.routeHash,
                o.relayerFee,
                o.relayer,
                o.nonce,
                o.deadline
            )
        );
    }

    function cancelDigest(bytes32 account, uint256 nonce) public view returns (bytes32) {
        return keccak256(abi.encode("NullpoolsCancel", block.chainid, address(this), account, nonce));
    }

    function nonceUsed(bytes32 account, uint256 nonce) external view returns (bool) {
        return _nonceBitmap[account][nonce >> 8] & (1 << (nonce & 0xff)) != 0;
    }

    /// @notice Actual token balance held minus total claims. Must never be negative.
    /// Positive values are tokens sent directly to the vault (stuck; no one can pull them).
    function unaccountedBalance(address token) external view returns (int256) {
        uint256 held = _held(token);
        return int256(held) - int256(totalClaims[token]);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /// @dev Returns the key data contract for `account`, deploying it from `keyBlob` the first time.
    /// The account id is keccak256(blob), so a blob can only ever be registered under its own hash.
    /// Anyone may register any blob; a blob that is not a genuine ML-DSA key only creates an
    /// account whose funds nobody should deposit into (clients derive the blob themselves).
    function _ensureKey(bytes32 account, bytes calldata keyBlob) private returns (address blob) {
        blob = keyOf[account];
        if (blob != address(0)) return blob;
        if (keyBlob.length != KEY_BLOB_LENGTH) revert KeyNotRegistered();
        if (keccak256(keyBlob) != account) revert BadKeyBlob();

        // Init code: PUSH2 len, DUP1, PUSH1 0x0c, PUSH1 0, CODECOPY, PUSH1 0, RETURN, then the blob.
        bytes memory init = abi.encodePacked(
            hex"61", uint16(KEY_BLOB_LENGTH), hex"80600c6000396000f3", keyBlob
        );
        assembly ("memory-safe") {
            blob := create2(0, add(init, 0x20), mload(init), account)
        }
        if (blob == address(0)) revert KeyDeployFailed();
        keyOf[account] = blob;
        emit KeyRegistered(account, blob);
    }

    function _useNonce(bytes32 account, uint256 nonce) private {
        uint256 word = nonce >> 8;
        uint256 bit = 1 << (nonce & 0xff);
        uint256 current = _nonceBitmap[account][word];
        if (current & bit != 0) revert NonceUsed();
        _nonceBitmap[account][word] = current | bit;
    }

    function _payout(address token, address to, uint256 amount) private {
        if (token == NATIVE) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            _safeTransfer(token, to, amount);
        }
    }

    function _held(address token) private view returns (uint256) {
        return token == NATIVE ? address(this).balance : _erc20Balance(token);
    }

    function _erc20Balance(address token) private view returns (uint256) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        if (!ok || data.length < 32) revert TransferFailed();
        return abi.decode(data, (uint256));
    }

    function _safeTransfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory data) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) private {
        (bool ok, bytes memory data) =
            token.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
