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
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {NullpoolsHook} from "./NullpoolsHook.sol";
import {NullpoolsMarketRegistry} from "./NullpoolsMarketRegistry.sol";
import {NullpoolsCrossChainVault} from "./NullpoolsCrossChainVault.sol";
import {NullpoolsExternalRouteExecutor} from "./NullpoolsExternalRouteExecutor.sol";
import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

interface IExternalRouteToken {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Single-pool router; supported swap routes settle into the measured cross-chain main vault.
contract NullpoolsRouter is IUnlockCallback, NullpoolsUpgradeable {
    using BalanceDeltaLibrary for BalanceDelta;
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;

    IPoolManager public poolManager;
    NullpoolsMarketRegistry public marketRegistry;
    address public deploymentAdmin;
    bytes32 public constant KYBER_ROUTE_ID = keccak256("KYBER");
    bytes32 public constant MATCHA_ROUTE_ID = keccak256("MATCHA");
    NullpoolsHook public hook;
    NullpoolsCrossChainVault public crossChainVault;
    bool private hookConfigured;
    bool private crossChainVaultConfigured;
    bool private entered;
    uint8 private activeOperation;
    address private activeCaller;
    bytes32 private activeRequestHash;
    uint128 private lastAmountIn;
    uint128 private lastAmountOut;
    mapping(address caller => uint256 nonce) public swapDepositNonce;
    mapping(address caller => uint256 nonce) public directDepositNonce;
    mapping(address evmWallet => bytes32 starknetRecipient) public starknetRecipientForWallet;

    struct SwapRequest {
        PoolKey key;
        bool zeroForOne;
        bool exactInput;
        uint128 amount;
        uint128 limit;
        uint256 deadline;
        address recipient;
        address payer;
    }

    struct DonationRequest {
        PoolKey key;
        Currency currency;
        uint128 amount;
        address payer;
    }

    struct ExternalRouteConfig {
        address router;
        address spender;
        bool configured;
    }

    struct PoolRoutingConfig {
        bool configured;
        bool internalPool;
        bool kyberSwap;
        bool matcha;
    }

    mapping(bytes32 routeId => ExternalRouteConfig config) public externalRoutes;
    mapping(bytes32 poolId => PoolRoutingConfig config) public poolRouting;
    NullpoolsExternalRouteExecutor public externalRouteExecutor;

    error InvalidConfiguration();
    error OnlyDeploymentAdmin();
    error HookAlreadyConfigured();
    error CrossChainVaultAlreadyConfigured();
    error CrossChainVaultNotConfigured();
    error VaultAssetMismatch(bytes32 assetId, address outputAsset);
    error MessagingFeeExceeded(uint256 required, uint256 maximum);
    error NativeTransferFailed(address recipient, uint256 amount);
    error ReentrantCall();
    error OnlyPoolManager();
    error InvalidSwapRequest();
    error ExpiredSwap();
    error IncorrectNativeValue(uint256 supplied, uint256 expected);
    error MarketNotActive(bytes32 poolId);
    error PoolKeyMismatch(bytes32 poolId);
    error InvalidSwapDelta();
    error InputLimitExceeded(uint256 actual, uint256 maximum);
    error OutputBelowMinimum(uint256 actual, uint256 minimum);
    error TransferFailed(address token);
    error ExternalRouteNotConfigured(bytes32 routeId);
    error OnlyMarketCreator();
    error PoolRouteDisabled(bytes32 poolId, bytes32 routeId);
    error EmptyPoolRouting();
    error ExternalRouteAlreadyConfigured(bytes32 routeId);
    error InvalidExternalRoute();
    error InvalidExternalRouteBalance(address asset);
    error InvalidStarknetRecipient();
    error StarknetRecipientNotRegistered(address evmWallet);
    error StarknetRecipientMismatch(bytes32 expected, bytes32 supplied);
    error OnlyCrossChainVault();
    error InvalidVaultSwapRoute();

    event SwapExecuted(
        bytes32 indexed poolId,
        address indexed payer,
        address indexed recipient,
        address inputCurrency,
        address outputCurrency,
        uint256 amountIn,
        uint256 amountOut,
        bool exactInput
    );
    event ExternalRouteConfigured(bytes32 indexed routeId, address indexed router, address indexed spender);
    event ExternalRouteExecutorConfigured(address indexed executor);
    event PoolRoutingConfigured(
        bytes32 indexed poolId,
        address indexed creator,
        bool internalPool,
        bool kyberSwap,
        bool matcha
    );
    event ExternalSwapExecuted(
        bytes32 indexed routeId,
        address indexed router,
        address indexed payer,
        address inputCurrency,
        address outputCurrency,
        uint256 amountIn,
        uint256 amountOut
    );
    event VaultDepositMessageSent(
        bytes32 indexed poolId,
        address indexed payer,
        bytes32 indexed depositId,
        bytes32 assetId,
        bytes32 starknetRecipient,
        uint256 amountOut,
        bytes32 layerZeroGuid
    );
    event StarknetRecipientRegistered(
        address indexed evmWallet,
        bytes32 previousRecipient,
        bytes32 newRecipient
    );
    event DirectVaultDepositSent(
        address indexed evmWallet,
        bytes32 indexed depositId,
        bytes32 indexed assetId,
        bytes32 starknetRecipient,
        uint256 amount,
        bytes32 layerZeroGuid
    );
    event VaultPrivateSwapExecuted(
        bytes32 indexed operationId,
        bytes32 indexed poolId,
        bytes32 inputAssetId,
        bytes32 outputAssetId,
        bytes32 routeId,
        uint256 amountIn,
        uint256 amountOut
    );

    function initialize(
        address initialUpgradeAdmin,
        address deploymentAdmin_,
        IPoolManager poolManager_,
        NullpoolsMarketRegistry registry_
    ) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (address(poolManager_).code.length == 0 || address(registry_).code.length == 0) {
            revert InvalidConfiguration();
        }
        if (deploymentAdmin_ == address(0)) revert InvalidConfiguration();
        poolManager = poolManager_;
        marketRegistry = registry_;
        deploymentAdmin = deploymentAdmin_;
    }

