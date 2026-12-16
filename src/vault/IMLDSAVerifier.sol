// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Minimal ML-DSA verifier interface used by the ownerless vault.
/// @dev Real verifiers (for example an ML-DSA-44 implementation) rarely match this exact
/// ABI, so deploy a thin stateless adapter that does. The vault stores the adapter address
/// as an immutable, so the adapter and the verifier behind it cannot be swapped later.
interface IMLDSAVerifier {
    /// @param publicKey ML-DSA public key bytes (ML-DSA-44: 1312 bytes).
    /// @param message 32-byte digest that was signed.
    /// @param signature ML-DSA signature bytes (ML-DSA-44: about 2420 bytes).
    /// @return valid True only when the signature verifies for the key and digest.
    function verify(bytes calldata publicKey, bytes32 message, bytes calldata signature)
        external
        view
        returns (bool valid);
}
