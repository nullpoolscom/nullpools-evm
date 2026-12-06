// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {NullpoolsCrossChainVault} from "../src/NullpoolsCrossChainVault.sol";
import {NullpoolsExternalRouteExecutor} from "../src/NullpoolsExternalRouteExecutor.sol";
import {NullpoolsFactory} from "../src/NullpoolsFactory.sol";
import {NullpoolsFeeDistributor} from "../src/NullpoolsFeeDistributor.sol";
import {NullpoolsHook} from "../src/NullpoolsHook.sol";
import {NullpoolsMarketRegistry} from "../src/NullpoolsMarketRegistry.sol";
import {NullpoolsRouter} from "../src/NullpoolsRouter.sol";
import {RobinhoodChainConfig} from "../src/RobinhoodChainConfig.sol";

/// @notice Read-only post-deployment check for the Robinhood Mainnet stack.
/// @dev Run without --broadcast. Missing or inconsistent addresses revert rather than being guessed.
contract VerifyRobinhoodMainnet is Script {
    error WrongChain(uint256 actual);
    error MissingCode(address target);
    error InvalidConfiguration(bytes32 setting);

    function run() external {
        if (block.chainid != RobinhoodChainConfig.CHAIN_ID) revert WrongChain(block.chainid);

        NullpoolsCrossChainVault vault =
            NullpoolsCrossChainVault(payable(vm.envAddress("NULLPOOLS_VAULT")));
        NullpoolsRouter router = NullpoolsRouter(payable(vm.envAddress("NULLPOOLS_ROUTER")));
        NullpoolsFactory factory = NullpoolsFactory(vm.envAddress("NULLPOOLS_FACTORY"));
        NullpoolsHook hook = NullpoolsHook(vm.envAddress("NULLPOOLS_HOOK"));
        NullpoolsMarketRegistry registry =
            NullpoolsMarketRegistry(vm.envAddress("NULLPOOLS_MARKET_REGISTRY"));
        NullpoolsFeeDistributor fees =
            NullpoolsFeeDistributor(payable(vm.envAddress("NULLPOOLS_FEE_DISTRIBUTOR")));
        address admin = vm.envAddress("NULLPOOLS_ADMIN");
        address treasury = vm.envAddress("NULLPOOLS_TREASURY");
        address starknetOapp = vm.envAddress("NULLPOOLS_STARKNET_OAPP_EVM_PEER");

        _requireCode(address(vault));
        _requireCode(address(router));
        _requireCode(address(factory));
        _requireCode(address(hook));
        _requireCode(address(registry));
        _requireCode(address(fees));
        _requireCode(address(vault.endpoint()));

        if (
            vault.sourceEid() != RobinhoodChainConfig.LAYERZERO_ROBINHOOD_EID
                || vault.destinationEid() != RobinhoodChainConfig.LAYERZERO_STARKNET_EID
                || vault.starknetPeer() != bytes32(uint256(uint160(starknetOapp)))
                || address(vault.router()) != address(router)
        ) revert InvalidConfiguration("vault");

        if (
            address(router.crossChainVault()) != address(vault)
                || address(router.marketRegistry()) != address(registry)
                || address(router.poolManager()) != RobinhoodChainConfig.POOL_MANAGER
                || address(router.hook()) != address(hook)
                || router.deploymentAdmin() != admin
        ) revert InvalidConfiguration("router");

        NullpoolsExternalRouteExecutor externalExecutor = router.externalRouteExecutor();
        _requireCode(address(externalExecutor));
        if (externalExecutor.nullpoolsRouter() != address(router)) {
            revert InvalidConfiguration("external executor");
        }

        if (
            address(factory.marketRegistry()) != address(registry)
                || address(factory.poolManager()) != RobinhoodChainConfig.POOL_MANAGER
                || address(registry.factory()) != address(factory)
                || address(hook.factory()) != address(factory)
                || address(hook.router()) != address(router)
                || address(hook.marketRegistry()) != address(registry)
        ) revert InvalidConfiguration("factory/hook/registry");

        if (
            fees.hook() != address(hook) || fees.router() != address(router)
                || fees.treasury() != treasury
        ) revert InvalidConfiguration("fee distributor");

        _verifyRoute(
            router,
            router.KYBER_ROUTE_ID(),
            vm.envAddress("NULLPOOLS_KYBER_ROUTER"),
            vm.envAddress("NULLPOOLS_KYBER_SPENDER")
        );
        _verifyRoute(
            router,
            router.MATCHA_ROUTE_ID(),
            vm.envAddress("NULLPOOLS_MATCHA_ROUTER"),
            vm.envAddress("NULLPOOLS_MATCHA_SPENDER")
        );

        emit MainnetStackVerified(
            block.chainid,
            address(vault),
            address(router),
            address(externalExecutor),
            address(factory),
            address(hook),
            address(registry),
            address(fees)
        );
    }

    event MainnetStackVerified(
        uint256 indexed chainId,
        address vault,
        address router,
        address externalRouteExecutor,
        address factory,
        address hook,
        address marketRegistry,
        address feeDistributor
    );

    function _verifyRoute(
        NullpoolsRouter router,
        bytes32 routeId,
        address expectedRouter,
        address expectedSpender
    ) private view {
        (address routeRouter, address routeSpender, bool configured) = router.externalRoutes(routeId);
        if (
            !configured || routeRouter.code.length == 0 || routeSpender.code.length == 0
                || routeRouter != expectedRouter || routeSpender != expectedSpender
        ) {
            revert InvalidConfiguration(routeId);
        }
    }

    function _requireCode(address target) private view {
        if (target == address(0) || target.code.length == 0) revert MissingCode(target);
    }
}