    receive() external payable {}

    /// @notice One-time hook wiring required to break the Hook/Router deployment cycle.
    function configureHook(NullpoolsHook hook_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (hookConfigured) revert HookAlreadyConfigured();
        if (address(hook_).code.length == 0) revert InvalidConfiguration();
        hook = hook_;
        hookConfigured = true;
    }

    /// @notice One-time wiring for the measured Robinhood custody and LayerZero vault.
    function configureCrossChainVault(NullpoolsCrossChainVault vault_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (crossChainVaultConfigured) revert CrossChainVaultAlreadyConfigured();
        if (address(vault_).code.length == 0 || vault_.router() != address(this)) {
            revert InvalidConfiguration();
        }
        crossChainVault = vault_;
        crossChainVaultConfigured = true;
    }

    /// @notice Executes one authenticated Starknet-originated swap from vault-backed input.
    /// @dev The Vault owns the input and pays native input value. Outputs are sent back to the Vault.
    ///      External route calldata is constrained to configured Kyber/Matcha routers and measured balances.
    function executeVaultSwap(
        bytes32 operationId,
        bytes32 poolId,
        bytes32 inputAssetId,
        bytes32 outputAssetId,
        uint128 amountIn,
        uint128 minAmountOut,
        uint256 deadline,
        bytes32 routeId,
        bytes calldata routeCall,
        uint256 routeValue
    ) external payable whenNotEmergencyPaused returns (uint128 amountOut) {
        if (msg.sender != address(crossChainVault)) revert OnlyCrossChainVault();
        if (
            !crossChainVaultConfigured || operationId == bytes32(0) || amountIn == 0
                || minAmountOut == 0 || deadline < block.timestamp
        ) revert InvalidSwapRequest();

        (PoolKey memory key, NullpoolsMarketRegistry.Market memory market) =
            _getActiveMarket(poolId);
        bool zeroForOne;
        address inputToken;
        address outputToken;
        if (market.currency0 != market.currency1 && inputAssetId == market.assetId0
            && outputAssetId == market.assetId1) {
            zeroForOne = true;
            inputToken = market.currency0;
            outputToken = market.currency1;
        } else if (
            inputAssetId == market.assetId1 && outputAssetId == market.assetId0
        ) {
            inputToken = market.currency1;
            outputToken = market.currency0;
        } else {
            revert PoolKeyMismatch(poolId);
        }

        if (
            crossChainVault.assetIdForToken(inputToken) != inputAssetId
                || crossChainVault.assetIdForToken(outputToken) != outputAssetId
        ) revert VaultAssetMismatch(outputAssetId, outputToken);

        Currency inputCurrency = Currency.wrap(inputToken);
        Currency outputCurrency = Currency.wrap(outputToken);
        uint256 expectedInputValue = inputCurrency.isAddressZero() ? amountIn : 0;

        if (routeId == bytes32(0)) {
            if (routeCall.length != 0 || routeValue != 0 || msg.value != expectedInputValue) {
                revert InvalidVaultSwapRoute();
            }

            _begin(key, zeroForOne, true, amountIn, minAmountOut, address(crossChainVault), deadline);
            _collectFromPayerWithExtraValue(inputCurrency, amountIn, 0);
            poolManager.unlock(
                abi.encode(
                    SwapRequest({
                        key: key,
                        zeroForOne: zeroForOne,
                        exactInput: true,
                        amount: amountIn,
                        limit: minAmountOut,
                        deadline: deadline,
                        recipient: address(crossChainVault),
                        payer: address(crossChainVault)
                    })
                )
            );
            uint128 actualAmountIn = lastAmountIn;
            amountOut = lastAmountOut;
            _end();
            if (actualAmountIn != amountIn || amountOut < minAmountOut) revert InvalidSwapDelta();
        } else {
            if (
                (routeId != KYBER_ROUTE_ID && routeId != MATCHA_ROUTE_ID)
                    || routeCall.length == 0 || routeValue != expectedInputValue
                    || msg.value != expectedInputValue
            ) revert InvalidVaultSwapRoute();
            _requirePoolRoute(poolId, routeId);

            ExternalRouteConfig memory route = externalRoutes[routeId];
            if (!route.configured) revert ExternalRouteNotConfigured(routeId);

            if (entered) revert ReentrantCall();
            entered = true;
            (uint256 grossAmountOut, uint256 routeAmountUsed, uint256 routeRefund) =
                _executeExternalRoute(
                    route,
                    inputToken,
                    outputToken,
                    amountIn,
                    routeValue,
                    routeCall,
                    address(crossChainVault)
                );
            if (routeAmountUsed != amountIn || routeRefund != 0) {
                revert InvalidExternalRouteBalance(inputToken);
            }
            uint256 protocolFee = _calculateOutputFee(grossAmountOut);
            uint256 netAmountOut = grossAmountOut - protocolFee;
            if (netAmountOut < minAmountOut || netAmountOut > type(uint128).max) {
                revert OutputBelowMinimum(netAmountOut, minAmountOut);
            }

            _distributeExternalOutputFee(poolId, key, outputToken, market.creator, protocolFee);
            outputCurrency.transfer(address(crossChainVault), netAmountOut);
            amountOut = uint128(netAmountOut);
            entered = false;
        }

        emit VaultPrivateSwapExecuted(
            operationId, poolId, inputAssetId, outputAssetId, routeId, amountIn, amountOut
        );
    }

