// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {ERC1967Proxy} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {NullpoolsCrossChainVault, ILayerZeroEndpointV2Minimal} from "../src/NullpoolsCrossChainVault.sol";
import {NullpoolsFactory, IUniswapV4StateView} from "../src/NullpoolsFactory.sol";
import {NullpoolsFeeDistributor} from "../src/NullpoolsFeeDistributor.sol";
import {NullpoolsHook} from "../src/NullpoolsHook.sol";
import {NullpoolsHookDeployer} from "../src/NullpoolsHookDeployer.sol";
import {NullpoolsMarketRegistry} from "../src/NullpoolsMarketRegistry.sol";
import {NullpoolsRouter} from "../src/NullpoolsRouter.sol";
import {NullpoolsExternalRouteExecutor} from "../src/NullpoolsExternalRouteExecutor.sol";
import {RobinhoodChainConfig} from "../src/RobinhoodChainConfig.sol";

/// @notice Deploys the Robinhood EVM protocol stack. It does not configure peers,
///         DVNs, assets, or external aggregators, so cross-chain deposits stay unavailable.
/// @dev Use ROBINHOOD_ALCHEMY_URL and explicitly set both deployment authorization flags.
///      Live deployment remains disabled until the complete settlement lifecycle is verified.
contract DeployRobinhoodMainnet is Script {
    error UnsupportedChain(uint256 actualChainId);
    error MissingConfiguration(bytes32 name);
    error MissingExternalCode(address target);
    error ExternalCodeHashMismatch(address target, bytes32 expected, bytes32 actual);
    error HookAddressMismatch(address predicted, address deployed);

    event RobinhoodEvmStackDeployed(
        address indexed admin,
        address registry,
        address feeDistributor,
        address router,
        address externalRouteExecutor,
        address crossChainVault,
        address hookDeployer,
        address hook,
        address factory
    );

    function run() external {
        if (block.chainid != RobinhoodChainConfig.CHAIN_ID) {
            revert UnsupportedChain(block.chainid);
        }
        if (!vm.envOr("NULLPOOLS_ENABLE_MAINNET_DEPLOYMENT", false)) {
            revert MissingConfiguration("MAINNET_DEPLOY_AUTH");
        }
        if (!vm.envOr("NULLPOOLS_MAINNET_LIFECYCLE_VERIFIED", false)) {
            revert MissingConfiguration("LIFECYCLE_VERIFIED");
        }

        address admin = vm.envAddress("NULLPOOLS_ADMIN");
        address treasury = vm.envOr("NULLPOOLS_TREASURY", address(0));
        address kyberRouter = vm.envAddress("NULLPOOLS_KYBER_ROUTER");
        address kyberSpender = vm.envAddress("NULLPOOLS_KYBER_SPENDER");
        address matchaRouter = vm.envAddress("NULLPOOLS_MATCHA_ROUTER");
        address matchaSpender = vm.envAddress("NULLPOOLS_MATCHA_SPENDER");
        if (admin == address(0)) revert MissingConfiguration("NULLPOOLS_ADMIN");
        if (treasury == address(0)) revert MissingConfiguration("NULLPOOLS_TREASURY");
        if (kyberRouter.code.length == 0 || kyberSpender.code.length == 0) {
            revert MissingExternalCode(kyberRouter);
        }
        if (matchaRouter.code.length == 0 || matchaSpender.code.length == 0) {
            revert MissingExternalCode(matchaRouter);
        }

        _verifyPublishedDependencies();

        vm.startBroadcast(admin);

        NullpoolsMarketRegistry registry = _deployRegistry(admin);
        NullpoolsFeeDistributor feeDistributor = _deployFeeDistributor(admin, treasury);
        NullpoolsRouter router = _deployRouter(admin, registry);
        NullpoolsExternalRouteExecutor externalRouteExecutor =
            new NullpoolsExternalRouteExecutor(address(router));
        router.configureExternalRouteExecutor(externalRouteExecutor);
        router.configureExternalRoute(router.KYBER_ROUTE_ID(), kyberRouter, kyberSpender);
        router.configureExternalRoute(router.MATCHA_ROUTE_ID(), matchaRouter, matchaSpender);
        NullpoolsCrossChainVault vault = _deployCrossChainVault(admin);

        vault.setRouter(address(router));
        router.configureCrossChainVault(vault);

        NullpoolsHookDeployer hookDeployer = _deployHookDeployer(admin);
        (bytes32 salt, address predictedHook) = hookDeployer.findSalt(
            admin,
            IPoolManager(RobinhoodChainConfig.POOL_MANAGER),
            registry,
            feeDistributor,
            RobinhoodChainConfig.QUOTER,
            admin
        );
        NullpoolsHook hook = hookDeployer.deployHook(
            salt,
            admin,
            IPoolManager(RobinhoodChainConfig.POOL_MANAGER),
            registry,
            feeDistributor,
            RobinhoodChainConfig.QUOTER,
            admin
        );
        if (address(hook) != predictedHook) {
            revert HookAddressMismatch(predictedHook, address(hook));
        }

        NullpoolsFactory factory = _deployFactory(admin, registry, hook, treasury);
        registry.configureFactory(address(factory));
        feeDistributor.configureHook(address(hook));
        feeDistributor.configureRouter(address(router));
        router.configureHook(hook);
        hook.configureProtocol(address(factory), address(router));

        if (vm.envOr("NULLPOOLS_WRITE_DEPLOYMENT_ARTIFACT", false)) {
            vm.createDir("deployments", true);
            string memory manifest = vm.serializeString("nullpools-deploy", "network", "robinhood-mainnet");
            manifest = vm.serializeUint("nullpools-deploy", "chainId", block.chainid);
            manifest = vm.serializeAddress("nullpools-deploy", "admin", admin);
            manifest = vm.serializeAddress("nullpools-deploy", "treasury", treasury);
            manifest = vm.serializeAddress("nullpools-deploy", "registry", address(registry));
            manifest = vm.serializeAddress("nullpools-deploy", "feeDistributor", address(feeDistributor));
            manifest = vm.serializeAddress("nullpools-deploy", "router", address(router));
            manifest = vm.serializeAddress("nullpools-deploy", "externalRouteExecutor", address(externalRouteExecutor));
            manifest = vm.serializeAddress("nullpools-deploy", "crossChainVault", address(vault));
            manifest = vm.serializeAddress("nullpools-deploy", "hookDeployer", address(hookDeployer));
            manifest = vm.serializeAddress("nullpools-deploy", "hook", address(hook));
            manifest = vm.serializeAddress("nullpools-deploy", "factory", address(factory));
            vm.writeJson(manifest, "deployments/robinhood-4663.candidate.json");
        }

        vm.stopBroadcast();

        emit RobinhoodEvmStackDeployed(
            admin,
            address(registry),
            address(feeDistributor),
            address(router),
            address(externalRouteExecutor),
            address(vault),
            address(hookDeployer),
            address(hook),
            address(factory)
        );
    }

    function _verifyPublishedDependencies() private view {
        _requireCodeHash(
            RobinhoodChainConfig.POOL_MANAGER,
            RobinhoodChainConfig.POOL_MANAGER_CODE_HASH
        );
        _requireCodeHash(RobinhoodChainConfig.QUOTER, RobinhoodChainConfig.QUOTER_CODE_HASH);
        _requireCodeHash(RobinhoodChainConfig.STATE_VIEW, RobinhoodChainConfig.STATE_VIEW_CODE_HASH);
        if (RobinhoodChainConfig.LAYERZERO_ENDPOINT.code.length == 0) {
            revert MissingExternalCode(RobinhoodChainConfig.LAYERZERO_ENDPOINT);
        }
    }

    function _requireCodeHash(address target, bytes32 expected) private view {
        bytes32 actual = keccak256(target.code);
        if (target.code.length == 0) revert MissingExternalCode(target);
        if (actual != expected) revert ExternalCodeHashMismatch(target, expected, actual);
    }

    function _deployRegistry(address admin) private returns (NullpoolsMarketRegistry) {
        NullpoolsMarketRegistry implementation = new NullpoolsMarketRegistry();
        return NullpoolsMarketRegistry(
            _proxy(
                address(implementation),
                abi.encodeCall(NullpoolsMarketRegistry.initialize, (admin, admin))
            )
        );
    }

    function _deployFeeDistributor(address admin, address treasury)
        private
        returns (NullpoolsFeeDistributor)
    {
        NullpoolsFeeDistributor implementation = new NullpoolsFeeDistributor();
        return NullpoolsFeeDistributor(
            payable(
                _proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsFeeDistributor.initialize,
                        (admin, admin, RobinhoodChainConfig.POOL_MANAGER, treasury)
                    )
                )
            )
        );
    }

    function _deployRouter(address admin, NullpoolsMarketRegistry registry)
        private
        returns (NullpoolsRouter)
    {
        NullpoolsRouter implementation = new NullpoolsRouter();
        return NullpoolsRouter(
            payable(
                _proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsRouter.initialize,
                        (
                            admin,
                            admin,
                            IPoolManager(RobinhoodChainConfig.POOL_MANAGER),
                            registry
                        )
                    )
                )
            )
        );
    }

    function _deployCrossChainVault(address admin) private returns (NullpoolsCrossChainVault) {
        NullpoolsCrossChainVault implementation = new NullpoolsCrossChainVault();
        return NullpoolsCrossChainVault(
            payable(
                _proxy(
                    address(implementation),
                    abi.encodeCall(
                        NullpoolsCrossChainVault.initialize,
                        (
                            admin,
                            ILayerZeroEndpointV2Minimal(RobinhoodChainConfig.LAYERZERO_ENDPOINT),
                            admin,
                            RobinhoodChainConfig.LAYERZERO_ROBINHOOD_EID,
                            RobinhoodChainConfig.LAYERZERO_STARKNET_EID
                        )
                    )
                )
            )
        );
    }

    function _deployHookDeployer(address admin) private returns (NullpoolsHookDeployer) {
        NullpoolsHookDeployer implementation = new NullpoolsHookDeployer();
        return NullpoolsHookDeployer(
            _proxy(
                address(implementation),
                abi.encodeCall(NullpoolsHookDeployer.initialize, (admin))
            )
        );
    }

    function _deployFactory(
        address admin,
        NullpoolsMarketRegistry registry,
        NullpoolsHook hook,
        address treasury
    ) private returns (NullpoolsFactory) {
        NullpoolsFactory implementation = new NullpoolsFactory();
        return NullpoolsFactory(
            _proxy(
                address(implementation),
                abi.encodeCall(
                    NullpoolsFactory.initialize,
                    (
                        admin,
                        IPoolManager(RobinhoodChainConfig.POOL_MANAGER),
                        registry,
                        hook,
                        IUniswapV4StateView(RobinhoodChainConfig.STATE_VIEW),
                        payable(treasury)
                    )
                )
            )
        );
    }

    function _proxy(address implementation, bytes memory initData) private returns (address) {
        return address(new ERC1967Proxy(implementation, initData));
    }
}
