// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {NullpoolsFactory} from "../src/NullpoolsFactory.sol";

abstract contract PriceAttestationTestBase is Test {
    function _createPoolAtPrice(
        NullpoolsFactory factory,
        Currency currencyA,
        Currency currencyB,
        uint24 fee,
        int24 tickSpacing,
        uint160 sqrtPriceX96
    ) internal returns (bytes32 poolId) {
        poolId = factory.createPool{value: factory.CREATION_FEE()}(
            currencyA, currencyB, fee, tickSpacing, sqrtPriceX96
        );
    }
}
