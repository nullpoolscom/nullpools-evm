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
import {NullpoolsHook} from "./NullpoolsHook.sol";
import {NullpoolsFeeDistributor} from "./NullpoolsFeeDistributor.sol";
import {NullpoolsMarketRegistry} from "./NullpoolsMarketRegistry.sol";
import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";
import {ERC1967Proxy} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @notice Finds and deploys the hook at an address with its required Uniswap v4 permission bits.
/// @dev Salt search is intended to run as a local read-only call; deployment itself is a normal CREATE2 call.
contract NullpoolsHookDeployer is NullpoolsUpgradeable {
    uint160 private constant HOOK_MASK = (1 << 14) - 1;
    uint160 private constant REQUIRED_FLAGS = 0x20cc;
    uint256 private constant MAX_SALT_ATTEMPTS = 1_000_000;
    NullpoolsHook public hookImplementation;

    error SaltNotFound();
    error OnlyDeploymentAdmin();
    error InvalidHookAddress(address predicted);
    error HookDeploymentFailed();

    function initialize(address initialUpgradeAdmin) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        hookImplementation = new NullpoolsHook();
    }

    function findSalt(
        address hookUpgradeAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry registry,
        NullpoolsFeeDistributor feeDistributor,
        address quoter,
        address deploymentAdmin
    ) external view returns (bytes32 salt, address predicted) {
        bytes memory initCode =
            _initCode(hookUpgradeAdmin, poolManager, registry, feeDistributor, quoter, deploymentAdmin);
        bytes32 initCodeHash = keccak256(initCode);

        for (uint256 i; i < MAX_SALT_ATTEMPTS; ++i) {
            salt = bytes32(i);
            predicted = _create2Address(salt, initCodeHash);
            if ((uint160(predicted) & HOOK_MASK) == REQUIRED_FLAGS) return (salt, predicted);
        }
        revert SaltNotFound();
    }

    function deployHook(
        bytes32 salt,
        address hookUpgradeAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry registry,
        NullpoolsFeeDistributor feeDistributor,
        address quoter,
        address deploymentAdmin
    ) external whenNotEmergencyPaused returns (NullpoolsHook hook) {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        bytes memory initCode =
            _initCode(hookUpgradeAdmin, poolManager, registry, feeDistributor, quoter, deploymentAdmin);
        address predicted = _create2Address(salt, keccak256(initCode));
        if ((uint160(predicted) & HOOK_MASK) != REQUIRED_FLAGS) revert InvalidHookAddress(predicted);

        address deployed = address(
            new ERC1967Proxy{salt: salt}(
                address(hookImplementation),
                _initializeData(hookUpgradeAdmin, poolManager, registry, feeDistributor, quoter, deploymentAdmin)
            )
        );
        if (deployed != predicted) revert HookDeploymentFailed();
        hook = NullpoolsHook(deployed);
    }

    function _initCode(
        address hookUpgradeAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry registry,
        NullpoolsFeeDistributor feeDistributor,
        address quoter,
        address deploymentAdmin
    ) private view returns (bytes memory) {
        return abi.encodePacked(
            type(ERC1967Proxy).creationCode,
            abi.encode(
                address(hookImplementation),
                _initializeData(hookUpgradeAdmin, poolManager, registry, feeDistributor, quoter, deploymentAdmin)
            )
        );
    }

    function _initializeData(
        address hookUpgradeAdmin,
        IPoolManager poolManager,
        NullpoolsMarketRegistry registry,
        NullpoolsFeeDistributor feeDistributor,
        address quoter,
        address deploymentAdmin
    ) private pure returns (bytes memory) {
        return abi.encodeCall(
            NullpoolsHook.initialize,
            (hookUpgradeAdmin, poolManager, registry, feeDistributor, quoter, deploymentAdmin)
        );
    }

    function _create2Address(bytes32 salt, bytes32 initCodeHash) private view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))));
    }
}
