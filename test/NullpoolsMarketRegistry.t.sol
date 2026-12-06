// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {NullpoolsMarketRegistry} from "../src/NullpoolsMarketRegistry.sol";
import {UpgradeableTestDeploy} from "./UpgradeableTestDeploy.sol";

contract NullpoolsMarketRegistryTest is Test {
    NullpoolsMarketRegistry private registry;

    bytes32 private constant POOL_A = bytes32(uint256(1));
    bytes32 private constant POOL_B = bytes32(uint256(2));
    address private constant TOKEN_1 = address(0x100);
    address private constant TOKEN_2 = address(0x200);
    address private constant HOOK = address(0xBEEF);
    address private constant CREATOR = address(0xCAFE);

    function setUp() public {
        registry = UpgradeableTestDeploy.registry(address(this), address(this));
        registry.configureFactory(address(this));
    }

    function testRegistersMarketsInactiveUntilLiquidityIsVerified() public {
        registry.registerMarket(POOL_A, address(0), TOKEN_1, HOOK, CREATOR, 3_000, 60);

        NullpoolsMarketRegistry.Market memory market = registry.getMarket(POOL_A);
        assertEq(market.currency0, address(0));
        assertEq(market.currency1, TOKEN_1);
        assertEq(market.assetId0, registry.computeAssetId(address(0)));
        assertEq(market.assetId1, registry.computeAssetId(TOKEN_1));
        assertEq(market.creator, CREATOR);
        assertEq(market.poolFee, 3_000);
        assertEq(market.tickSpacing, 60);
        assertEq(uint256(market.registeredAtBlock), block.number);
        assertFalse(market.active);
        assertFalse(registry.isActiveMarket(POOL_A));

        registry.setMarketActive(POOL_A, true);
        assertTrue(registry.isActiveMarket(POOL_A));

        registry.registerMarket(POOL_B, address(0), TOKEN_2, HOOK, CREATOR, 3_000, 60);
        assertEq(registry.getMarket(POOL_B).currency1, TOKEN_2);
        assertEq(
            registry.getMarket(POOL_B).assetId1,
            registry.computeAssetId(TOKEN_2)
        );
    }

    function testAllowsDynamicFeeFlag() public {
        registry.registerMarket(POOL_A, TOKEN_1, TOKEN_2, HOOK, CREATOR, 0x800000, 1);
        assertEq(registry.getMarket(POOL_A).poolFee, 0x800000);
    }

    function testOnlyFactoryCanRegisterOrChangeStatus() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsMarketRegistry.OnlyFactory.selector);
        registry.registerMarket(POOL_A, TOKEN_1, TOKEN_2, HOOK, CREATOR, 3_000, 60);

        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsMarketRegistry.OnlyFactory.selector);
        registry.setMarketActive(POOL_A, false);
    }

    function testRejectsUnsortedCurrenciesAndInvalidMarketData() public {
        vm.expectRevert(NullpoolsMarketRegistry.InvalidMarket.selector);
        registry.registerMarket(POOL_A, TOKEN_2, TOKEN_1, HOOK, CREATOR, 3_000, 60);

        vm.expectRevert(NullpoolsMarketRegistry.InvalidMarket.selector);
        registry.registerMarket(POOL_A, TOKEN_1, TOKEN_2, HOOK, CREATOR, 1_000_001, 60);

        vm.expectRevert(NullpoolsMarketRegistry.InvalidMarket.selector);
        registry.registerMarket(POOL_A, TOKEN_1, TOKEN_2, HOOK, CREATOR, 3_000, 0);

        vm.expectRevert(NullpoolsMarketRegistry.InvalidMarket.selector);
        registry.registerMarket(POOL_A, TOKEN_1, TOKEN_2, address(0), CREATOR, 3_000, 60);
    }

    function testRejectsDuplicatePoolAndCanPauseMarket() public {
        _register(POOL_A);

        vm.expectRevert(
            abi.encodeWithSelector(NullpoolsMarketRegistry.MarketAlreadyRegistered.selector, POOL_A)
        );
        _register(POOL_A);

        registry.setMarketActive(POOL_A, false);
        assertFalse(registry.isActiveMarket(POOL_A));

        registry.setMarketActive(POOL_A, true);
        assertTrue(registry.isActiveMarket(POOL_A));
    }

    function testReturnsStablePaginatedPoolIds() public {
        _register(POOL_A);
        _register(POOL_B);

        bytes32[] memory first = registry.getPoolIds(0, 1);
        bytes32[] memory second = registry.getPoolIds(1, 10);
        assertEq(first.length, 1);
        assertEq(first[0], POOL_A);
        assertEq(second.length, 1);
        assertEq(second[0], POOL_B);
        assertEq(registry.marketCount(), 2);
    }

    function testRejectsInvalidPageRequests() public {
        vm.expectRevert(NullpoolsMarketRegistry.InvalidPage.selector);
        registry.getPoolIds(0, 0);

        vm.expectRevert(NullpoolsMarketRegistry.InvalidPage.selector);
        registry.getPoolIds(0, 101);

        vm.expectRevert(NullpoolsMarketRegistry.InvalidPage.selector);
        registry.getPoolIds(1, 1);
    }

    function _register(bytes32 poolId) private {
        registry.registerMarket(poolId, TOKEN_1, TOKEN_2, HOOK, CREATOR, 3_000, 60);
    }
}