    /// @notice Bind this Robinhood wallet to its separately-mapped Starknet account.
    /// @dev The caller's EVM transaction signature authorizes this public mapping.
    function registerStarknetRecipient(bytes32 starknetRecipient) external whenNotEmergencyPaused {
        if (starknetRecipient == bytes32(0) || uint256(starknetRecipient) >> 251 != 0) {
            revert InvalidStarknetRecipient();
        }
        bytes32 previousRecipient = starknetRecipientForWallet[msg.sender];
        starknetRecipientForWallet[msg.sender] = starknetRecipient;
        emit StarknetRecipientRegistered(msg.sender, previousRecipient, starknetRecipient);
    }

    /// @notice Deposit an original Robinhood asset into the Main Vault for the caller's mapped Starknet account.
    /// @dev The direct deposit remains public; STRK20 shielding is a later, separate settlement stage.
    function depositToVault(
        address token,
        uint128 amount,
        bytes32 assetId,
        uint256 maxMessagingFee
    ) external payable whenNotEmergencyPaused returns (bytes32 depositId, bytes32 guid) {
        if (entered) revert ReentrantCall();
        if (amount == 0 || assetId == bytes32(0)) revert InvalidSwapRequest();
        if (!crossChainVaultConfigured) revert CrossChainVaultNotConfigured();
        bytes32 starknetRecipient = _requireMappedStarknetRecipient(msg.sender, bytes32(0));
        if (crossChainVault.assetIdForToken(token) != assetId) {
            revert VaultAssetMismatch(assetId, token);
        }

        uint256 expectedValue = token == address(0)
            ? uint256(amount) + maxMessagingFee
            : maxMessagingFee;
        if (msg.value != expectedValue) revert IncorrectNativeValue(msg.value, expectedValue);

        entered = true;
        uint256 nonce = directDepositNonce[msg.sender]++;
        depositId = keccak256(
            abi.encode(
                keccak256("NULLPOOLS_DIRECT_DEPOSIT_V1"),
                block.chainid,
                address(this),
                msg.sender,
                nonce,
                assetId,
                amount,
                starknetRecipient
            )
        );
        bytes memory options = crossChainVault.sendOptions();
        uint256 messagingFee = crossChainVault.quoteDeposit(
            depositId, assetId, amount, starknetRecipient, options
        );
        if (messagingFee > maxMessagingFee) {
            revert MessagingFeeExceeded(messagingFee, maxMessagingFee);
        }

        if (token != address(0)) {
            uint256 balanceBefore = _assetBalance(token);
            _safeTransferFrom(token, msg.sender, address(this), amount);
            uint256 balanceAfter = _assetBalance(token);
            uint256 received = balanceAfter >= balanceBefore ? balanceAfter - balanceBefore : 0;
            if (received != amount) revert InvalidExternalRouteBalance(token);
            _safeApprove(token, address(crossChainVault), 0);
            _safeApprove(token, address(crossChainVault), amount);
        }

        guid = crossChainVault.depositAndSend{value: messagingFee + (token == address(0) ? amount : 0)}(
            depositId, assetId, amount, starknetRecipient, options
        );

        if (token != address(0)) _safeApprove(token, address(crossChainVault), 0);
        _refundMessagingFeeSurplus(maxMessagingFee, messagingFee);
        entered = false;
        emit DirectVaultDepositSent(msg.sender, depositId, assetId, starknetRecipient, amount, guid);
    }

