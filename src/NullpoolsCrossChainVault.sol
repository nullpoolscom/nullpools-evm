// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

/*
    .-==========-.
  .'   .----.     '.
 /    /      \      \
|    |  .--.  |  |
|    | (    ) |  |
 \    \ '--' /      /
  '.   '----'    .'
    '-.______.-'

  NULLPOOLS
  Robinhood custody vault for LayerZero V2 settlement.
  https://nullpools.com
*/

/// @dev ABI-compatible subset of the official LayerZero EndpointV2 interface.
/// Source: LayerZero-Labs/LayerZero-v2, ILayerZeroEndpointV2.sol.
interface ILayerZeroEndpointV2Minimal {
    struct MessagingParams {
        uint32 dstEid;
        bytes32 receiver;
        bytes message;
        bytes options;
        bool payInLzToken;
    }

    struct MessagingFee {
        uint256 nativeFee;
        uint256 lzTokenFee;
    }

    struct MessagingReceipt {
        bytes32 guid;
        uint64 nonce;
        MessagingFee fee;
    }

    struct Origin {
        uint32 srcEid;
        bytes32 sender;
        uint64 nonce;
    }

    function quote(MessagingParams calldata params, address sender)
        external
        view
        returns (MessagingFee memory fee);

    function send(MessagingParams calldata params, address refundAddress)
        external
        payable
        returns (MessagingReceipt memory receipt);

    function setDelegate(address delegate) external;
}

interface IERC20CrossChainVault {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface INullpoolsPrivateSwapRouter {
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
    ) external payable returns (uint128 amountOut);
}

