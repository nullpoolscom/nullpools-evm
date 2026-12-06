// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC1967Proxy} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {NullpoolsFactory, IUniswapV4StateView} from "../src/NullpoolsFactory.sol";
import {NullpoolsMarketRegistry} from "../src/NullpoolsMarketRegistry.sol";
import {NullpoolsHook} from "../src/NullpoolsHook.sol";
import {NullpoolsHookDeployer} from "../src/NullpoolsHookDeployer.sol";
import {NullpoolsFeeDistributor} from "../src/NullpoolsFeeDistributor.sol";
import {NullpoolsRouter} from "../src/NullpoolsRouter.sol";
import {NullpoolsExternalRouteExecutor} from "../src/NullpoolsExternalRouteExecutor.sol";
import {NullpoolsCrossChainVault, ILayerZeroEndpointV2Minimal} from "../src/NullpoolsCrossChainVault.sol";

library UpgradeableTestDeploy {
    function registry(address upgradeAdmin, address deploymentAdmin)
        internal
        returns (NullpoolsMarketRegistry instance)
    {
        NullpoolsMarketRegistry implementation = new NullpoolsMarketRegistry();
        instance = NullpoolsMarketRegistry(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(NullpoolsMarketRegistry.initialize, (upgradeAdmin, deploymentAdmin))
                )
            )
        );
    }

    function feeDistributor(
        address upgradeAdmin,
        address deploymentAdmin,
        address poolManager,
        address treasury
    ) internal returns (NullpoolsFeeDistributor instance) {
        NullpoolsFeeDistributor implementation = new NullpoolsFeeDistributor();
        instance = NullpoolsFeeDistributor(
            payable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsFeeDistributor.initialize,
                        (upgradeAdmin, deploymentAdmin, poolManager, treasury)
                    )
                )
            )
            )
        );
    }

    function router(
        address upgradeAdmin,
        address deploymentAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry marketRegistry
    ) internal returns (NullpoolsRouter instance) {
        NullpoolsRouter implementation = new NullpoolsRouter();
        instance = NullpoolsRouter(
            payable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsRouter.initialize,
                        (upgradeAdmin, deploymentAdmin, poolManager, marketRegistry)
                    )
                )
            )
            )
        );
        NullpoolsExternalRouteExecutor externalRouteExecutor =
            new NullpoolsExternalRouteExecutor(address(instance));
        instance.configureExternalRouteExecutor(externalRouteExecutor);
    }

    function crossChainVault(
        address upgradeAdmin,
        ILayerZeroEndpointV2Minimal endpoint,
        address owner,
        uint32 sourceEid,
        uint32 destinationEid
    ) internal returns (NullpoolsCrossChainVault instance) {
        NullpoolsCrossChainVault implementation = new NullpoolsCrossChainVault();
        instance = NullpoolsCrossChainVault(
            payable(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsCrossChainVault.initialize,
                        (upgradeAdmin, endpoint, owner, sourceEid, destinationEid)
                    )
                )
            )
            )
        );
    }

    function hookDeployer(address upgradeAdmin)
        internal
        returns (NullpoolsHookDeployer instance)
    {
        NullpoolsHookDeployer implementation = new NullpoolsHookDeployer();
        instance = NullpoolsHookDeployer(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(NullpoolsHookDeployer.initialize, (upgradeAdmin))
                )
            )
        );
    }

    function factory(
        address upgradeAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry marketRegistry,
        NullpoolsHook hook,
        IUniswapV4StateView stateView,
        address payable treasury
    ) internal returns (NullpoolsFactory instance) {
        NullpoolsFactory implementation = new NullpoolsFactory();
        instance = NullpoolsFactory(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsFactory.initialize,
                        (upgradeAdmin, poolManager, marketRegistry, hook, stateView, treasury)
                    )
                )
            )
        );
    }
}