    /// @notice Swap through an active Nullpools v4 market and deposit the measured output into the Robinhood vault.
    /// @dev The user supplies a cap for the LayerZero fee. Any unused part is refunded after the message is queued.
    function swapExactInputAndDeposit(
        PoolKey calldata key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 minAmountOut,
        uint256 deadline,
        bytes32 assetId,
        bytes32 starknetRecipient,
        uint256 maxMessagingFee
    ) external payable whenNotEmergencyPaused returns (bytes32 depositId, uint128 amountOut) {
        if (
            amountIn == 0 || amountIn > uint128(type(int128).max) || minAmountOut == 0
                || deadline < block.timestamp || assetId == bytes32(0)
                || starknetRecipient == bytes32(0) || uint256(starknetRecipient) >> 251 != 0
        ) revert InvalidSwapRequest();
        if (!crossChainVaultConfigured) revert CrossChainVaultNotConfigured();
        _requireMappedStarknetRecipient(msg.sender, starknetRecipient);

        bytes32 poolId = PoolId.unwrap(key.toId());
        _validateMarket(poolId, key);
        Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
        Currency outputCurrency = zeroForOne ? key.currency1 : key.currency0;
        address outputAsset = Currency.unwrap(outputCurrency);
        if (crossChainVault.assetIdForToken(outputAsset) != assetId) {
            revert VaultAssetMismatch(assetId, outputAsset);
        }
        _requireSwapValue(inputCurrency, amountIn, maxMessagingFee);

        uint256 outputTokenBalanceBefore = outputAsset == address(0)
            ? address(this).balance - msg.value
            : _assetBalance(outputAsset);

        _begin(key, zeroForOne, true, amountIn, minAmountOut, address(this), deadline);
        _collectFromPayerWithExtraValue(inputCurrency, amountIn, maxMessagingFee);
        poolManager.unlock(
            abi.encode(
                SwapRequest({
                    key: key,
                    zeroForOne: zeroForOne,
                    exactInput: true,
                    amount: amountIn,
                    limit: minAmountOut,
                    deadline: deadline,
                    recipient: address(this),
                    payer: msg.sender
                })
            )
        );

        amountOut = lastAmountOut;
        uint128 actualAmountIn = lastAmountIn;
        _end();
        entered = true;
        _validateMeasuredOutput(outputAsset, outputTokenBalanceBefore, amountOut, maxMessagingFee);

        uint256 nonce = swapDepositNonce[msg.sender]++;
        depositId = keccak256(
            abi.encode(block.chainid, address(this), msg.sender, nonce, poolId, assetId, starknetRecipient)
        );
        bytes memory options = crossChainVault.sendOptions();
        uint256 messagingFee = crossChainVault.quoteDeposit(
            depositId, assetId, amountOut, starknetRecipient, options
        );
        if (messagingFee > maxMessagingFee) {
            revert MessagingFeeExceeded(messagingFee, maxMessagingFee);
        }

        bytes32 guid = _depositSwapOutput(
            outputAsset,
            assetId,
            depositId,
            starknetRecipient,
            amountOut,
            messagingFee,
            options
        );
        _refundMessagingFeeSurplus(maxMessagingFee, messagingFee);
        entered = false;

        emit SwapExecuted(
            poolId,
            msg.sender,
            address(crossChainVault),
            Currency.unwrap(inputCurrency),
            outputAsset,
            actualAmountIn,
            amountOut,
            true
        );
        emit VaultDepositMessageSent(
            poolId, msg.sender, depositId, assetId, starknetRecipient, amountOut, guid
        );
    }

    /// @notice Exact-output variant that reserves a capped LayerZero fee and refunds unused input and fee.
    function swapExactOutputAndDeposit(
        PoolKey calldata key,
        bool zeroForOne,
        uint128 amountOut,
        uint128 maxAmountIn,
        uint256 deadline,
        bytes32 assetId,
        bytes32 starknetRecipient,
        uint256 maxMessagingFee
    ) external payable whenNotEmergencyPaused returns (bytes32 depositId, uint128 amountIn) {
        if (
            amountOut == 0 || amountOut > uint128(type(int128).max) || maxAmountIn == 0
                || maxAmountIn > uint128(type(int128).max) || deadline < block.timestamp
                || assetId == bytes32(0) || starknetRecipient == bytes32(0)
                || uint256(starknetRecipient) >> 251 != 0
        ) revert InvalidSwapRequest();
        if (!crossChainVaultConfigured) revert CrossChainVaultNotConfigured();
        _requireMappedStarknetRecipient(msg.sender, starknetRecipient);

        bytes32 poolId = PoolId.unwrap(key.toId());
        _validateMarket(poolId, key);
        Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
        Currency outputCurrency = zeroForOne ? key.currency1 : key.currency0;
        address outputAsset = Currency.unwrap(outputCurrency);
        if (crossChainVault.assetIdForToken(outputAsset) != assetId) {
            revert VaultAssetMismatch(assetId, outputAsset);
        }
        _requireSwapValue(inputCurrency, maxAmountIn, maxMessagingFee);

        uint256 outputTokenBalanceBefore = outputAsset == address(0)
            ? address(this).balance - msg.value
            : _assetBalance(outputAsset);

        _begin(key, zeroForOne, false, amountOut, maxAmountIn, address(this), deadline);
        _collectFromPayerWithExtraValue(inputCurrency, maxAmountIn, maxMessagingFee);
        poolManager.unlock(
            abi.encode(
                SwapRequest({
                    key: key,
                    zeroForOne: zeroForOne,
                    exactInput: false,
                    amount: amountOut,
                    limit: maxAmountIn,
                    deadline: deadline,
                    recipient: address(this),
                    payer: msg.sender
                })
            )
        );

        amountIn = lastAmountIn;
        uint128 measuredAmountOut = lastAmountOut;
        _end();
        entered = true;
        _validateMeasuredOutput(outputAsset, outputTokenBalanceBefore, measuredAmountOut, maxMessagingFee);
        if (measuredAmountOut != amountOut) revert InvalidSwapDelta();
        if (amountIn < maxAmountIn) inputCurrency.transfer(msg.sender, maxAmountIn - amountIn);

        uint256 nonce = swapDepositNonce[msg.sender]++;
        depositId = keccak256(
            abi.encode(block.chainid, address(this), msg.sender, nonce, poolId, assetId, starknetRecipient)
        );
        bytes memory options = crossChainVault.sendOptions();
        uint256 messagingFee = crossChainVault.quoteDeposit(
            depositId, assetId, measuredAmountOut, starknetRecipient, options
        );
        if (messagingFee > maxMessagingFee) {
            revert MessagingFeeExceeded(messagingFee, maxMessagingFee);
        }

        bytes32 guid = _depositSwapOutput(
            outputAsset,
            assetId,
            depositId,
            starknetRecipient,
            measuredAmountOut,
            messagingFee,
            options
        );
        _refundMessagingFeeSurplus(maxMessagingFee, messagingFee);
        entered = false;

        emit SwapExecuted(
            poolId,
            msg.sender,
            address(crossChainVault),
            Currency.unwrap(inputCurrency),
            outputAsset,
            amountIn,
            measuredAmountOut,
            false
        );
        emit VaultDepositMessageSent(
            poolId, msg.sender, depositId, assetId, starknetRecipient, measuredAmountOut, guid
        );
    }

