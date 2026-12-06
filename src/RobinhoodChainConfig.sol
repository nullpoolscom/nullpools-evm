// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Published Robinhood Chain dependencies verified by the read-only fork suite.
library RobinhoodChainConfig {
    uint256 internal constant CHAIN_ID = 4_663;

    uint32 internal constant LAYERZERO_ROBINHOOD_EID = 30_416;
    uint32 internal constant LAYERZERO_STARKNET_EID = 30_500;

    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    address internal constant QUOTER = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
    address internal constant STATE_VIEW = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address internal constant UNIVERSAL_ROUTER_PROXY = 0x9639443158E8C5efa35Bd45287bf2EFfd3D8dC06;
    address internal constant LAYERZERO_ENDPOINT = 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B;

    bytes32 internal constant POOL_MANAGER_CODE_HASH =
        0xbd3881180b547f5fe817545743cfb4343e96b1bc6640dcd70c106b0066e95626;
    bytes32 internal constant POSITION_MANAGER_CODE_HASH =
        0xc873e135dc9aaec88489cfbad146b4cb49d6a32e0d80326377784b7ba17670b2;
    bytes32 internal constant QUOTER_CODE_HASH =
        0xd707b1da8cb165e5ea35a3b4450d971eb562ec171e23492aa117036b78a868f6;
    bytes32 internal constant STATE_VIEW_CODE_HASH =
        0x7d9c591e0956fd89d98feb4ffcfe8bf1f7a62bd485edd979fa21d104b49878a6;
    bytes32 internal constant UNIVERSAL_ROUTER_PROXY_CODE_HASH =
        0x09d3b199609b46e8921e47c5d0d98ae083e70d2d3b63a6099dc7e947b2f58b20;
    bytes32 internal constant UNIVERSAL_ROUTER_IMPLEMENTATION_CODE_HASH =
        0xbeab06ab5e9c62ebde72d025ee6dad81f3ce57348ab73cff399ef545398ad255;
    bytes32 internal constant EIP1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
}
