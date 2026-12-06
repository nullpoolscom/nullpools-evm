// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChainConfig} from "../src/RobinhoodChainConfig.sol";

/// @notice Read-only checks against Uniswap v4's published Robinhood Chain deployments.
/// @dev Run with `forge test --match-path test/RobinhoodMainnetFork.t.sol --fork-url robinhood`.
///      These assertions do not deploy contracts or broadcast transactions.
contract RobinhoodMainnetForkTest is Test {
    address private constant POOL_MANAGER = RobinhoodChainConfig.POOL_MANAGER;
    address private constant POSITION_MANAGER = RobinhoodChainConfig.POSITION_MANAGER;
    address private constant QUOTER = RobinhoodChainConfig.QUOTER;
    address private constant STATE_VIEW = RobinhoodChainConfig.STATE_VIEW;
    address private constant UNIVERSAL_ROUTER_PROXY = RobinhoodChainConfig.UNIVERSAL_ROUTER_PROXY;

    struct PoolKeyForQuote {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct QuoteParams {
        PoolKeyForQuote poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function setUp() public {
        vm.createSelectFork("robinhood");
    }

    function testRobinhoodMainnetChainId() public view {
        assertEq(block.chainid, RobinhoodChainConfig.CHAIN_ID);
    }

    function testPublishedPoolManagerCodeAndInterface() public view {
        assertEq(keccak256(POOL_MANAGER.code), RobinhoodChainConfig.POOL_MANAGER_CODE_HASH);
        (bool success, bytes memory result) =
            POOL_MANAGER.staticcall(abi.encodeWithSignature("extsload(bytes32)", bytes32(0)));
        assertTrue(success, "PoolManager extsload interface did not respond");
        assertEq(result.length, 32);
    }

    function testPublishedPositionManagerCodeAndInterface() public view {
        assertEq(keccak256(POSITION_MANAGER.code), RobinhoodChainConfig.POSITION_MANAGER_CODE_HASH);
        (bool success, bytes memory result) = POSITION_MANAGER.staticcall(abi.encodeWithSignature("nextTokenId()"));
        assertTrue(success, "PositionManager nextTokenId interface did not respond");
        assertEq(result.length, 32);
    }

    function testPublishedQuoterCodeAndInterface() public {
        assertEq(keccak256(QUOTER.code), RobinhoodChainConfig.QUOTER_CODE_HASH);

        bytes4 selector =
            bytes4(keccak256("quoteExactInputSingle(((address,address,uint24,int24,address),bool,uint128,bytes))"));
        QuoteParams memory params = QuoteParams({
            poolKey: PoolKeyForQuote({
                currency0: address(1),
                currency1: address(2),
                fee: 0,
                tickSpacing: 1,
                hooks: address(0)
            }),
            zeroForOne: true,
            exactAmount: 1,
            hookData: bytes("")
        });
        (bool success, bytes memory result) = QUOTER.call(abi.encodeWithSelector(selector, params));
        assertFalse(success, "quote for an uninitialized pool should not succeed");
        assertGe(result.length, 4, "expected a Quoter/PoolManager error, not an empty fallback");
    }

    function testPublishedStateViewCodeAndInterface() public view {
        assertEq(keccak256(STATE_VIEW.code), RobinhoodChainConfig.STATE_VIEW_CODE_HASH);
        (bool success, bytes memory result) =
            STATE_VIEW.staticcall(abi.encodeWithSignature("getSlot0(bytes32)", bytes32(0)));
        assertTrue(success, "StateView getSlot0 interface did not respond");
        assertEq(result.length, 128, "StateView getSlot0 must return four ABI words");
        (success, result) = STATE_VIEW.staticcall(abi.encodeWithSignature("getLiquidity(bytes32)", bytes32(0)));
        assertTrue(success, "StateView getLiquidity interface did not respond");
        assertEq(result.length, 32, "StateView getLiquidity must return one ABI word");
    }

    function testPublishedUniversalRouterProxyAndImplementationCode() public view {
        assertEq(
            keccak256(UNIVERSAL_ROUTER_PROXY.code),
            RobinhoodChainConfig.UNIVERSAL_ROUTER_PROXY_CODE_HASH
        );
        address implementation =
            address(uint160(uint256(vm.load(UNIVERSAL_ROUTER_PROXY, RobinhoodChainConfig.EIP1967_IMPLEMENTATION_SLOT))));
        assertTrue(implementation.code.length > 0, "Universal Router proxy implementation has no bytecode");
        assertEq(
            keccak256(implementation.code),
            RobinhoodChainConfig.UNIVERSAL_ROUTER_IMPLEMENTATION_CODE_HASH
        );
    }
}
