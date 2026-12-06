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
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {NullpoolsHook} from "./NullpoolsHook.sol";
import {NullpoolsMarketRegistry} from "./NullpoolsMarketRegistry.sol";
import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

interface IUniswapV4StateView {
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

/// @notice Initializes a pool through the verified Uniswap v4 PoolManager and registers it inactive.
/// @dev A market remains unroutable until liquidity is added through the PositionManager and
///      activateMarket verifies nonzero onchain liquidity.
contract NullpoolsFactory is NullpoolsUpgradeable {
    using PoolIdLibrary for PoolKey;

    uint256 public constant CREATION_FEE = 0.001 ether;
    uint24 public constant MAX_LP_FEE = 1_000_000;
    IPoolManager public poolManager;
    NullpoolsMarketRegistry public marketRegistry;
    NullpoolsHook public hook;
    IUniswapV4StateView public stateView;
    address payable public treasury;
    // Retained as reserved slots for storage-layout compatibility; price attestations
    // are no longer used. Pool opening ratios come from creator seed amounts.
    address private __deprecatedMarketPriceSigner;
    mapping(bytes32 nonce => bool used) private __deprecatedUsedPriceNonce;
    bool private entered;

    error InvalidConfiguration();
    error InvalidPoolParameters();
    error IncorrectCreationFee(uint256 supplied, uint256 expected);
    error TreasuryTransferFailed();
    error ReentrantCall();
    error MarketNotRegistered(bytes32 poolId);
    error MarketAlreadyActive(bytes32 poolId);
    error PoolHasNoLiquidity(bytes32 poolId);
    event PoolInitialized(
        bytes32 indexed poolId,
        address indexed creator,
        address indexed currency0,
        address currency1,
        uint24 lpFee,
        int24 tickSpacing,
        uint160 sqrtPriceX96
    );
    event MarketActivated(bytes32 indexed poolId, uint128 liquidity);

    function initialize(
        address initialUpgradeAdmin,
        IPoolManager poolManager_,
        NullpoolsMarketRegistry registry_,
        NullpoolsHook hook_,
        IUniswapV4StateView stateView_,
        address payable treasury_
    ) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (
            address(poolManager_).code.length == 0 || address(registry_).code.length == 0
                || address(hook_).code.length == 0 || address(stateView_).code.length == 0 || treasury_ == address(0)
        ) revert InvalidConfiguration();
        poolManager = poolManager_;
        marketRegistry = registry_;
        hook = hook_;
        stateView = stateView_;
        treasury = treasury_;
    }

    modifier nonReentrant() {
        if (entered) revert ReentrantCall();
        entered = true;
        _;
        entered = false;
    }

    /// @notice Initialize an inactive pool at the creator's deposit-implied price.
    /// @dev Offchain reference quotes are informational. The creator supplies the opening
    ///      price derived from intended seed amounts; routing stays disabled until live
    ///      onchain liquidity is added and verified.
    function createPool(
        Currency currencyA,
        Currency currencyB,
        uint24 lpFee,
        int24 tickSpacing,
        uint160 sqrtPriceX96
    ) external payable nonReentrant whenNotEmergencyPaused returns (bytes32 poolId) {
        if (msg.value != CREATION_FEE) revert IncorrectCreationFee(msg.value, CREATION_FEE);
        address addressA = Currency.unwrap(currencyA);
        address addressB = Currency.unwrap(currencyB);
        if (
            addressA == addressB || tickSpacing <= 0 || lpFee > MAX_LP_FEE || sqrtPriceX96 == 0
        ) revert InvalidPoolParameters();
        (Currency currency0, Currency currency1) =
            uint160(addressA) < uint160(addressB) ? (currencyA, currencyB) : (currencyB, currencyA);
        PoolKey memory key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: lpFee,
            tickSpacing: tickSpacing,
            hooks: IHooks(address(hook))
        });

        poolManager.initialize(key, sqrtPriceX96);
        poolId = PoolId.unwrap(key.toId());
        marketRegistry.registerMarket(
            poolId,
            Currency.unwrap(currency0),
            Currency.unwrap(currency1),
            address(hook),
            msg.sender,
            lpFee,
            tickSpacing
        );

        (bool sent,) = treasury.call{value: CREATION_FEE}("");
        if (!sent) revert TreasuryTransferFailed();

        emit PoolInitialized(
            poolId,
            msg.sender,
            Currency.unwrap(currency0),
            Currency.unwrap(currency1),
            lpFee,
            tickSpacing,
            sqrtPriceX96
        );
    }

    /// @notice Make a registered pool routable only after live StateView reports liquidity.
    function activateMarket(bytes32 poolId) external whenNotEmergencyPaused {
        NullpoolsMarketRegistry.Market memory market = marketRegistry.getMarket(poolId);
        if (market.registeredAtBlock == 0) revert MarketNotRegistered(poolId);
        if (market.active) revert MarketAlreadyActive(poolId);

        uint128 liquidity = stateView.getLiquidity(poolId);
        if (liquidity == 0) revert PoolHasNoLiquidity(poolId);

        marketRegistry.setMarketActive(poolId, true);
        emit MarketActivated(poolId, liquidity);
    }
}