    /// @notice Permanently allowlists one execution router and token spender for a supported aggregator.
    /// @dev Each provider can be configured once by the deployment admin; users cannot supply arbitrary targets.
    function configureExternalRouteExecutor(NullpoolsExternalRouteExecutor executor_)
        external
        whenNotEmergencyPaused
    {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (
            address(externalRouteExecutor) != address(0) || address(executor_).code.length == 0
                || executor_.nullpoolsRouter() != address(this)
        ) revert InvalidConfiguration();
        externalRouteExecutor = executor_;
        emit ExternalRouteExecutorConfigured(address(executor_));
    }

    function configureExternalRoute(bytes32 routeId, address router_, address spender_)
        external
        whenNotEmergencyPaused
    {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (routeId != KYBER_ROUTE_ID && routeId != MATCHA_ROUTE_ID) revert InvalidExternalRoute();
        if (externalRoutes[routeId].configured) revert ExternalRouteAlreadyConfigured(routeId);
        if (router_.code.length == 0 || spender_.code.length == 0) revert InvalidConfiguration();

        externalRoutes[routeId] = ExternalRouteConfig({
            router: router_,
            spender: spender_,
            configured: true
        });
        emit ExternalRouteConfigured(routeId, router_, spender_);
    }

    function configurePoolRouting(
        bytes32 poolId,
        bool internalPool,
        bool kyberSwap,
        bool matcha
    ) external whenNotEmergencyPaused {
        NullpoolsMarketRegistry.Market memory market = marketRegistry.getMarket(poolId);
        if (market.registeredAtBlock == 0 || market.creator != msg.sender) revert OnlyMarketCreator();
        if (!internalPool && !kyberSwap && !matcha) revert EmptyPoolRouting();
        if (kyberSwap && !externalRoutes[KYBER_ROUTE_ID].configured) {
            revert ExternalRouteNotConfigured(KYBER_ROUTE_ID);
        }
        if (matcha && !externalRoutes[MATCHA_ROUTE_ID].configured) {
            revert ExternalRouteNotConfigured(MATCHA_ROUTE_ID);
        }
        poolRouting[poolId] = PoolRoutingConfig({
            configured: true,
            internalPool: internalPool,
            kyberSwap: kyberSwap,
            matcha: matcha
        });
        emit PoolRoutingConfigured(poolId, msg.sender, internalPool, kyberSwap, matcha);
    }

