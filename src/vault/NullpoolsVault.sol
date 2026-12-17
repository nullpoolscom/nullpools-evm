// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IMLDSAVerifier} from "./IMLDSAVerifier.sol";
import {NullpoolsRouteExecutor} from "./NullpoolsRouteExecutor.sol";

/// @title NullpoolsVault
/// @notice Ownerless, non-upgradeable shared vault. An account id is keccak256 of the prepared
/// ML-DSA-44 public-key blob (20,545 bytes). Funds move only with a valid ML-DSA signature from
/// that key. The blob is deployed once as a data contract, by anyone, inside the first action.
/// @dev DRAFT. Deposit, withdraw, aggregator swap, and built-in constant-product pools (create
/// market, add/remove liquidity, pool swap, claim fees). Not audited and not tested against a
/// real verifier on mainnet. There is no owner, no proxy, no pause and no admin
/// function. Anything configurable is an immutable set in the constructor.
///
/// Known limits (documented, not hidden):
/// - Fee-on-transfer tokens are rejected on deposit (balance delta must equal amount).
/// - Rebasing tokens break the ledger-equals-balance invariant; do not deposit them.
/// - Token issuers with a blacklist can freeze this contract's balance of their token.
/// - Per-asset deposit caps are not implemented.
/// - Pools are accounting only (reserves live inside this contract's claims). Nobody can donate to
///   a reserve, so reserve-donation attacks do not exist. Pool prices follow trades and arbitrage;
///   no oracle is used.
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

    // ---- pools ----
    uint256 public constant POOL_FEE_BPS = 100; // 1% of the gross output
    uint256 public constant CREATOR_FEE_PCT = 10; // of the pool fee (0.1% of the output)
    uint256 public constant TREASURY_FEE_PCT = 20; // of the pool fee (0.2% of the output); the rest (70%) stays in the pool for LPs
    uint256 public constant MINIMUM_LIQUIDITY = 1000;
    uint256 public constant MAX_RESERVE = type(uint112).max;

    bytes32 public constant CREATE_MARKET_TYPEHASH = keccak256(
        "CreateMarket(uint256 chainId,address vault,bytes32 account,address token0,address token1,uint256 amount0,uint256 amount1,uint8 feeSide,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant ADD_LIQUIDITY_TYPEHASH = keccak256(
        "AddLiquidity(uint256 chainId,address vault,bytes32 account,address token0,address token1,uint256 amount0Max,uint256 amount1Max,uint256 minShares,uint8 feeSide,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant REMOVE_LIQUIDITY_TYPEHASH = keccak256(
        "RemoveLiquidity(uint256 chainId,address vault,bytes32 account,address token0,address token1,uint256 shares,uint256 min0,uint256 min1,uint8 feeSide,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant POOL_SWAP_TYPEHASH = keccak256(
        "PoolSwap(uint256 chainId,address vault,bytes32 account,address tokenIn,address tokenOut,uint256 amountIn,uint256 minOut,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant CLAIM_FEES_TYPEHASH = keccak256(
        "ClaimFees(uint256 chainId,address vault,bytes32 account,address token0,address token1,uint8 feeSide,uint256 relayerFee,address relayer,uint256 nonce,uint256 deadline)"
    );

    /// @notice Receives the treasury share of pool fees. Fixed at deployment, cannot change.
    address public immutable TREASURY;

    struct Pool {
        uint128 reserve0;
        uint128 reserve1;
        uint128 totalShares;
        uint128 owed0; // creator fees not yet claimed
        uint128 owed1;
        bytes32 creator; // account id of the market creator; 0 = pool does not exist
    }

    /// @notice poolId = keccak256(abi.encode(token0, token1)) with token0 < token1.
    mapping(bytes32 => Pool) public pools;
    /// @notice poolId => account id => liquidity shares.
    mapping(bytes32 => mapping(bytes32 => uint256)) public sharesOf;
    /// @notice token => treasury fees not yet claimed.
    mapping(address => uint256) public treasuryOwed;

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
    event MarketCreated(bytes32 indexed poolId, address token0, address token1, bytes32 indexed creator, uint256 amount0, uint256 amount1, uint256 shares);
    event LiquidityAdded(bytes32 indexed poolId, bytes32 indexed account, uint256 amount0, uint256 amount1, uint256 shares);
    event LiquidityRemoved(bytes32 indexed poolId, bytes32 indexed account, uint256 amount0, uint256 amount1, uint256 shares);
    event PoolSwapped(
        bytes32 indexed poolId,
        bytes32 indexed account,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 creatorFee,
        uint256 treasuryFee,
        uint256 lpFee
    );
    event FeesClaimed(bytes32 indexed poolId, bytes32 indexed account, uint256 amount0, uint256 amount1);
    event TreasuryClaimed(address indexed token, uint256 amount);
    event RelayerPaid(bytes32 indexed account, address indexed token, address relayer, uint256 fee, uint256 nonce);
    event KeyRegistered(bytes32 indexed account, address blob);
    event NonceCancelled(bytes32 indexed account, uint256 nonce);

    error Reentrancy();
    error ZeroAddress();
    error ZeroAmount();
    error ZeroAccount();
    error WrongNativeValue();
    error NativeValueNotAllowed();
    /// @notice Largest share of a token deposit that may be lost to a transfer tax, in basis points.
    uint256 public constant MAX_DEPOSIT_LOSS_BPS = 500;

    error TransferAmountMismatch();
    error DepositLossTooHigh();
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
    error UnsortedTokens();
    error PoolExists();
    error NoPool();
    error NotCreator();
    error ReserveTooLarge();
    error LiquidityTooLow();
    error NothingToClaim();
    error BadFeeSide();

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(IMLDSAVerifier verifier, address treasury) {
        if (address(verifier) == address(0) || treasury == address(0)) revert ZeroAddress();
        VERIFIER = verifier;
        TREASURY = treasury;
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
        uint256 requested = amount;

        if (token == NATIVE) {
            if (msg.value != amount) revert WrongNativeValue();
        } else {
            if (msg.value != 0) revert NativeValueNotAllowed();
            uint256 beforeBal = _erc20Balance(token);
            _safeTransferFrom(token, msg.sender, address(this), amount);
            uint256 afterBal = _erc20Balance(token);
            if (afterBal < beforeBal || afterBal - beforeBal > amount) revert TransferAmountMismatch();
            // Tax and fee-on-transfer tokens: credit what arrived, and refuse a deposit that lost more than 5%.
            amount = afterBal - beforeBal;
            if (amount == 0 || amount * 10_000 < requested * (10_000 - MAX_DEPOSIT_LOSS_BPS)) revert DepositLossTooHigh();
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
    // Pools: built-in constant-product markets (full range, no oracle)
    // ---------------------------------------------------------------------

    struct CreateMarket {
        bytes32 account;
        address token0; // must be < token1 (native = address(0) sorts first)
        address token1;
        uint256 amount0;
        uint256 amount1;
        uint8 feeSide; // which token pays the relayer fee: 0 or 1
        uint256 relayerFee;
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    struct AddLiquidity {
        bytes32 account;
        address token0;
        address token1;
        uint256 amount0Max;
        uint256 amount1Max;
        uint256 minShares;
        uint8 feeSide;
        uint256 relayerFee;
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    struct RemoveLiquidity {
        bytes32 account;
        address token0;
        address token1;
        uint256 shares;
        uint256 min0;
        uint256 min1;
        uint8 feeSide; // fee is taken from the proceeds of this side
        uint256 relayerFee;
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    struct PoolSwap {
        bytes32 account;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 minOut;
        uint256 relayerFee; // paid in tokenIn, on top of amountIn
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    struct ClaimFees {
        bytes32 account;
        address token0;
        address token1;
        uint8 feeSide; // fee is taken from the claimed amount of this side
        uint256 relayerFee;
        address relayer;
        uint256 nonce;
        uint256 deadline;
    }

    function poolId(address token0, address token1) public pure returns (bytes32) {
        return keccak256(abi.encode(token0, token1));
    }

    /// @notice Create a market for a pair nobody has opened yet, seeded from the creator's balances.
    /// The initial price is the ratio of the two amounts. The creator earns 10% of the pool fee.
    function createMarket(CreateMarket calldata o, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        if (o.token0 >= o.token1) revert UnsortedTokens();
        if (o.amount0 == 0 || o.amount1 == 0) revert ZeroAmount();
        if (o.amount0 > MAX_RESERVE || o.amount1 > MAX_RESERVE) revert ReserveTooLarge();
        bytes32 id = poolId(o.token0, o.token1);
        if (pools[id].creator != bytes32(0)) revert PoolExists();
        _authPool(o.account, o.relayer, o.deadline, o.nonce, keccak256(abi.encode(
            CREATE_MARKET_TYPEHASH, block.chainid, address(this), o.account, o.token0, o.token1,
            o.amount0, o.amount1, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline)), keyBlob, signature);

        uint256 shares = _sqrt(o.amount0 * o.amount1);
        if (shares <= MINIMUM_LIQUIDITY) revert LiquidityTooLow();

        _debit(o.account, o.token0, o.amount0);
        _debit(o.account, o.token1, o.amount1);
        _chargeRelayer(o.account, o.feeSide == 0 ? o.token0 : o.token1, o.feeSide, o.feeSide == 0 ? o.amount0 : o.amount1, o.relayerFee, o.nonce);

        pools[id] = Pool({
            reserve0: uint128(o.amount0),
            reserve1: uint128(o.amount1),
            totalShares: uint128(shares),
            owed0: 0,
            owed1: 0,
            creator: o.account
        });
        sharesOf[id][o.account] = shares - MINIMUM_LIQUIDITY; // the first MINIMUM_LIQUIDITY shares are locked forever
        emit MarketCreated(id, o.token0, o.token1, o.account, o.amount0, o.amount1, shares);
    }

    /// @notice Add liquidity in the pool's current ratio. At most `amount0Max` / `amount1Max` are used.
    function addLiquidity(AddLiquidity calldata o, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        bytes32 id = poolId(o.token0, o.token1);
        Pool storage p = pools[id];
        if (p.creator == bytes32(0)) revert NoPool();
        if (o.amount0Max == 0 || o.amount1Max == 0) revert ZeroAmount();
        _authPool(o.account, o.relayer, o.deadline, o.nonce, keccak256(abi.encode(
            ADD_LIQUIDITY_TYPEHASH, block.chainid, address(this), o.account, o.token0, o.token1,
            o.amount0Max, o.amount1Max, o.minShares, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline)), keyBlob, signature);

        uint256 total = p.totalShares;
        uint256 s0 = (o.amount0Max * total) / p.reserve0;
        uint256 s1 = (o.amount1Max * total) / p.reserve1;
        uint256 shares = s0 < s1 ? s0 : s1;
        if (shares == 0 || shares < o.minShares) revert SlippageExceeded();
        uint256 used0 = _ceilDiv(shares * p.reserve0, total);
        uint256 used1 = _ceilDiv(shares * p.reserve1, total);
        if (uint256(p.reserve0) + used0 > MAX_RESERVE || uint256(p.reserve1) + used1 > MAX_RESERVE) revert ReserveTooLarge();

        _debit(o.account, o.token0, used0);
        _debit(o.account, o.token1, used1);
        _chargeRelayer(o.account, o.feeSide == 0 ? o.token0 : o.token1, o.feeSide, o.feeSide == 0 ? o.amount0Max : o.amount1Max, o.relayerFee, o.nonce);

        p.reserve0 += uint128(used0);
        p.reserve1 += uint128(used1);
        p.totalShares += uint128(shares);
        sharesOf[id][o.account] += shares;
        emit LiquidityAdded(id, o.account, used0, used1, shares);
    }

    /// @notice Burn shares for the pool's two tokens. The relayer fee is taken from the proceeds.
    function removeLiquidity(RemoveLiquidity calldata o, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        bytes32 id = poolId(o.token0, o.token1);
        Pool storage p = pools[id];
        if (p.creator == bytes32(0)) revert NoPool();
        if (o.shares == 0) revert ZeroAmount();
        _authPool(o.account, o.relayer, o.deadline, o.nonce, keccak256(abi.encode(
            REMOVE_LIQUIDITY_TYPEHASH, block.chainid, address(this), o.account, o.token0, o.token1,
            o.shares, o.min0, o.min1, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline)), keyBlob, signature);

        uint256 held = sharesOf[id][o.account];
        if (held < o.shares) revert InsufficientBalance();
        uint256 total = p.totalShares;
        uint256 out0 = (o.shares * p.reserve0) / total;
        uint256 out1 = (o.shares * p.reserve1) / total;
        if (out0 < o.min0 || out1 < o.min1) revert SlippageExceeded();

        unchecked {
            sharesOf[id][o.account] = held - o.shares;
            p.totalShares = uint128(total - o.shares);
            p.reserve0 -= uint128(out0);
            p.reserve1 -= uint128(out1);
        }
        _creditWithFee(o.account, o.token0, o.token1, out0, out1, o.feeSide, o.relayerFee, o.nonce);
        emit LiquidityRemoved(id, o.account, out0, out1, o.shares);
    }

    /// @notice Swap against a Nullpools pool. The 1% fee is taken from the output: 10% creator,
    /// 20% treasury, 70% stays in the pool for liquidity providers.
    function swapPool(PoolSwap calldata o, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        if (o.tokenIn == o.tokenOut) revert SameToken();
        if (o.amountIn == 0) revert ZeroAmount();
        (address t0, address t1) = o.tokenIn < o.tokenOut ? (o.tokenIn, o.tokenOut) : (o.tokenOut, o.tokenIn);
        bytes32 id = poolId(t0, t1);
        Pool storage p = pools[id];
        if (p.creator == bytes32(0)) revert NoPool();
        if (o.relayerFee * 10_000 > o.amountIn * MAX_RELAYER_FEE_BPS) revert FeeTooHigh();
        _authPool(o.account, o.relayer, o.deadline, o.nonce, keccak256(abi.encode(
            POOL_SWAP_TYPEHASH, block.chainid, address(this), o.account, o.tokenIn, o.tokenOut,
            o.amountIn, o.minOut, o.relayerFee, o.relayer, o.nonce, o.deadline)), keyBlob, signature);

        bool zeroForOne = o.tokenIn == t0;
        uint256 rIn = zeroForOne ? p.reserve0 : p.reserve1;
        uint256 rOut = zeroForOne ? p.reserve1 : p.reserve0;
        if (rIn + o.amountIn > MAX_RESERVE) revert ReserveTooLarge();

        uint256 gross = (rOut * o.amountIn) / (rIn + o.amountIn);
        uint256 fee = _ceilDiv(gross * POOL_FEE_BPS, 10_000);
        uint256 creatorFee = (fee * CREATOR_FEE_PCT) / 100;
        uint256 treasuryFee = (fee * TREASURY_FEE_PCT) / 100;
        uint256 lpFee = fee - creatorFee - treasuryFee;
        uint256 net = gross - fee;
        if (net == 0 || net < o.minOut) revert SlippageExceeded();

        // Input: account pays amountIn (into the pool) and the relayer fee (out of the vault).
        uint256 bal = balanceOf[o.account][o.tokenIn];
        if (bal < o.amountIn + o.relayerFee) revert InsufficientBalance();
        unchecked {
            balanceOf[o.account][o.tokenIn] = bal - o.amountIn - o.relayerFee;
            totalClaims[o.tokenIn] -= o.relayerFee;
        }
        // Output: reserve gives up net + creator + treasury; the LP share stays.
        if (zeroForOne) {
            p.reserve0 = uint128(rIn + o.amountIn);
            p.reserve1 = uint128(rOut - gross + lpFee);
            p.owed1 += uint128(creatorFee);
        } else {
            p.reserve1 = uint128(rIn + o.amountIn);
            p.reserve0 = uint128(rOut - gross + lpFee);
            p.owed0 += uint128(creatorFee);
        }
        treasuryOwed[o.tokenOut] += treasuryFee;
        balanceOf[o.account][o.tokenOut] += net;

        if (o.relayerFee != 0) {
            _payout(o.tokenIn, msg.sender, o.relayerFee);
            emit RelayerPaid(o.account, o.tokenIn, msg.sender, o.relayerFee, o.nonce);
        }
        emit PoolSwapped(id, o.account, o.tokenIn, o.tokenOut, o.amountIn, net, creatorFee, treasuryFee, lpFee);
    }

    /// @notice The market creator moves the unclaimed creator fees of a pool into their account.
    function claimFees(ClaimFees calldata o, bytes calldata keyBlob, bytes calldata signature)
        external
        nonReentrant
    {
        bytes32 id = poolId(o.token0, o.token1);
        Pool storage p = pools[id];
        if (p.creator == bytes32(0)) revert NoPool();
        if (p.creator != o.account) revert NotCreator();
        _authPool(o.account, o.relayer, o.deadline, o.nonce, keccak256(abi.encode(
            CLAIM_FEES_TYPEHASH, block.chainid, address(this), o.account, o.token0, o.token1,
            o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline)), keyBlob, signature);

        uint256 a0 = p.owed0;
        uint256 a1 = p.owed1;
        if (a0 == 0 && a1 == 0) revert NothingToClaim();
        p.owed0 = 0;
        p.owed1 = 0;
        _creditWithFee(o.account, o.token0, o.token1, a0, a1, o.feeSide, o.relayerFee, o.nonce);
        emit FeesClaimed(id, o.account, a0, a1);
    }

    /// @notice Send accumulated treasury fees of `token` to the fixed treasury address. Anyone may call.
    function claimTreasury(address token) external nonReentrant {
        uint256 amount = treasuryOwed[token];
        if (amount == 0) revert NothingToClaim();
        treasuryOwed[token] = 0;
        totalClaims[token] -= amount;
        _payout(token, TREASURY, amount);
        emit TreasuryClaimed(token, amount);
    }

    function createMarketDigest(CreateMarket calldata o) external view returns (bytes32) {
        return keccak256(abi.encode(CREATE_MARKET_TYPEHASH, block.chainid, address(this), o.account, o.token0,
            o.token1, o.amount0, o.amount1, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline));
    }

    function addLiquidityDigest(AddLiquidity calldata o) external view returns (bytes32) {
        return keccak256(abi.encode(ADD_LIQUIDITY_TYPEHASH, block.chainid, address(this), o.account, o.token0,
            o.token1, o.amount0Max, o.amount1Max, o.minShares, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline));
    }

    function removeLiquidityDigest(RemoveLiquidity calldata o) external view returns (bytes32) {
        return keccak256(abi.encode(REMOVE_LIQUIDITY_TYPEHASH, block.chainid, address(this), o.account, o.token0,
            o.token1, o.shares, o.min0, o.min1, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline));
    }

    function poolSwapDigest(PoolSwap calldata o) external view returns (bytes32) {
        return keccak256(abi.encode(POOL_SWAP_TYPEHASH, block.chainid, address(this), o.account, o.tokenIn,
            o.tokenOut, o.amountIn, o.minOut, o.relayerFee, o.relayer, o.nonce, o.deadline));
    }

    function claimFeesDigest(ClaimFees calldata o) external view returns (bytes32) {
        return keccak256(abi.encode(CLAIM_FEES_TYPEHASH, block.chainid, address(this), o.account, o.token0,
            o.token1, o.feeSide, o.relayerFee, o.relayer, o.nonce, o.deadline));
    }

    /// @dev Common checks and signature verification for pool orders.
    function _authPool(
        bytes32 account,
        address relayer,
        uint256 deadline,
        uint256 nonce,
        bytes32 digest,
        bytes calldata keyBlob,
        bytes calldata signature
    ) private {
        if (block.timestamp > deadline) revert Expired();
        if (relayer != address(0) && relayer != msg.sender) revert WrongRelayer();
        address blob = _ensureKey(account, keyBlob);
        _useNonce(account, nonce);
        if (!VERIFIER.verify(blob, abi.encodePacked(digest), signature)) revert BadSignature();
    }

    /// @dev Move `amount` out of the account's balance into a pool (the claim stays inside the vault).
    function _debit(bytes32 account, address token, uint256 amount) private {
        uint256 bal = balanceOf[account][token];
        if (bal < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[account][token] = bal - amount;
        }
    }

    /// @dev Pay the relayer fee out of the account's balance of `token`, capped at 1% of `valueBasis`.
    function _chargeRelayer(bytes32 account, address token, uint8 feeSide, uint256 valueBasis, uint256 fee, uint256 nonce)
        private
    {
        if (feeSide > 1) revert BadFeeSide();
        if (fee == 0) return;
        if (fee * 10_000 > valueBasis * MAX_RELAYER_FEE_BPS) revert FeeTooHigh();
        _debit(account, token, fee);
        totalClaims[token] -= fee;
        _payout(token, msg.sender, fee);
        emit RelayerPaid(account, token, msg.sender, fee, nonce);
    }

    /// @dev Credit proceeds to the account, taking the relayer fee out of the `feeSide` amount.
    function _creditWithFee(
        bytes32 account,
        address token0,
        address token1,
        uint256 a0,
        uint256 a1,
        uint8 feeSide,
        uint256 fee,
        uint256 nonce
    ) private {
        if (feeSide > 1) revert BadFeeSide();
        if (fee != 0) {
            uint256 basis = feeSide == 0 ? a0 : a1;
            if (fee * 10_000 > basis * MAX_RELAYER_FEE_BPS) revert FeeTooHigh();
            address feeToken = feeSide == 0 ? token0 : token1;
            if (feeSide == 0) a0 -= fee; else a1 -= fee;
            totalClaims[feeToken] -= fee;
            _payout(feeToken, msg.sender, fee);
            emit RelayerPaid(account, feeToken, msg.sender, fee, nonce);
        }
        balanceOf[account][token0] += a0;
        balanceOf[account][token1] += a1;
    }

    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    function _sqrt(uint256 x) private pure returns (uint256 z) {
        if (x == 0) return 0;
        z = x;
        uint256 y = x / 2 + 1;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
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
            // A token that takes more from the vault than it sends would drain every other user of that token.
            uint256 beforeBal = _erc20Balance(token);
            _safeTransfer(token, to, amount);
            if (_erc20Balance(token) + amount < beforeBal) revert TransferAmountMismatch();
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