/// @notice Holds original Robinhood assets and releases them only for authenticated Starknet messages.
/// @dev The Starknet peer must only send releases after STRK20 has verified and consumed a private note.
///      This contract authenticates LayerZero delivery; it does not verify STRK20 proofs itself.
contract NullpoolsCrossChainVault is NullpoolsUpgradeable {
    uint32 public constant MAINNET_ROBINHOOD_EID = 30416;
    uint32 public constant MAINNET_STARKNET_EID = 30500;
    uint256 public constant ROBINHOOD_CHAIN_ID = 4663;
    uint256 public constant STARKNET_MAINNET_CHAIN_ID = 0x534e5f4d41494e;
    address public constant ROBINHOOD_MAINNET_ENDPOINT =
        0x6F475642a6e85809B1c36Fa62763669b1b48DD5B;
    uint8 public constant MESSAGE_VERSION = 1;
    uint8 public constant DEPOSIT_MESSAGE = 1;
    uint8 public constant RELEASE_MESSAGE = 2;
    uint8 public constant PRIVATE_SWAP_SETTLEMENT_MESSAGE = 2;
    uint8 public constant PRIVATE_SWAP_REFUND_MESSAGE = 3;
    uint8 public constant PRIVATE_SWAP_REQUEST_MESSAGE = 3;
    uint8 public constant PRIVATE_SWAP_CANCEL_MESSAGE = 4;
    uint8 public constant PRIVATE_SWAP_STATUS_REQUESTED = 1;
    uint8 public constant PRIVATE_SWAP_STATUS_SETTLED = 2;
    uint8 public constant PRIVATE_SWAP_STATUS_CANCEL_REQUESTED = 3;
    uint8 public constant PRIVATE_SWAP_STATUS_REFUNDED = 4;
    bytes32 public constant KYBER_ROUTE_ID = keccak256("KYBER");
    bytes32 public constant MATCHA_ROUTE_ID = keccak256("MATCHA");
    bytes32 public constant ASSET_ID_DOMAIN = keccak256("NULLPOOLS_ASSET_V1");

    struct AssetConfig {
        address originalToken; // address(0) means native ETH
        bytes32 starknetRepresentation;
        uint8 decimals;
        bool enabled;
        bool registered;
    }

    struct RateLimit {
        uint128 maxDeposit;
        uint128 maxRelease;
        uint64 windowSeconds;
        uint64 depositWindowStart;
        uint64 releaseWindowStart;
        uint128 depositWindowUsed;
        uint128 releaseWindowUsed;
    }

    struct PrivateSwapOperation {
        bytes32 inputAssetId;
        bytes32 outputAssetId;
        bytes32 inputRepresentation;
        bytes32 outputRepresentation;
        uint128 amountIn;
        uint128 minAmountOut;
        bytes32 starknetRecipient;
        bytes32 poolId;
        bytes32 routeId;
        uint64 deadline;
        bytes32 requestHash;
        uint8 status;
    }

    ILayerZeroEndpointV2Minimal public endpoint;
    address public router;
    uint32 public sourceEid;
    uint32 public destinationEid;
    address public owner;
    bytes32 public starknetPeer;
    bytes public sendOptions;
    bytes32 public sendOptionsHash;
    bool public paused;
    bool private entered;

    mapping(bytes32 assetId => AssetConfig) public assets;
    mapping(address originalToken => bytes32 assetId) public assetIdForToken;
    mapping(bytes32 representation => bytes32 assetId) public assetIdForRepresentation;
    mapping(bytes32 assetId => RateLimit) public rateLimits;
    mapping(bytes32 assetId => uint256 amount) public outstandingBacking;
    mapping(bytes32 depositId => bool processed) public sentDeposit;
    mapping(bytes32 claimId => bool processed) public consumedClaim;
    mapping(bytes32 requestNonce => bool processed) public consumedReleaseNonce;
    mapping(bytes32 guid => bool processed) public processedGuid;
    // Appended after the existing storage layout for proxy-safe upgrades.
    mapping(bytes32 operationId => PrivateSwapOperation operation) public privateSwapOperations;

    error InvalidConfiguration();
    error NotOwner();
    error NotRouter();
    error OnlyEndpoint();
    error OnlyStarknetPeer();
    error Paused();
    error ReentrantCall();
    error UnknownAsset(bytes32 assetId);
    error AssetDisabled(bytes32 assetId);
    error AssetAlreadyRegistered(bytes32 assetId);
    error InvalidAsset();
    error InvalidAmount();
    error InvalidIdentifier();
    error InvalidPeer();
    error InvalidOptions();
    error InvalidMessage();
    error InvalidRemoteRecipient();
    error UnsupportedLzTokenFee();
    error IncorrectNativeValue(uint256 supplied, uint256 required);
    error UnexpectedValue(uint256 supplied);
    error RateLimitExceeded(bytes32 assetId);
    error DuplicateDeposit(bytes32 depositId);
    error DuplicateClaim(bytes32 claimId);
    error DuplicateMessage(bytes32 guid);
    error InvalidRecipient();
    error InsufficientBacking(bytes32 assetId, uint256 backing, uint256 requested);
    error TokenTransferFailed(address token);
    error NonExactTokenTransfer(address token, uint256 expected, uint256 actual);
    error InvalidPrivateSwap();
    error PrivateSwapNotFound(bytes32 operationId);
    error PrivateSwapNotExecutable(bytes32 operationId, uint8 status);
    error PrivateSwapExpired(bytes32 operationId, uint256 deadline);
    error PrivateSwapNotExpired(bytes32 operationId, uint256 deadline);
    error PrivateSwapConflict(bytes32 operationId);

    event OwnerChanged(address indexed previousOwner, address indexed newOwner);
    event EndpointDelegateSet(address indexed delegate);
    event RouterSet(address indexed router);
    event StarknetPeerSet(bytes32 indexed peer);
    event AssetRegistered(bytes32 indexed assetId, address indexed originalToken, bytes32 starknetRepresentation, uint8 decimals);
    event AssetDepositStatusChanged(bytes32 indexed assetId, bool enabled);
    event AssetRateLimitSet(bytes32 indexed assetId, uint128 maxDeposit, uint128 maxRelease, uint64 windowSeconds);
    event SendOptionsSet(bytes32 indexed optionsHash);
    event VaultPaused(address indexed account);
    event VaultUnpaused(address indexed account);
    event DepositSent(
        bytes32 indexed depositId,
        bytes32 indexed assetId,
        bytes32 indexed starknetRecipient,
        uint256 amount,
        bytes32 guid
    );
    event AssetReleased(
        bytes32 indexed claimId,
        bytes32 indexed assetId,
        address indexed recipient,
        uint256 amount,
        bytes32 guid
    );
    event PrivateSwapRequestReceived(
        bytes32 indexed operationId,
        bytes32 indexed poolId,
        bytes32 indexed inputAssetId,
        bytes32 outputAssetId,
        bytes32 starknetRecipient,
        uint128 amountIn,
        uint128 minAmountOut,
        bytes32 routeId,
        uint64 deadline
    );
    event PrivateSwapCancellationReceived(bytes32 indexed operationId, bytes32 indexed guid);
    event PrivateSwapSettled(
        bytes32 indexed operationId,
        bytes32 indexed outputAssetId,
        uint128 amountOut,
        bytes32 guid
    );
    event PrivateSwapRefundSent(
        bytes32 indexed operationId,
        bytes32 indexed inputAssetId,
        uint128 amountIn,
        bytes32 guid
    );

    function initialize(
        address initialUpgradeAdmin,
        ILayerZeroEndpointV2Minimal endpoint_,
        address owner_,
        uint32 sourceEid_,
        uint32 destinationEid_
    ) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (address(endpoint_).code.length == 0 || owner_ == address(0)) {
            revert InvalidConfiguration();
        }
        if (sourceEid_ == 0 || destinationEid_ == 0 || sourceEid_ == destinationEid_) {
            revert InvalidConfiguration();
        }
        if (
            block.chainid == ROBINHOOD_CHAIN_ID
                && (
                    address(endpoint_) != ROBINHOOD_MAINNET_ENDPOINT
                        || sourceEid_ != MAINNET_ROBINHOOD_EID
                        || destinationEid_ != MAINNET_STARKNET_EID
                )
        ) revert InvalidConfiguration();
        endpoint = endpoint_;
        sourceEid = sourceEid_;
        destinationEid = destinationEid_;
        owner = owner_;
        emit OwnerChanged(address(0), owner_);
    }

    receive() external payable {}

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyRouter() {
        if (msg.sender != router) revert NotRouter();
        _;
    }

    modifier nonReentrant() {
        if (entered) revert ReentrantCall();
        entered = true;
        _;
        entered = false;
    }

    function transferOwnership(address newOwner) external onlyOwner whenNotEmergencyPaused {
        if (newOwner == address(0)) revert InvalidConfiguration();
        emit OwnerChanged(owner, newOwner);
        owner = newOwner;
    }

    /// @notice Authorize an operator to configure this OApp's LayerZero libraries.
    /// @dev The Endpoint records the delegate for this vault because this call originates here.
    function setEndpointDelegate(address delegate_) external onlyOwner whenNotEmergencyPaused {
        if (delegate_ == address(0)) revert InvalidConfiguration();
        endpoint.setDelegate(delegate_);
        emit EndpointDelegateSet(delegate_);
    }

    /// @notice Configure the one Starknet OApp peer trusted for deposits and releases.
    function setStarknetPeer(bytes32 peer) external onlyOwner whenNotEmergencyPaused {
        if (peer == bytes32(0)) revert InvalidPeer();
        starknetPeer = peer;
        emit StarknetPeerSet(peer);
    }

    /// @notice Configure the router once after deployment to avoid a circular vault/router dependency.
    function setRouter(address router_) external onlyOwner whenNotEmergencyPaused {
        if (router != address(0) || router_.code.length == 0) revert InvalidConfiguration();
        router = router_;
        emit RouterSet(router_);
    }

    /// @notice Set the exact LayerZero V2 options approved for this route.
    /// @dev Options determine receive execution requirements and are not user-controlled.
    function setSendOptions(bytes calldata options) external onlyOwner whenNotEmergencyPaused {
        if (options.length == 0) revert InvalidOptions();
        sendOptions = options;
        sendOptionsHash = keccak256(options);
        emit SendOptionsSet(sendOptionsHash);
    }

    /// @notice Register an immutable mapping between an original asset and its Starknet representation.
    /// @dev Replacing an asset mapping requires a new deployment and a reviewed migration.
    function registerAsset(
        bytes32 assetId,
        address originalToken,
        bytes32 starknetRepresentation,
        uint8 decimals
    ) external onlyOwner whenNotEmergencyPaused {
        if (
            assetId == bytes32(0) || starknetRepresentation == bytes32(0) || decimals > 36
                || assetId != computeAssetId(originalToken)
                || (originalToken != address(0) && originalToken.code.length == 0)
        ) revert InvalidAsset();
        if (assets[assetId].registered) revert AssetAlreadyRegistered(assetId);
        if (assetIdForToken[originalToken] != bytes32(0)) revert InvalidAsset();
        if (assetIdForRepresentation[starknetRepresentation] != bytes32(0)) revert InvalidAsset();

        assets[assetId] = AssetConfig({
            originalToken: originalToken,
            starknetRepresentation: starknetRepresentation,
            decimals: decimals,
            enabled: true,
            registered: true
        });
        assetIdForToken[originalToken] = assetId;
        assetIdForRepresentation[starknetRepresentation] = assetId;
        emit AssetRegistered(assetId, originalToken, starknetRepresentation, decimals);
    }

    /// @notice Derive the same canonical source-asset identity used by the market registry.
    function computeAssetId(address originalToken) public view returns (bytes32) {
        return keccak256(abi.encode(ASSET_ID_DOMAIN, block.chainid, originalToken));
    }

    /// @notice Disable new deposits for an asset without changing its backing or release mapping.
    function setAssetEnabled(bytes32 assetId, bool enabled) external onlyOwner whenNotEmergencyPaused {
        if (!assets[assetId].registered) revert UnknownAsset(assetId);
        assets[assetId].enabled = enabled;
        emit AssetDepositStatusChanged(assetId, enabled);
    }

    /// @notice Set explicit per-window deposit and release caps. A zero cap is not permitted.
    function setAssetRateLimit(
        bytes32 assetId,
        uint128 maxDeposit,
        uint128 maxRelease,
        uint64 windowSeconds
    ) external onlyOwner whenNotEmergencyPaused {
        if (!assets[assetId].registered) revert UnknownAsset(assetId);
        if (maxDeposit == 0 || maxRelease == 0 || windowSeconds == 0) revert InvalidConfiguration();
        rateLimits[assetId] = RateLimit({
            maxDeposit: maxDeposit,
            maxRelease: maxRelease,
            windowSeconds: windowSeconds,
            depositWindowStart: 0,
            releaseWindowStart: 0,
            depositWindowUsed: 0,
            releaseWindowUsed: 0
        });
        emit AssetRateLimitSet(assetId, maxDeposit, maxRelease, windowSeconds);
    }

    function pause() external onlyOwner {
        paused = true;
        emit VaultPaused(msg.sender);
    }

    function unpause() external onlyOwner {
        paused = false;
        emit VaultUnpaused(msg.sender);
    }

    /// @notice LayerZero V2 uses this to determine whether the first packet on a peer path can initialize.
    function allowInitializePath(ILayerZeroEndpointV2Minimal.Origin calldata origin)
        external
        view
        returns (bool)
    {
        return origin.srcEid == destinationEid && origin.sender == starknetPeer && starknetPeer != bytes32(0);
    }

    /// @dev Unordered delivery is used. Application-level claim and message replay checks remain mandatory.
    function nextNonce(uint32, bytes32) external pure returns (uint64) {
        return 0;
    }

    /// @notice Quote the LayerZero native fee for a swap output deposit.
    function quoteDeposit(
        bytes32 depositId,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient,
        bytes calldata options
    ) external view returns (uint256 nativeFee) {
        _validateDeposit(depositId, assetId, amount, starknetRecipient);
        _requireMessagingReady(options);
        ILayerZeroEndpointV2Minimal.MessagingParams memory params = _depositParams(
            depositId,
            assetId,
            amount,
            starknetRecipient,
            options
        );
        ILayerZeroEndpointV2Minimal.MessagingFee memory fee = endpoint.quote(params, address(this));
        if (fee.lzTokenFee != 0) revert UnsupportedLzTokenFee();
        return fee.nativeFee;
    }

    /// @notice Measure and lock swap output, record the backed claim, and enqueue its LayerZero message.
    /// @dev For native ETH, msg.value is amount + quoted messaging fee. For ERC-20, it is the fee only.
    function depositAndSend(
        bytes32 depositId,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient,
        bytes calldata options
    ) external payable onlyRouter nonReentrant whenNotEmergencyPaused returns (bytes32 guid) {
        if (paused) revert Paused();
        _validateDeposit(depositId, assetId, amount, starknetRecipient);
        if (sentDeposit[depositId]) revert DuplicateDeposit(depositId);
        _requireMessagingReady(options);

        AssetConfig memory asset = assets[assetId];
        _consumeRateLimit(assetId, amount, true);

        ILayerZeroEndpointV2Minimal.MessagingParams memory params = _depositParams(
            depositId,
            assetId,
            amount,
            starknetRecipient,
            options
        );
        ILayerZeroEndpointV2Minimal.MessagingFee memory fee = endpoint.quote(params, address(this));
        if (fee.lzTokenFee != 0) revert UnsupportedLzTokenFee();
        uint256 requiredValue = fee.nativeFee + (asset.originalToken == address(0) ? amount : 0);
        if (msg.value != requiredValue) revert IncorrectNativeValue(msg.value, requiredValue);

        if (asset.originalToken != address(0)) {
            uint256 beforeBalance = IERC20CrossChainVault(asset.originalToken).balanceOf(address(this));
            _safeTransferFrom(asset.originalToken, msg.sender, address(this), amount);
            uint256 afterBalance = IERC20CrossChainVault(asset.originalToken).balanceOf(address(this));
            uint256 received = afterBalance >= beforeBalance ? afterBalance - beforeBalance : 0;
            if (received != amount) revert NonExactTokenTransfer(asset.originalToken, amount, received);
        }

        uint256 backing = outstandingBacking[assetId] + amount;
        uint256 actualBalance = _balanceOf(asset.originalToken);
        if (actualBalance < backing) revert InsufficientBacking(assetId, actualBalance, backing);
        outstandingBacking[assetId] = backing;
        sentDeposit[depositId] = true;

        ILayerZeroEndpointV2Minimal.MessagingReceipt memory receipt =
            endpoint.send{value: fee.nativeFee}(params, address(this));
        emit DepositSent(depositId, assetId, starknetRecipient, amount, receipt.guid);
        return receipt.guid;
    }

    /// @notice Quote the return-message fee for a pending swap result or timeout refund.
    /// @dev `amount` is the measured output for settlement, or the original input for refund.
    function quotePrivateSwapMessageFee(bytes32 operationId, uint8 messageKind, uint128 amount)
        external
        view
        returns (uint256 nativeFee)
    {
        PrivateSwapOperation memory operation = privateSwapOperations[operationId];
        if (operation.status == 0) revert PrivateSwapNotFound(operationId);
        if (
            (messageKind == PRIVATE_SWAP_SETTLEMENT_MESSAGE
                && operation.status != PRIVATE_SWAP_STATUS_REQUESTED)
                || (messageKind == PRIVATE_SWAP_REFUND_MESSAGE
                    && operation.status != PRIVATE_SWAP_STATUS_CANCEL_REQUESTED)
                || (messageKind != PRIVATE_SWAP_SETTLEMENT_MESSAGE
                    && messageKind != PRIVATE_SWAP_REFUND_MESSAGE)
        ) revert PrivateSwapNotExecutable(operationId, operation.status);
        if (amount == 0) revert InvalidAmount();

        bytes32 assetId = messageKind == PRIVATE_SWAP_SETTLEMENT_MESSAGE
            ? operation.outputAssetId
            : operation.inputAssetId;
        ILayerZeroEndpointV2Minimal.MessagingParams memory params = _privateSwapResponseParams(
            operationId,
            messageKind,
            assetId,
            amount,
            operation.starknetRecipient,
            sendOptions
        );
        ILayerZeroEndpointV2Minimal.MessagingFee memory fee = endpoint.quote(params, address(this));
        if (fee.lzTokenFee != 0) revert UnsupportedLzTokenFee();
        return fee.nativeFee;
    }

    /// @notice Execute a pending Starknet-originated swap and send measured output settlement.
    /// @dev `msg.value` is `maxReturnFee`, plus `amountIn` only when the input asset is native ETH.
    ///      The operation is atomic: any swap, fee quote, or LayerZero-send failure rolls back the swap.
    function executePrivateSwap(
        bytes32 operationId,
        bytes calldata routeCall,
        uint256 routeValue,
        uint256 maxReturnFee
    )
        external
        payable
        nonReentrant
        whenNotEmergencyPaused
        returns (bytes32 guid, uint128 amountOut)
    {
        if (paused) revert Paused();
        PrivateSwapOperation storage operation = privateSwapOperations[operationId];
        if (operation.status != PRIVATE_SWAP_STATUS_REQUESTED) {
            revert PrivateSwapNotExecutable(operationId, operation.status);
        }
        if (block.timestamp > operation.deadline) {
            revert PrivateSwapExpired(operationId, operation.deadline);
        }
        _requireMessagingReady(sendOptions);

        AssetConfig memory input = assets[operation.inputAssetId];
        AssetConfig memory output = assets[operation.outputAssetId];
        if (!input.registered || !input.enabled || !output.registered || !output.enabled) {
            revert InvalidPrivateSwap();
        }
        uint256 requiredValue =
            maxReturnFee + (input.originalToken == address(0) ? operation.amountIn : 0);
        if (msg.value != requiredValue) revert IncorrectNativeValue(msg.value, requiredValue);

        uint256 oldInputBalance = _balanceOf(input.originalToken);
        if (input.originalToken == address(0)) oldInputBalance -= msg.value;
        uint256 inputBacking = outstandingBacking[operation.inputAssetId];
        if (
            inputBacking < operation.amountIn
                || oldInputBalance < inputBacking
        ) revert InsufficientBacking(
            operation.inputAssetId,
            oldInputBalance < inputBacking ? oldInputBalance : inputBacking,
            operation.amountIn
        );

        uint256 outputBalanceBefore = _balanceOf(output.originalToken);
        if (input.originalToken != address(0)) {
            _safeApprove(input.originalToken, router, 0);
            _safeApprove(input.originalToken, router, operation.amountIn);
        }

        outstandingBacking[operation.inputAssetId] = inputBacking - operation.amountIn;
        _consumeRateLimit(operation.inputAssetId, operation.amountIn, false);

        amountOut = INullpoolsPrivateSwapRouter(router).executeVaultSwap{
            value: input.originalToken == address(0) ? operation.amountIn : 0
        }(
            operationId,
            operation.poolId,
            operation.inputAssetId,
            operation.outputAssetId,
            operation.amountIn,
            operation.minAmountOut,
            operation.deadline,
            operation.routeId,
            routeCall,
            routeValue
        );

        if (input.originalToken != address(0)) _safeApprove(input.originalToken, router, 0);
        uint256 outputBalanceAfter = _balanceOf(output.originalToken);
        uint256 received = outputBalanceAfter >= outputBalanceBefore
            ? outputBalanceAfter - outputBalanceBefore
            : 0;
        if (received != amountOut) {
            revert NonExactTokenTransfer(output.originalToken, amountOut, received);
        }
        if (amountOut < operation.minAmountOut || amountOut == 0) revert InvalidAmount();
        _consumeRateLimit(operation.outputAssetId, amountOut, true);

        uint256 newOutputBacking = outstandingBacking[operation.outputAssetId] + amountOut;
        uint256 outputBalanceExcludingFee = outputBalanceAfter;
        if (output.originalToken == address(0)) outputBalanceExcludingFee -= maxReturnFee;
        if (outputBalanceExcludingFee < newOutputBacking) {
            revert InsufficientBacking(operation.outputAssetId, outputBalanceExcludingFee, newOutputBacking);
        }
        outstandingBacking[operation.outputAssetId] = newOutputBacking;

        operation.status = PRIVATE_SWAP_STATUS_SETTLED;
        guid = _sendPrivateSwapResponse(
            operationId,
            PRIVATE_SWAP_SETTLEMENT_MESSAGE,
            operation.outputAssetId,
            amountOut,
            operation.starknetRecipient,
            maxReturnFee
        );
        emit PrivateSwapSettled(operationId, operation.outputAssetId, amountOut, guid);
    }

    /// @notice Send the backed input back to the Starknet OApp after the authenticated timeout.
    /// @dev The Vault does not release input backing here; the Starknet peer must mint and privately
    ///      credit the refund before considering the operation recovered.
    function processPrivateSwapRefund(bytes32 operationId, uint256 maxReturnFee)
        external
        payable
        nonReentrant
        whenNotEmergencyPaused
        returns (bytes32 guid)
    {
        if (paused) revert Paused();
        PrivateSwapOperation storage operation = privateSwapOperations[operationId];
        if (operation.status != PRIVATE_SWAP_STATUS_CANCEL_REQUESTED) {
            revert PrivateSwapNotExecutable(operationId, operation.status);
        }
        if (block.timestamp < operation.deadline) {
            revert PrivateSwapNotExpired(operationId, operation.deadline);
        }
        _requireMessagingReady(sendOptions);
        if (msg.value != maxReturnFee) revert IncorrectNativeValue(msg.value, maxReturnFee);

        AssetConfig memory input = assets[operation.inputAssetId];
        uint256 backing = outstandingBacking[operation.inputAssetId];
        uint256 actualBalance = _balanceOf(input.originalToken);
        if (input.originalToken == address(0)) actualBalance -= maxReturnFee;
        if (actualBalance < backing) {
            revert InsufficientBacking(operation.inputAssetId, actualBalance, backing);
        }

        operation.status = PRIVATE_SWAP_STATUS_REFUNDED;
        guid = _sendPrivateSwapResponse(
            operationId,
            PRIVATE_SWAP_REFUND_MESSAGE,
            operation.inputAssetId,
            operation.amountIn,
            operation.starknetRecipient,
            maxReturnFee
        );
        emit PrivateSwapRefundSent(operationId, operation.inputAssetId, operation.amountIn, guid);
    }

    /// @notice Receive a Starknet-authorized release message and pay the original Robinhood asset.
    /// @dev The peer must bind `claimId` to a successful STRK20 spend/nullifier and recipient.
    function lzReceive(
        ILayerZeroEndpointV2Minimal.Origin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address,
        bytes calldata
    ) external payable nonReentrant whenNotEmergencyPaused {
        if (msg.sender != address(endpoint)) revert OnlyEndpoint();
        if (msg.value != 0) revert UnexpectedValue(msg.value);
        if (origin.srcEid != destinationEid || origin.sender != starknetPeer || starknetPeer == bytes32(0)) {
            revert OnlyStarknetPeer();
        }
        if (paused) revert Paused();
        if (processedGuid[guid]) revert DuplicateMessage(guid);
        if (message.length < 64) revert InvalidMessage();
        (uint8 headerVersion, uint8 headerKind) = abi.decode(message, (uint8, uint8));
        if (headerVersion != MESSAGE_VERSION) revert InvalidMessage();
        if (
            headerKind == PRIVATE_SWAP_REQUEST_MESSAGE
                || headerKind == PRIVATE_SWAP_CANCEL_MESSAGE
        ) {
            _receivePrivateSwapMessage(guid, message, headerKind);
            return;
        }
        if (headerKind != RELEASE_MESSAGE) revert InvalidMessage();

        (
            uint8 version,
            uint8 kind,
            bytes32 claimId,
            uint32 messageSourceEid,
            uint32 messageDestinationEid,
            uint256 destinationChainId,
            bytes32 assetId,
            bytes32 representation,
            uint128 amount,
            bytes32 recipientWord,
            bytes32 requestNonce
        ) = abi.decode(
            message,
            (uint8, uint8, bytes32, uint32, uint32, uint256, bytes32, bytes32, uint128, bytes32, bytes32)
        );

        if (
            version != MESSAGE_VERSION || kind != RELEASE_MESSAGE || messageSourceEid != destinationEid
                || messageDestinationEid != sourceEid || destinationChainId != block.chainid
                || claimId == bytes32(0) || amount == 0 || requestNonce == bytes32(0)
        ) revert InvalidMessage();
        bytes32 expectedClaimId = keccak256(
            abi.encode(
                keccak256("NULLPOOLS_RELEASE_V1"),
                messageSourceEid,
                messageDestinationEid,
                destinationChainId,
                assetId,
                representation,
                amount,
                recipientWord,
                requestNonce
            )
        );
        if (claimId != expectedClaimId) revert InvalidMessage();
        if (consumedClaim[claimId]) revert DuplicateClaim(claimId);
        if (consumedReleaseNonce[requestNonce]) revert DuplicateClaim(requestNonce);

        AssetConfig memory asset = assets[assetId];
        if (!asset.registered) revert UnknownAsset(assetId);
        if (asset.starknetRepresentation != representation) revert InvalidMessage();
        address recipient = _decodeAddress(recipientWord);

        uint256 backing = outstandingBacking[assetId];
        uint256 actualBalance = _balanceOf(asset.originalToken);
        if (amount > backing || actualBalance < backing) {
            revert InsufficientBacking(assetId, backing < actualBalance ? backing : actualBalance, amount);
        }
        _consumeRateLimit(assetId, amount, false);

        processedGuid[guid] = true;
        consumedClaim[claimId] = true;
        consumedReleaseNonce[requestNonce] = true;
        outstandingBacking[assetId] = backing - amount;
        _transferExact(asset.originalToken, recipient, amount);

        emit AssetReleased(claimId, assetId, recipient, amount, guid);
    }

    function _validateDeposit(
        bytes32 depositId,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient
    )
        private
        view
    {
        if (depositId == bytes32(0)) revert InvalidIdentifier();
        if (starknetRecipient == bytes32(0) || uint256(starknetRecipient) >> 251 != 0) {
            revert InvalidRemoteRecipient();
        }
        if (amount == 0) revert InvalidAmount();
        AssetConfig memory asset = assets[assetId];
        if (!asset.registered) revert UnknownAsset(assetId);
        if (!asset.enabled) revert AssetDisabled(assetId);
    }

    function _requireMessagingReady(bytes memory options) private view {
        if (starknetPeer == bytes32(0)) revert InvalidPeer();
        if (sendOptionsHash == bytes32(0) || keccak256(options) != sendOptionsHash) {
            revert InvalidOptions();
        }
    }

    function _depositParams(
        bytes32 depositId,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient,
        bytes calldata options
    ) private view returns (ILayerZeroEndpointV2Minimal.MessagingParams memory params) {
        AssetConfig memory asset = assets[assetId];
        bytes memory message = abi.encode(
            MESSAGE_VERSION,
            DEPOSIT_MESSAGE,
            depositId,
            block.chainid,
            sourceEid,
            destinationEid,
            assetId,
            asset.originalToken,
            asset.starknetRepresentation,
            amount,
            starknetRecipient
        );
        return ILayerZeroEndpointV2Minimal.MessagingParams({
            dstEid: destinationEid,
            receiver: starknetPeer,
            message: message,
            options: options,
            payInLzToken: false
        });
    }

    function _privateSwapResponseParams(
        bytes32 operationId,
        uint8 messageKind,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient,
        bytes memory options
    ) private view returns (ILayerZeroEndpointV2Minimal.MessagingParams memory params) {
        AssetConfig memory asset = assets[assetId];
        bytes memory message = abi.encode(
            MESSAGE_VERSION,
            messageKind,
            operationId,
            block.chainid,
            sourceEid,
            destinationEid,
            assetId,
            asset.originalToken,
            asset.starknetRepresentation,
            amount,
            starknetRecipient
        );
        return ILayerZeroEndpointV2Minimal.MessagingParams({
            dstEid: destinationEid,
            receiver: starknetPeer,
            message: message,
            options: options,
            payInLzToken: false
        });
    }

    function _receivePrivateSwapMessage(bytes32 guid, bytes calldata message, uint8 expectedKind)
        private
    {
        if (message.length != 16 * 32) revert InvalidMessage();
        (
            uint8 version,
            uint8 kind,
            bytes32 operationId,
            uint32 messageSourceEid,
            uint32 messageDestinationEid,
            uint256 starknetChainId,
            bytes32 inputAssetId,
            bytes32 outputAssetId,
            bytes32 inputRepresentation,
            bytes32 outputRepresentation,
            uint128 amountIn,
            uint128 minAmountOut,
            bytes32 starknetRecipient,
            bytes32 poolId,
            bytes32 routeId,
            uint64 deadline
        ) = abi.decode(
            message,
            (
                uint8,
                uint8,
                bytes32,
                uint32,
                uint32,
                uint256,
                bytes32,
                bytes32,
                bytes32,
                bytes32,
                uint128,
                uint128,
                bytes32,
                bytes32,
                bytes32,
                uint64
            )
        );

        if (
            version != MESSAGE_VERSION || kind != expectedKind
                || (kind != PRIVATE_SWAP_REQUEST_MESSAGE && kind != PRIVATE_SWAP_CANCEL_MESSAGE)
                || messageSourceEid != destinationEid || messageDestinationEid != sourceEid
                || starknetChainId != STARKNET_MAINNET_CHAIN_ID || operationId == bytes32(0)
                || inputAssetId == outputAssetId || amountIn == 0 || minAmountOut == 0
                || starknetRecipient == bytes32(0) || uint256(starknetRecipient) >> 251 != 0
                || poolId == bytes32(0) || deadline == 0
                || (routeId != bytes32(0) && routeId != KYBER_ROUTE_ID && routeId != MATCHA_ROUTE_ID)
        ) revert InvalidPrivateSwap();

        AssetConfig memory input = assets[inputAssetId];
        AssetConfig memory output = assets[outputAssetId];
        if (
            !input.registered || !input.enabled || !output.registered || !output.enabled
                || input.starknetRepresentation != inputRepresentation
                || output.starknetRepresentation != outputRepresentation
        ) revert InvalidPrivateSwap();

        bytes32 requestHash = keccak256(
            abi.encode(
                messageSourceEid,
                messageDestinationEid,
                starknetChainId,
                inputAssetId,
                outputAssetId,
                inputRepresentation,
                outputRepresentation,
                amountIn,
                minAmountOut,
                starknetRecipient,
                poolId,
                routeId,
                deadline
            )
        );
        PrivateSwapOperation storage operation = privateSwapOperations[operationId];
        if (operation.status == 0) {
            if (
                sentDeposit[operationId] || consumedClaim[operationId]
                    || consumedReleaseNonce[operationId]
            ) revert PrivateSwapConflict(operationId);
            operation.inputAssetId = inputAssetId;
            operation.outputAssetId = outputAssetId;
            operation.inputRepresentation = inputRepresentation;
            operation.outputRepresentation = outputRepresentation;
            operation.amountIn = amountIn;
            operation.minAmountOut = minAmountOut;
            operation.starknetRecipient = starknetRecipient;
            operation.poolId = poolId;
            operation.routeId = routeId;
            operation.deadline = deadline;
            operation.requestHash = requestHash;
            operation.status = kind == PRIVATE_SWAP_CANCEL_MESSAGE || block.timestamp > deadline
                ? PRIVATE_SWAP_STATUS_CANCEL_REQUESTED
                : PRIVATE_SWAP_STATUS_REQUESTED;
            emit PrivateSwapRequestReceived(
                operationId,
                poolId,
                inputAssetId,
                outputAssetId,
                starknetRecipient,
                amountIn,
                minAmountOut,
                routeId,
                deadline
            );
            if (operation.status == PRIVATE_SWAP_STATUS_CANCEL_REQUESTED) {
                emit PrivateSwapCancellationReceived(operationId, guid);
            }
        } else {
            if (operation.requestHash != requestHash) revert PrivateSwapConflict(operationId);
            if (
                kind == PRIVATE_SWAP_CANCEL_MESSAGE
                    && operation.status == PRIVATE_SWAP_STATUS_REQUESTED
            ) {
                operation.status = PRIVATE_SWAP_STATUS_CANCEL_REQUESTED;
                emit PrivateSwapCancellationReceived(operationId, guid);
            }
        }
        processedGuid[guid] = true;
    }

    function _sendPrivateSwapResponse(
        bytes32 operationId,
        uint8 messageKind,
        bytes32 assetId,
        uint128 amount,
        bytes32 starknetRecipient,
        uint256 maxReturnFee
    ) private returns (bytes32 guid) {
        ILayerZeroEndpointV2Minimal.MessagingParams memory params = _privateSwapResponseParams(
            operationId,
            messageKind,
            assetId,
            amount,
            starknetRecipient,
            sendOptions
        );
        ILayerZeroEndpointV2Minimal.MessagingFee memory fee = endpoint.quote(params, address(this));
        if (fee.lzTokenFee != 0) revert UnsupportedLzTokenFee();
        if (fee.nativeFee > maxReturnFee) {
            revert IncorrectNativeValue(maxReturnFee, fee.nativeFee);
        }
        ILayerZeroEndpointV2Minimal.MessagingReceipt memory receipt =
            endpoint.send{value: fee.nativeFee}(params, address(this));
        uint256 surplus = maxReturnFee - fee.nativeFee;
        if (surplus != 0) {
            (bool refunded,) = payable(msg.sender).call{value: surplus}("");
            if (!refunded) revert TokenTransferFailed(address(0));
        }
        return receipt.guid;
    }

    function _consumeRateLimit(bytes32 assetId, uint128 amount, bool isDeposit) private {
        RateLimit storage limit = rateLimits[assetId];
        if (limit.windowSeconds == 0) revert RateLimitExceeded(assetId);

        if (isDeposit) {
            if (limit.depositWindowStart == 0 || block.timestamp >= limit.depositWindowStart + limit.windowSeconds) {
                limit.depositWindowStart = uint64(block.timestamp);
                limit.depositWindowUsed = 0;
            }
            uint256 depositNextUsed = uint256(limit.depositWindowUsed) + amount;
            if (depositNextUsed > limit.maxDeposit) revert RateLimitExceeded(assetId);
            limit.depositWindowUsed = uint128(depositNextUsed);
            return;
        }

        if (limit.releaseWindowStart == 0 || block.timestamp >= limit.releaseWindowStart + limit.windowSeconds) {
            limit.releaseWindowStart = uint64(block.timestamp);
            limit.releaseWindowUsed = 0;
        }
        uint256 releaseNextUsed = uint256(limit.releaseWindowUsed) + amount;
        if (releaseNextUsed > limit.maxRelease) revert RateLimitExceeded(assetId);
        limit.releaseWindowUsed = uint128(releaseNextUsed);
    }

    function _decodeAddress(bytes32 recipientWord) private pure returns (address recipient) {
        if (uint256(recipientWord) >> 160 != 0) revert InvalidRecipient();
        recipient = address(uint160(uint256(recipientWord)));
        if (recipient == address(0)) revert InvalidRecipient();
    }

    function _balanceOf(address token) private view returns (uint256) {
        return token == address(0)
            ? address(this).balance
            : IERC20CrossChainVault(token).balanceOf(address(this));
    }

    function _protectedNativeBalance() internal view override returns (uint256) {
        return outstandingBacking[assetIdForToken[address(0)]];
    }

    function _protectedERC20Balance(address token) internal view override returns (uint256) {
        return outstandingBacking[assetIdForToken[token]];
    }

    function _safeTransferFrom(address token, address sender, address recipient, uint256 amount) private {
        (bool success, bytes memory result) = token.call(
            abi.encodeWithSelector(IERC20CrossChainVault.transferFrom.selector, sender, recipient, amount)
        );
        if (!success || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TokenTransferFailed(token);
        }
    }

    function _safeApprove(address token, address spender, uint256 amount) private {
        (bool success, bytes memory result) = token.call(
            abi.encodeWithSelector(IERC20CrossChainVault.approve.selector, spender, amount)
        );
        if (!success || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TokenTransferFailed(token);
        }
    }

    function _transferExact(address token, address recipient, uint256 amount) private {
        if (token == address(0)) {
            (bool successNative,) = recipient.call{value: amount}("");
            if (!successNative) revert TokenTransferFailed(address(0));
            return;
        }
        uint256 beforeBalance = IERC20CrossChainVault(token).balanceOf(recipient);
        (bool successToken, bytes memory result) =
            token.call(abi.encodeWithSelector(IERC20CrossChainVault.transfer.selector, recipient, amount));
        if (!successToken || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TokenTransferFailed(token);
        }
        uint256 afterBalance = IERC20CrossChainVault(token).balanceOf(recipient);
        uint256 received = afterBalance >= beforeBalance ? afterBalance - beforeBalance : 0;
        if (received != amount) revert NonExactTokenTransfer(token, amount, received);
    }
}