    /// @notice Executes an allowlisted external route and sends net output to the cross-chain vault.
    /// @dev The 1% output fee is split 0.5% creator / 0.3% liquidity / 0.2% treasury.
    function swapExternalAndDeposit(
        bytes32 poolId,
        bytes32 routeId,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 minAmountOut,
        uint256 routeValue,
        uint256 deadline,
        bytes calldata routeCall,
        bytes32 assetId,
        bytes32 starknetRecipient,
        uint256 maxMessagingFee
    ) external payable whenNotEmergencyPaused returns (bytes32 depositId, uint256 amountOut) {
        if (
            !crossChainVaultConfigured || amountIn == 0 || minAmountOut == 0
                || inputToken == outputToken || deadline < block.timestamp || !hookConfigured
                || assetId == bytes32(0) || starknetRecipient == bytes32(0)
                || uint256(starknetRecipient) >> 251 != 0
        ) revert InvalidSwapRequest();
        if (entered) revert ReentrantCall();

        ExternalRouteConfig memory route = externalRoutes[routeId];
        if (!route.configured) revert ExternalRouteNotConfigured(routeId);
        _requireMappedStarknetRecipient(msg.sender, starknetRecipient);

        (PoolKey memory marketKey, NullpoolsMarketRegistry.Market memory market) =
            _getActiveMarket(poolId);
        _requirePoolRoute(poolId, routeId);
        bool pairMatches =
            (inputToken == market.currency0 && outputToken == market.currency1)
                || (inputToken == market.currency1 && outputToken == market.currency0);
        if (!pairMatches) revert PoolKeyMismatch(poolId);
        if (crossChainVault.assetIdForToken(outputToken) != assetId) {
            revert VaultAssetMismatch(assetId, outputToken);
        }

        uint256 expectedValue = maxMessagingFee + (inputToken == address(0) ? amountIn : 0);
        if (msg.value != expectedValue) revert IncorrectNativeValue(msg.value, expectedValue);
        if (inputToken == address(0)) {
            if (routeValue != amountIn) revert IncorrectNativeValue(routeValue, amountIn);
        } else if (routeValue != 0) {
            revert IncorrectNativeValue(routeValue, 0);
        }

        entered = true;
        (uint256 grossAmountOut, uint256 routeAmountUsed, uint256 routeRefund) =
            _executeExternalRoute(
                route,
                inputToken,
                outputToken,
                amountIn,
                routeValue,
                routeCall,
                msg.sender
            );
        uint256 protocolFee = _calculateOutputFee(grossAmountOut);
        amountOut = grossAmountOut - protocolFee;
        if (amountOut < minAmountOut) revert OutputBelowMinimum(amountOut, minAmountOut);
        if (amountOut > type(uint128).max) revert InvalidExternalRouteBalance(outputToken);

        _distributeExternalOutputFee(poolId, marketKey, outputToken, market.creator, protocolFee);

        if (routeRefund > 0) Currency.wrap(inputToken).transfer(msg.sender, routeRefund);

        uint256 nonce = swapDepositNonce[msg.sender]++;
        depositId = keccak256(
            abi.encode(block.chainid, address(this), msg.sender, nonce, poolId, assetId, starknetRecipient)
        );
        bytes memory options = crossChainVault.sendOptions();
        uint256 messagingFee = crossChainVault.quoteDeposit(
            depositId, assetId, uint128(amountOut), starknetRecipient, options
        );
        if (messagingFee > maxMessagingFee) {
            revert MessagingFeeExceeded(messagingFee, maxMessagingFee);
        }
        bytes32 guid = _depositSwapOutput(
            outputToken,
            assetId,
            depositId,
            starknetRecipient,
            uint128(amountOut),
            messagingFee,
            options
        );
        _refundMessagingFeeSurplus(maxMessagingFee, messagingFee);
        entered = false;

        emit SwapExecuted(
            poolId,
            msg.sender,
            address(crossChainVault),
            inputToken,
            outputToken,
            routeAmountUsed,
            amountOut,
            true
        );
        emit ExternalSwapExecuted(
            routeId, route.router, msg.sender, inputToken, outputToken, routeAmountUsed, amountOut
        );
        emit VaultDepositMessageSent(
            poolId,
            msg.sender,
            depositId,
            assetId,
            starknetRecipient,
            amountOut,
            guid
        );
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        if (!entered || activeCaller == address(0) || keccak256(data) != activeRequestHash) {
            revert InvalidSwapRequest();
        }

        if (activeOperation == 2) {
            DonationRequest memory donation = abi.decode(data, (DonationRequest));
            if (donation.payer != activeCaller || donation.amount == 0) revert InvalidSwapRequest();
            bytes32 donationPoolId = PoolId.unwrap(donation.key.toId());
            _validateMarket(donationPoolId, donation.key);
            bool isCurrency0;
            if (donation.currency == donation.key.currency0) {
                isCurrency0 = true;
            } else if (!(donation.currency == donation.key.currency1)) {
                revert PoolKeyMismatch(donationPoolId);
            }

            poolManager.donate(
                donation.key,
                isCurrency0 ? donation.amount : 0,
                isCurrency0 ? 0 : donation.amount,
                bytes("")
            );
            if (donation.currency.isAddressZero()) {
                poolManager.settle{value: donation.amount}();
            } else {
                poolManager.sync(donation.currency);
                donation.currency.transfer(address(poolManager), donation.amount);
                poolManager.settle();
            }
            return abi.encode(donation.amount);
        }
        if (activeOperation != 1) revert InvalidSwapRequest();

        SwapRequest memory request = abi.decode(data, (SwapRequest));
        if (request.payer != activeCaller || block.timestamp > request.deadline) revert ExpiredSwap();
        bytes32 poolId = PoolId.unwrap(request.key.toId());
        _validateMarket(poolId, request.key);

        int256 amountSpecified = request.exactInput ? -int256(uint256(request.amount)) : int256(uint256(request.amount));
        uint160 sqrtPriceLimitX96 = request.zeroForOne
            ? TickMath.MIN_SQRT_PRICE + 1
            : TickMath.MAX_SQRT_PRICE - 1;
        BalanceDelta delta = poolManager.swap(
            request.key,
            IPoolManager.SwapParams({
                zeroForOne: request.zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: sqrtPriceLimitX96
            }),
            bytes("")
        );

        int128 inputDelta = request.zeroForOne ? delta.amount0() : delta.amount1();
        int128 outputDelta = request.zeroForOne ? delta.amount1() : delta.amount0();
        if (inputDelta >= 0 || outputDelta <= 0) revert InvalidSwapDelta();
        uint128 amountIn = uint128(uint256(-int256(inputDelta)));
        uint128 amountOut = uint128(uint256(int256(outputDelta)));

        if (request.exactInput) {
            if (amountIn != request.amount) revert InvalidSwapDelta();
            if (amountOut < request.limit) revert OutputBelowMinimum(amountOut, request.limit);
        } else {
            if (amountOut != request.amount) revert InvalidSwapDelta();
            if (amountIn > request.limit) revert InputLimitExceeded(amountIn, request.limit);
        }

        Currency inputCurrency = request.zeroForOne ? request.key.currency0 : request.key.currency1;
        Currency outputCurrency = request.zeroForOne ? request.key.currency1 : request.key.currency0;
        _settleInput(inputCurrency, amountIn);
        poolManager.take(outputCurrency, request.recipient, amountOut);
        hook.collectFee(request.key);

        lastAmountIn = amountIn;
        lastAmountOut = amountOut;
        return abi.encode(amountIn, amountOut);
    }

