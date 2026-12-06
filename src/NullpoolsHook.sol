// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/*
    .-==========-.
  .'   .----.     '.
 /    /      \      \
|    |  .--.  |      |
|    | (    ) |      |
 \    \ '--' /      /
  '.   '----'    .'
    '-.______.-'

  NULLPOOLS
  Permissionless privacy pool factory and onchain exchange.
  Explore. Create. Swap. Shield. Unshield. Earn.
  https://nullpools.com
*/

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {NullpoolsFeeDistributor} from "./NullpoolsFeeDistributor.sol";
import {NullpoolsMarketRegistry} from "./NullpoolsMarketRegistry.sol";
import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

/// @notice Uniswap v4 hook that restricts swaps to the Nullpools router and splits one 1% output fee.
/// @dev The 0.3% LP share is donated to in-range positions through PoolManager.donate.
/// @dev Must be deployed at an address whose low 14 bits are 0x20cc. This hook is not
///      production-ready until the fork tests, configuration, and independent review pass.
contract NullpoolsHook is NullpoolsUpgradeable {
    using PoolIdLibrary for PoolKey;

    uint160 public constant ALL_HOOK_MASK = (1 << 14) - 1;
    uint160 public constant REQUIRED_HOOK_FLAGS = 0x20cc;
    uint256 public constant TOTAL_TAX_BPS = 100;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    IPoolManager public poolManager;
    NullpoolsMarketRegistry public marketRegistry;
    NullpoolsFeeDistributor public feeDistributor;
    address public quoter;
    address public deploymentAdmin;

    address public factory;
    address public router;
    bool public protocolConfigured;

    struct PendingFee {
        Currency currency;
        address creator;
        uint128 amount;
    }

    mapping(bytes32 poolId => PendingFee fee) private pendingFees;

    error InvalidConfiguration();
    error InvalidHookAddress(address hook, uint160 actualFlags, uint160 requiredFlags);
    error OnlyDeploymentAdmin();
    error ProtocolAlreadyConfigured();
    error OnlyPoolManager();
    error OnlyRouter();
    error UnauthorizedSwapSender(address sender);
    error InvalidPoolKey();
    error MarketNotActive(bytes32 poolId);
    error PendingFeeNotCollected(bytes32 poolId);
    error InvalidSwapAmount();
    error FeeExceedsOutput();
    error FeeAmountOverflow();

    event ProtocolConfigured(address indexed factory, address indexed router);
    event SwapTaxCollected(bytes32 indexed poolId, address indexed creator, address indexed currency, uint256 amount);
    event SwapFeeDistributed(
        bytes32 indexed poolId,
        address indexed currency,
        address indexed creator,
        uint256 creatorAmount,
        uint256 lpAmount,
        uint256 treasuryAmount
    );

    function initialize(
        address initialUpgradeAdmin,
        IPoolManager poolManager_,
        NullpoolsMarketRegistry registry_,
        NullpoolsFeeDistributor feeDistributor_,
        address quoter_,
        address deploymentAdmin_
    ) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (
            address(poolManager_) == address(0) || address(registry_) == address(0)
                || address(feeDistributor_) == address(0) || quoter_ == address(0) || deploymentAdmin_ == address(0)
        ) revert InvalidConfiguration();

        uint160 actualFlags = uint160(address(this)) & ALL_HOOK_MASK;
        if (actualFlags != REQUIRED_HOOK_FLAGS) {
            revert InvalidHookAddress(address(this), actualFlags, REQUIRED_HOOK_FLAGS);
        }

        poolManager = poolManager_;
        marketRegistry = registry_;
        feeDistributor = feeDistributor_;
        quoter = quoter_;
        deploymentAdmin = deploymentAdmin_;
    }

    /// @notice One-time setup that breaks the factory/router/hook deployment cycle.
    function configureProtocol(address factory_, address router_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (protocolConfigured) revert ProtocolAlreadyConfigured();
        if (factory_ == address(0) || router_ == address(0)) revert InvalidConfiguration();

        factory = factory_;
        router = router_;
        protocolConfigured = true;
        emit ProtocolConfigured(factory_, router_);
    }

    function beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        external
        view
        whenNotEmergencyPaused
        returns (bytes4)
    {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        if (!protocolConfigured || sender != factory || address(key.hooks) != address(this) || sqrtPriceX96 == 0) {
            revert InvalidPoolKey();
        }
        return this.beforeInitialize.selector;
    }

    function beforeSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        bytes calldata
    ) external whenNotEmergencyPaused returns (bytes4, BeforeSwapDelta, uint24) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _validateSwapSender(sender);
        bytes32 poolId = PoolId.unwrap(key.toId());
        address creator = _validateActiveMarket(poolId, key);

        if (params.amountSpecified == type(int256).min) revert InvalidSwapAmount();
        if (params.amountSpecified < 0) return (this.beforeSwap.selector, BeforeSwapDelta.wrap(0), 0);
        if (params.amountSpecified == 0) revert InvalidSwapAmount();

        // For exact-output swaps, add the fee to the requested output so the caller
        // still receives the requested net amount after the hook takes its share.
        uint128 fee = _calculateExactOutputFee(uint256(params.amountSpecified));
        Currency outputCurrency = params.zeroForOne ? key.currency1 : key.currency0;
        _recordPendingFee(poolId, outputCurrency, creator, fee);
        if (fee > uint128(type(int128).max)) revert FeeAmountOverflow();
        return (this.beforeSwap.selector, toBeforeSwapDelta(int128(fee), 0), 0);
    }

    function afterSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta swapDelta,
        bytes calldata
    ) external whenNotEmergencyPaused returns (bytes4, int128 unspecifiedDelta) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _validateSwapSender(sender);

        if (params.amountSpecified < 0) {
            bytes32 poolId = PoolId.unwrap(key.toId());
            address creator = _validateActiveMarket(poolId, key);
            int128 outputDelta = params.zeroForOne ? swapDelta.amount1() : swapDelta.amount0();
            if (outputDelta == type(int128).min) revert InvalidSwapAmount();
            uint256 grossOutput =
                uint256(outputDelta < 0 ? -int256(outputDelta) : int256(outputDelta));
            uint128 fee = _calculateFee(grossOutput);
            if (fee >= grossOutput) revert FeeExceedsOutput();
            Currency outputCurrency = params.zeroForOne ? key.currency1 : key.currency0;
            _recordPendingFee(poolId, outputCurrency, creator, fee);
            return (this.afterSwap.selector, int128(fee));
        }

        return (this.afterSwap.selector, 0);
    }

    /// @notice Collect the hook's PoolManager delta after the router settles the swap input.
    function collectFee(PoolKey calldata key) external whenNotEmergencyPaused {
        if (msg.sender != router) revert OnlyRouter();
        bytes32 id = PoolId.unwrap(key.toId());
        PendingFee memory fee = pendingFees[id];
        if (fee.amount == 0) revert PendingFeeNotCollected(id);
        delete pendingFees[id];

        address currency = Currency.unwrap(fee.currency);
        bool isCurrency0;
        if (currency == Currency.unwrap(key.currency0)) {
            isCurrency0 = true;
        } else if (currency != Currency.unwrap(key.currency1)) {
            revert InvalidPoolKey();
        }

        uint256 creatorAmount = uint256(fee.amount) * 50 / 100;
        uint256 lpAmount = uint256(fee.amount) * 30 / 100;
        uint256 treasuryAmount = uint256(fee.amount) - creatorAmount - lpAmount;
        uint256 distributorAmount = creatorAmount + treasuryAmount;

        if (distributorAmount != 0) {
            poolManager.take(fee.currency, address(feeDistributor), distributorAmount);
            feeDistributor.accountFee(id, currency, fee.creator, creatorAmount, treasuryAmount);
        }
        if (lpAmount != 0) {
            poolManager.donate(
                key,
                isCurrency0 ? lpAmount : 0,
                isCurrency0 ? 0 : lpAmount,
                bytes("")
            );
        }

        emit SwapTaxCollected(id, fee.creator, currency, fee.amount);
        emit SwapFeeDistributed(id, currency, fee.creator, creatorAmount, lpAmount, treasuryAmount);
    }

    function _validateSwapSender(address sender) private view {
        if (!protocolConfigured) revert InvalidConfiguration();
        if (sender != router && sender != quoter) revert UnauthorizedSwapSender(sender);
    }

    function _validateActiveMarket(bytes32 poolId, PoolKey calldata key) private view returns (address creator) {
        NullpoolsMarketRegistry.Market memory market = marketRegistry.getMarket(poolId);
        if (market.registeredAtBlock == 0 || !market.active) revert MarketNotActive(poolId);
        if (
            market.currency0 != Currency.unwrap(key.currency0) || market.currency1 != Currency.unwrap(key.currency1)
                || market.hook != address(this) || market.poolFee != key.fee || market.tickSpacing != key.tickSpacing
        ) revert InvalidPoolKey();
        return market.creator;
    }

    function _recordPendingFee(bytes32 poolId, Currency currency, address creator, uint128 amount) private {
        if (pendingFees[poolId].amount != 0) revert PendingFeeNotCollected(poolId);
        pendingFees[poolId] = PendingFee({currency: currency, creator: creator, amount: amount});
    }

    function _calculateFee(uint256 grossOutput) private pure returns (uint128) {
        if (grossOutput == 0) revert InvalidSwapAmount();
        // The 1% fee is rounded up to the smallest token unit so small swaps cannot bypass it.
        uint256 fee = grossOutput / 100 + (grossOutput % 100 == 0 ? 0 : 1);
        if (fee > uint256(uint128(type(int128).max))) revert FeeAmountOverflow();
        return uint128(fee);
    }

    function _calculateExactOutputFee(uint256 netOutput) private pure returns (uint128) {
        if (netOutput == 0) revert InvalidSwapAmount();
        // Fee is 1% of gross output; ceil(netOutput / 99) supplies the amount
        // needed on top of the user's exact-output request.
        uint256 fee = netOutput / 99 + (netOutput % 99 == 0 ? 0 : 1);
        if (fee > uint256(uint128(type(int128).max))) revert FeeAmountOverflow();
        return uint128(fee);
    }
}
