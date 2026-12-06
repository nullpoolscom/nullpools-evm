// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IRouteExecutorToken {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice Isolated executor for allowlisted third-party swap routers.
/// @dev Only the configured NullpoolsRouter can invoke it. Route allowlisting stays in that router.
contract NullpoolsExternalRouteExecutor {
    address public immutable nullpoolsRouter;

    error OnlyNullpoolsRouter();
    error InvalidRouteCall();
    error RouteCallFailed(address target);
    error InvalidAssetBalance(address asset);
    error TransferFailed(address asset);
    error NativeTransferFailed(address recipient, uint256 amount);

    constructor(address router_) {
        if (router_ == address(0)) revert InvalidRouteCall();
        nullpoolsRouter = router_;
    }

    receive() external payable {}

    function executeRoute(
        address routeRouter,
        address routeSpender,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        bytes calldata routeCall
    ) external payable returns (uint256 grossAmountOut, uint256 routeAmountUsed, uint256 routeRefund) {
        if (msg.sender != nullpoolsRouter) revert OnlyNullpoolsRouter();
        if (
            routeRouter.code.length == 0 || routeSpender.code.length == 0 || amountIn == 0
                || inputToken == outputToken
                || (inputToken == address(0) ? msg.value != amountIn : msg.value != 0)
        ) revert InvalidRouteCall();

        uint256 inputBalanceBefore =
            inputToken == address(0) ? address(this).balance - msg.value : _balance(inputToken);
        uint256 outputBalanceBefore =
            outputToken == address(0) ? address(this).balance - msg.value : _balance(outputToken);

        if (inputToken != address(0)) {
            _safeTransferFrom(inputToken, nullpoolsRouter, address(this), amountIn);
            if (_balance(inputToken) != inputBalanceBefore + amountIn) {
                revert InvalidAssetBalance(inputToken);
            }
            _safeApprove(inputToken, routeSpender, 0);
            _safeApprove(inputToken, routeSpender, amountIn);
        }

        (bool success,) = routeRouter.call{value: msg.value}(routeCall);
        if (!success) revert RouteCallFailed(routeRouter);
        if (inputToken != address(0)) _safeApprove(inputToken, routeSpender, 0);

        uint256 outputBalanceAfter = _balance(outputToken);
        if (outputBalanceAfter < outputBalanceBefore) revert InvalidAssetBalance(outputToken);
        grossAmountOut = outputBalanceAfter - outputBalanceBefore;

        uint256 inputBalanceAfter = _balance(inputToken);
        if (inputBalanceAfter < inputBalanceBefore) revert InvalidAssetBalance(inputToken);
        routeRefund = inputBalanceAfter - inputBalanceBefore;
        if (routeRefund > amountIn) revert InvalidAssetBalance(inputToken);
        routeAmountUsed = amountIn - routeRefund;
        if (routeAmountUsed == 0 || grossAmountOut == 0) revert InvalidAssetBalance(outputToken);

        if (routeRefund != 0) _transferAsset(inputToken, nullpoolsRouter, routeRefund);
        _transferAsset(outputToken, nullpoolsRouter, grossAmountOut);
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == address(0)
            ? address(this).balance
            : IRouteExecutorToken(asset).balanceOf(address(this));
    }

    function _transferAsset(address asset, address recipient, uint256 amount) private {
        if (asset == address(0)) {
            (bool success,) = payable(recipient).call{value: amount}("");
            if (!success) revert NativeTransferFailed(recipient, amount);
        } else {
            (bool success, bytes memory result) =
                asset.call(abi.encodeCall(IRouteExecutorToken.transfer, (recipient, amount)));
            if (!success || (result.length != 0 && !abi.decode(result, (bool)))) {
                revert TransferFailed(asset);
            }
        }
    }

    function _safeTransferFrom(address asset, address from, address to, uint256 amount) private {
        (bool success, bytes memory result) =
            asset.call(abi.encodeCall(IRouteExecutorToken.transferFrom, (from, to, amount)));
        if (!success || (result.length != 0 && !abi.decode(result, (bool)))) {
            revert TransferFailed(asset);
        }
    }

    function _safeApprove(address asset, address spender, uint256 amount) private {
        (bool success, bytes memory result) =
            asset.call(abi.encodeCall(IRouteExecutorToken.approve, (spender, amount)));
        if (!success || (result.length != 0 && !abi.decode(result, (bool)))) {
            revert TransferFailed(asset);
        }
    }
}