    function _begin(
        PoolKey memory key,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit,
        address recipient,
        uint256 deadline
    ) private {
        if (entered) revert ReentrantCall();
        if (!hookConfigured) revert InvalidConfiguration();
        if (deadline < block.timestamp) revert ExpiredSwap();
        bytes32 poolId = PoolId.unwrap(key.toId());
        _validateMarket(poolId, key);
        _requirePoolRoute(poolId, bytes32(0));

        entered = true;
        activeCaller = msg.sender;
        activeOperation = 1;
        activeRequestHash = keccak256(
            abi.encode(
                SwapRequest({
                    key: key,
                    zeroForOne: zeroForOne,
                    exactInput: exactInput,
                    amount: amount,
                    limit: limit,
                    deadline: deadline,
                    recipient: recipient,
                    payer: msg.sender
                })
            )
        );
    }

    function _end() private {
        entered = false;
        activeOperation = 0;
        activeCaller = address(0);
        activeRequestHash = bytes32(0);
        lastAmountIn = 0;
        lastAmountOut = 0;
    }

    function _calculateOutputFee(uint256 grossOutput) private pure returns (uint256) {
        if (grossOutput == 0) revert InvalidSwapRequest();
        return grossOutput / 100 + (grossOutput % 100 == 0 ? 0 : 1);
    }

    function _executeExternalRoute(
        ExternalRouteConfig memory route,
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 routeValue,
        bytes calldata routeCall,
        address payer
    ) private returns (uint256 grossAmountOut, uint256 routeAmountUsed, uint256 routeRefund) {
        NullpoolsExternalRouteExecutor executor = externalRouteExecutor;
        if (address(executor) == address(0)) revert InvalidConfiguration();
        if (inputToken != address(0)) {
            _safeTransferFrom(inputToken, payer, address(this), amountIn);
            _safeApprove(inputToken, address(executor), 0);
            _safeApprove(inputToken, address(executor), amountIn);
        }

        (grossAmountOut, routeAmountUsed, routeRefund) = executor.executeRoute{value: routeValue}(
            route.router,
            route.spender,
            inputToken,
            outputToken,
            amountIn,
            routeCall
        );

        if (inputToken != address(0)) _safeApprove(inputToken, address(executor), 0);
        if (routeAmountUsed == 0 || routeAmountUsed + routeRefund != amountIn) {
            revert InvalidExternalRouteBalance(inputToken);
        }
    }

    function _distributeExternalOutputFee(
        bytes32 poolId,
        PoolKey memory key,
        address outputToken,
        address creator,
        uint256 fee
    ) private {
        uint256 creatorAmount = fee * 50 / 100;
        uint256 lpAmount = fee * 30 / 100;
        uint256 treasuryAmount = fee - creatorAmount - lpAmount;
        uint256 distributorAmount = creatorAmount + treasuryAmount;
        Currency outputCurrency = Currency.wrap(outputToken);

        if (distributorAmount != 0) {
            outputCurrency.transfer(address(hook.feeDistributor()), distributorAmount);
            hook.feeDistributor().accountExternalFee(
                poolId, outputToken, creator, creatorAmount, treasuryAmount
            );
        }
        if (lpAmount != 0) _donateExternalLiquidity(key, outputCurrency, lpAmount);
    }

    function _donateExternalLiquidity(PoolKey memory key, Currency currency, uint256 amount) private {
        if (amount == 0) return;
        if (amount > type(uint128).max || activeCaller != address(0) || activeOperation != 0) {
            revert InvalidSwapRequest();
        }

        bool wasEntered = entered;
        DonationRequest memory request = DonationRequest({
            key: key,
            currency: currency,
            amount: uint128(amount),
            payer: address(this)
        });
        bytes memory encodedRequest = abi.encode(request);
        entered = true;
        activeCaller = address(this);
        activeOperation = 2;
        activeRequestHash = keccak256(encodedRequest);
        poolManager.unlock(encodedRequest);
        activeOperation = 0;
        activeCaller = address(0);
        activeRequestHash = bytes32(0);
        entered = wasEntered;
    }

    function _getActiveMarket(bytes32 poolId)
        private
        view
        returns (PoolKey memory key, NullpoolsMarketRegistry.Market memory market)
    {
        market = marketRegistry.getMarket(poolId);
        if (market.registeredAtBlock == 0 || !market.active) revert MarketNotActive(poolId);
        key = PoolKey({
            currency0: Currency.wrap(market.currency0),
            currency1: Currency.wrap(market.currency1),
            fee: market.poolFee,
            tickSpacing: market.tickSpacing,
            hooks: IHooks(market.hook)
        });
        _validateMarket(poolId, key);
    }

    function _requirePoolRoute(bytes32 poolId, bytes32 routeId) private view {
        PoolRoutingConfig memory config = poolRouting[poolId];
        if (routeId == bytes32(0)) {
            if (config.configured && !config.internalPool) revert PoolRouteDisabled(poolId, routeId);
            return;
        }

        // External providers are available to every registered pool by default.
        // Their global router/spender allowlist is the execution gate, not creator opt-in.
        if (routeId == KYBER_ROUTE_ID || routeId == MATCHA_ROUTE_ID) return;
        revert PoolRouteDisabled(poolId, routeId);
    }

