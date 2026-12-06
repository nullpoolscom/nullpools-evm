// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {ILayerZeroEndpointV2Minimal} from "../src/NullpoolsCrossChainVault.sol";
import {RobinhoodChainConfig} from "../src/RobinhoodChainConfig.sol";

interface ILayerZeroEndpointConfig {
    struct SetConfigParam {
        uint32 eid;
        uint32 configType;
        bytes config;
    }

    struct ExecutorConfig {
        uint32 maxMessageSize;
        address executor;
    }

    struct UlnConfig {
        uint64 confirmations;
        uint8 requiredDVNCount;
        uint8 optionalDVNCount;
        uint8 optionalDVNThreshold;
        address[] requiredDVNs;
        address[] optionalDVNs;
    }

    function getSendLibrary(address sender, uint32 dstEid) external view returns (address);

    function getReceiveLibrary(address receiver, uint32 srcEid)
        external
        view
        returns (address lib, bool isDefault);

    function setConfig(address oapp, address lib, SetConfigParam[] calldata params) external;
}

interface INullpoolsLayerZeroConfig {
    function owner() external view returns (address);
    function starknetPeer() external view returns (bytes32);
    function setEndpointDelegate(address delegate) external;
    function setStarknetPeer(bytes32 peer) external;
}

/// @notice Configures the Robinhood side of the Nullpools LayerZero pathway.
/// @dev This does not deploy DVN/Executor contracts or configure Starknet. It fails closed unless
///      the explicit apply switch is set and all deployed addresses are supplied.
contract ConfigureRobinhoodLayerZero is Script {
    uint32 private constant EXECUTOR_CONFIG_TYPE = 1;
    uint32 private constant ULN_CONFIG_TYPE = 2;

    error UnsupportedChain(uint256 actualChainId);
    error LiveConfigurationDisabled();
    error LifecycleNotVerified();
    error MissingContract(address target);
    error MissingConfiguration(bytes32 key);
    error InvalidConfiguration();
    error OwnerMismatch(address expected, address actual);

    event RobinhoodLayerZeroConfigured(
        address indexed oapp,
        address indexed endpoint,
        address sendLibrary,
        address receiveLibrary,
        address dvn,
        address executor,
        bytes32 starknetPeer
    );

    function run() external {
        if (block.chainid != RobinhoodChainConfig.CHAIN_ID) {
            revert UnsupportedChain(block.chainid);
        }
        if (!vm.envOr("NULLPOOLS_LZ_APPLY", false)) revert LiveConfigurationDisabled();
        if (!vm.envOr("NULLPOOLS_MAINNET_LIFECYCLE_VERIFIED", false)) {
            revert LifecycleNotVerified();
        }

        address admin = vm.envAddress("NULLPOOLS_ADMIN");
        address oappAddress = vm.envAddress("NULLPOOLS_VAULT");
        address dvn = vm.envAddress("NULLPOOLS_EVM_DVN");
        address executor = vm.envAddress("NULLPOOLS_EVM_EXECUTOR");
        bytes32 starknetPeer = vm.envBytes32("NULLPOOLS_STARKNET_OAPP_PEER");
        uint64 robinhoodConfirmations = uint64(vm.envUint("NULLPOOLS_RH_CONFIRMATIONS"));
        uint64 starknetConfirmations = uint64(vm.envUint("NULLPOOLS_STARKNET_CONFIRMATIONS"));
        uint32 maxMessageSize = uint32(vm.envUint("NULLPOOLS_LZ_MAX_MESSAGE_SIZE"));
        bool openPeer = vm.envOr("NULLPOOLS_LZ_OPEN_PEER", false);

        address endpointAddress = RobinhoodChainConfig.LAYERZERO_ENDPOINT;
        _requireCode(endpointAddress);
        _requireCode(oappAddress);
        _requireCode(dvn);
        _requireCode(executor);
        if (
            admin == address(0) || starknetPeer == bytes32(0)
                || uint256(starknetPeer) >> 251 != 0 || robinhoodConfirmations == 0
                || starknetConfirmations == 0 || maxMessageSize == 0
        ) revert InvalidConfiguration();

        INullpoolsLayerZeroConfig oapp = INullpoolsLayerZeroConfig(oappAddress);
        address currentOwner = oapp.owner();
        if (currentOwner != admin) revert OwnerMismatch(admin, currentOwner);
        bytes32 currentPeer = oapp.starknetPeer();
        if ((!openPeer && currentPeer != bytes32(0)) || (currentPeer != bytes32(0) && currentPeer != starknetPeer)) {
            revert InvalidConfiguration();
        }

        ILayerZeroEndpointConfig endpoint = ILayerZeroEndpointConfig(endpointAddress);
        address sendLibrary = endpoint.getSendLibrary(
            oappAddress, RobinhoodChainConfig.LAYERZERO_STARKNET_EID
        );
        (address receiveLibrary,) = endpoint.getReceiveLibrary(
            oappAddress, RobinhoodChainConfig.LAYERZERO_STARKNET_EID
        );
        _requireCode(sendLibrary);
        _requireCode(receiveLibrary);

        vm.startBroadcast(admin);

        // The delegate is set by the OApp itself, so the Endpoint records it for this vault.
        oapp.setEndpointDelegate(admin);

        address[] memory requiredDvns = new address[](1);
        requiredDvns[0] = dvn;
        address[] memory optionalDvns = new address[](0);

        ILayerZeroEndpointConfig.SetConfigParam[] memory sendConfig =
            new ILayerZeroEndpointConfig.SetConfigParam[](2);
        sendConfig[0] = ILayerZeroEndpointConfig.SetConfigParam({
            eid: RobinhoodChainConfig.LAYERZERO_STARKNET_EID,
            configType: EXECUTOR_CONFIG_TYPE,
            config: abi.encode(
                ILayerZeroEndpointConfig.ExecutorConfig({
                    maxMessageSize: maxMessageSize,
                    executor: executor
                })
            )
        });
        sendConfig[1] = ILayerZeroEndpointConfig.SetConfigParam({
            eid: RobinhoodChainConfig.LAYERZERO_STARKNET_EID,
            configType: ULN_CONFIG_TYPE,
            config: abi.encode(
                ILayerZeroEndpointConfig.UlnConfig({
                    confirmations: robinhoodConfirmations,
                    requiredDVNCount: 1,
                    optionalDVNCount: 0,
                    optionalDVNThreshold: 0,
                    requiredDVNs: requiredDvns,
                    optionalDVNs: optionalDvns
                })
            )
        });
        endpoint.setConfig(oappAddress, sendLibrary, sendConfig);

        ILayerZeroEndpointConfig.SetConfigParam[] memory receiveConfig =
            new ILayerZeroEndpointConfig.SetConfigParam[](1);
        receiveConfig[0] = ILayerZeroEndpointConfig.SetConfigParam({
            eid: RobinhoodChainConfig.LAYERZERO_STARKNET_EID,
            configType: ULN_CONFIG_TYPE,
            config: abi.encode(
                ILayerZeroEndpointConfig.UlnConfig({
                    confirmations: starknetConfirmations,
                    requiredDVNCount: 1,
                    optionalDVNCount: 0,
                    optionalDVNThreshold: 0,
                    requiredDVNs: requiredDvns,
                    optionalDVNs: optionalDvns
                })
            )
        });
        endpoint.setConfig(oappAddress, receiveLibrary, receiveConfig);

        // Open the pathway only after the Robinhood libraries are configured.
        if (openPeer && currentPeer == bytes32(0)) {
            oapp.setStarknetPeer(starknetPeer);
        }
        vm.stopBroadcast();

        emit RobinhoodLayerZeroConfigured(
            oappAddress,
            endpointAddress,
            sendLibrary,
            receiveLibrary,
            dvn,
            executor,
            starknetPeer
        );
    }

    function _requireCode(address target) private view {
        if (target == address(0) || target.code.length == 0) revert MissingContract(target);
    }
}
