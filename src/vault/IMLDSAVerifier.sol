// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Interface of the FIPS 204 ML-DSA-44 verifier from fireblocks-labs/evm-ml-dsa-verifier
/// (MIT, unaudited research code at the time of writing).
/// @dev Semantics: pure ML-DSA-44 with an EMPTY context string, signature is the standard
/// 2420-byte encoding, and `pkBlob` is the address of a data contract whose code is exactly the
/// output of that project's prepare/prepare.py for a 1312-byte public key (20,545 bytes).
interface IMLDSAVerifier {
    function verify(address pkBlob, bytes calldata message, bytes calldata signature)
        external
        view
        returns (bool accepted);
}