    function _validateMarket(bytes32 poolId, PoolKey memory key) private view {
        NullpoolsMarketRegistry.Market memory market = marketRegistry.getMarket(poolId);
        if (market.registeredAtBlock == 0 || !market.active) revert MarketNotActive(poolId);
        if (
            market.currency0 != Currency.unwrap(key.currency0) || market.currency1 != Currency.unwrap(key.currency1)
                || market.hook != address(hook) || market.poolFee != key.fee || market.tickSpacing != key.tickSpacing
                || address(key.hooks) != address(hook)
        ) revert PoolKeyMismatch(poolId);
    }

    function _requireSwapValue(Currency inputCurrency, uint128 amountIn, uint256 maxMessagingFee)
        private
        view
    {
        uint256 requiredValue = maxMessagingFee + (inputCurrency.isAddressZero() ? amountIn : 0);
        if (msg.value != requiredValue) revert IncorrectNativeValue(msg.value, requiredValue);
    }

    function _collectFromPayerWithExtraValue(
        Currency currency,
        uint128 amount,
        uint256 extraNativeValue
    ) private {
        if (currency.isAddressZero()) {
            uint256 requiredValue = uint256(amount) + extraNativeValue;
            if (msg.value != requiredValue) revert IncorrectNativeValue(msg.value, requiredValue);
        } else {
            if (msg.value != extraNativeValue) revert IncorrectNativeValue(msg.value, extraNativeValue);
            _safeTransferFrom(Currency.unwrap(currency), msg.sender, address(this), amount);
        }
    }

    function _validateMeasuredOutput(
        address outputAsset,
        uint256 balanceBefore,
        uint128 expectedAmount,
        uint256 reservedMessagingFee
    ) private view {
        uint256 balanceAfter = _assetBalance(outputAsset);
        if (balanceAfter < balanceBefore) revert InvalidExternalRouteBalance(outputAsset);
        uint256 received = balanceAfter - balanceBefore;
        if (outputAsset == address(0)) {
            if (received < reservedMessagingFee) revert InvalidExternalRouteBalance(outputAsset);
            received -= reservedMessagingFee;
        }
        if (received != expectedAmount) revert InvalidExternalRouteBalance(outputAsset);
    }

    function _depositSwapOutput(
        address outputAsset,
        bytes32 assetId,
        bytes32 depositId,
        bytes32 starknetRecipient,
        uint128 amountOut,
        uint256 messagingFee,
        bytes memory options
    ) private returns (bytes32 guid) {
        if (outputAsset == address(0)) {
            return crossChainVault.depositAndSend{value: uint256(amountOut) + messagingFee}(
                depositId, assetId, amountOut, starknetRecipient, options
            );
        }

        _safeApprove(outputAsset, address(crossChainVault), 0);
        _safeApprove(outputAsset, address(crossChainVault), amountOut);
        guid = crossChainVault.depositAndSend{value: messagingFee}(
            depositId, assetId, amountOut, starknetRecipient, options
        );
        _safeApprove(outputAsset, address(crossChainVault), 0);
    }

    function _refundMessagingFeeSurplus(uint256 maximumFee, uint256 actualFee) private {
        if (actualFee > maximumFee) revert MessagingFeeExceeded(actualFee, maximumFee);
        uint256 surplus = maximumFee - actualFee;
        if (surplus == 0) return;
        (bool success,) = payable(msg.sender).call{value: surplus}("");
        if (!success) revert NativeTransferFailed(msg.sender, surplus);
    }

    function _settleInput(Currency currency, uint128 amount) private {
        if (currency.isAddressZero()) {
            poolManager.settle{value: amount}();
        } else {
            poolManager.sync(currency);
            currency.transfer(address(poolManager), amount);
            poolManager.settle();
        }
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amount) private {
        (bool success, bytes memory result) =
            token.call(abi.encodeWithSelector(bytes4(0x23b872dd), from, to, amount));
        if (!success || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TransferFailed(token);
        }
    }

    function _safeApprove(address token, address spender, uint256 amount) private {
        (bool success, bytes memory result) =
            token.call(abi.encodeWithSelector(bytes4(0x095ea7b3), spender, amount));
        if (!success || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TransferFailed(token);
        }
    }

    function _assetBalance(address asset) private view returns (uint256) {
        if (asset == address(0)) return address(this).balance;
        (bool success, bytes memory result) =
            asset.staticcall(abi.encodeWithSelector(IExternalRouteToken.balanceOf.selector, address(this)));
        if (!success || result.length < 32) revert InvalidExternalRouteBalance(asset);
        return abi.decode(result, (uint256));
    }

    function _requireMappedStarknetRecipient(address evmWallet, bytes32 supplied)
        private
        view
        returns (bytes32 mappedRecipient)
    {
        mappedRecipient = starknetRecipientForWallet[evmWallet];
        if (mappedRecipient == bytes32(0)) revert StarknetRecipientNotRegistered(evmWallet);
        if (supplied != bytes32(0) && supplied != mappedRecipient) {
            revert StarknetRecipientMismatch(mappedRecipient, supplied);
        }
    }
}
