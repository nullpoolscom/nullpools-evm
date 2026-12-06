// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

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

/// @notice Authoritative index of Nullpools markets created by the configured factory.
/// @dev This contract does not create pools or custody assets. The factory must verify that
///      the corresponding PoolManager pool is initialized before registering it.
contract NullpoolsMarketRegistry is NullpoolsUpgradeable {
    uint24 public constant MAX_LP_FEE = 1_000_000;
    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint256 public constant MAX_PAGE_SIZE = 100;
    bytes32 public constant ASSET_ID_DOMAIN = keccak256("NULLPOOLS_ASSET_V1");

    struct Market {
        address currency0;
        address currency1;
        bytes32 assetId0;
        bytes32 assetId1;
        address hook;
        address creator;
        uint24 poolFee;
        int24 tickSpacing;
        uint48 registeredAtBlock;
        bool active;
    }

    address public deploymentAdmin;
    address public factory;
    bool private factoryConfigured;
    mapping(bytes32 poolId => Market market) private markets;
    bytes32[] private poolIds;

    error InvalidFactory();
    error OnlyDeploymentAdmin();
    error FactoryAlreadyConfigured();
    error OnlyFactory();
    error InvalidMarket();
    error MarketAlreadyRegistered(bytes32 poolId);
    error MarketNotRegistered(bytes32 poolId);
    error InvalidPage();

    event MarketRegistered(
        bytes32 indexed poolId,
        address indexed creator,
        address indexed currency0,
        address currency1,
        bytes32 assetId0,
        bytes32 assetId1,
        address hook,
        uint24 poolFee,
        int24 tickSpacing
    );
    event MarketStatusChanged(bytes32 indexed poolId, bool active);

    function initialize(address initialUpgradeAdmin, address deploymentAdmin_) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (deploymentAdmin_ == address(0)) revert InvalidFactory();
        deploymentAdmin = deploymentAdmin_;
    }

    /// @notice One-time deployment wiring; no factory change is possible afterward.
    function configureFactory(address factory_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (factoryConfigured) revert FactoryAlreadyConfigured();
        if (factory_ == address(0)) revert InvalidFactory();
        factory = factory_;
        factoryConfigured = true;
    }

    modifier onlyFactory() {
        if (!factoryConfigured || msg.sender != factory) revert OnlyFactory();
        _;
    }

    /// @notice Register a market after the factory has initialized the matching onchain pool.
    /// @dev Native ETH is represented by address(0); currency order must match PoolKey ordering.
    function registerMarket(
        bytes32 poolId,
        address currency0,
        address currency1,
        address hook,
        address creator,
        uint24 poolFee,
        int24 tickSpacing
    ) external onlyFactory whenNotEmergencyPaused {
        if (poolId == bytes32(0) || currency0 >= currency1 || hook == address(0) || creator == address(0)) {
            revert InvalidMarket();
        }
        if (tickSpacing <= 0 || (poolFee != DYNAMIC_FEE_FLAG && poolFee > MAX_LP_FEE)) {
            revert InvalidMarket();
        }
        if (markets[poolId].registeredAtBlock != 0) revert MarketAlreadyRegistered(poolId);

        bytes32 assetId0 = computeAssetId(currency0);
        bytes32 assetId1 = computeAssetId(currency1);
        markets[poolId] = Market({
            currency0: currency0,
            currency1: currency1,
            assetId0: assetId0,
            assetId1: assetId1,
            hook: hook,
            creator: creator,
            poolFee: poolFee,
            tickSpacing: tickSpacing,
            registeredAtBlock: uint48(block.number),
            active: false
        });
        poolIds.push(poolId);

        emit MarketRegistered(
            poolId, creator, currency0, currency1, assetId0, assetId1, hook, poolFee, tickSpacing
        );
    }

    /// @notice Derive the canonical identity for an asset on the current source chain.
    function computeAssetId(address sourceToken) public view returns (bytes32) {
        return keccak256(abi.encode(ASSET_ID_DOMAIN, block.chainid, sourceToken));
    }

    /// @notice Pause or resume routing for a registered market without deleting its history.
    function setMarketActive(bytes32 poolId, bool active) external onlyFactory whenNotEmergencyPaused {
        if (markets[poolId].registeredAtBlock == 0) revert MarketNotRegistered(poolId);
        markets[poolId].active = active;
        emit MarketStatusChanged(poolId, active);
    }

    function getMarket(bytes32 poolId) external view returns (Market memory) {
        return markets[poolId];
    }

    function isActiveMarket(bytes32 poolId) external view returns (bool) {
        return markets[poolId].active && markets[poolId].registeredAtBlock != 0;
    }

    function marketCount() external view returns (uint256) {
        return poolIds.length;
    }

    /// @notice Return stable pool IDs for paginated discovery; use getMarket for each record.
    function getPoolIds(uint256 offset, uint256 limit) external view returns (bytes32[] memory page) {
        if (limit == 0 || limit > MAX_PAGE_SIZE || offset > poolIds.length) revert InvalidPage();

        uint256 remaining = poolIds.length - offset;
        uint256 length = limit < remaining ? limit : remaining;
        page = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            page[i] = poolIds[offset + i];
        }
    }
}
