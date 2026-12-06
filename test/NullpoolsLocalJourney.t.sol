// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {NullpoolsFactory, IUniswapV4StateView} from "../src/NullpoolsFactory.sol";
import {UpgradeableTestDeploy} from "./UpgradeableTestDeploy.sol";
import {PriceAttestationTestBase} from "./PriceAttestationTestBase.sol";
import {NullpoolsFeeDistributor} from "../src/NullpoolsFeeDistributor.sol";
import {NullpoolsHook} from "../src/NullpoolsHook.sol";
import {NullpoolsHookDeployer} from "../src/NullpoolsHookDeployer.sol";
import {NullpoolsMarketRegistry} from "../src/NullpoolsMarketRegistry.sol";
import {NullpoolsRouter} from "../src/NullpoolsRouter.sol";
import {
    NullpoolsCrossChainVault,
    ILayerZeroEndpointV2Minimal
} from "../src/NullpoolsCrossChainVault.sol";

contract LocalJourneyToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    mapping(address account => uint256 balance) public balanceOf;
    mapping(address owner => mapping(address spender => uint256 amount)) public allowance;

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function mint(address recipient, uint256 amount) external {
        balanceOf[recipient] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        _transfer(msg.sender, recipient, amount);
        return true;
    }

    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool) {
        uint256 approved = allowance[sender][msg.sender];
        require(approved >= amount, "allowance");
        if (approved != type(uint256).max) allowance[sender][msg.sender] = approved - amount;
        _transfer(sender, recipient, amount);
        return true;
    }

    function _transfer(address sender, address recipient, uint256 amount) private {
        require(recipient != address(0) && balanceOf[sender] >= amount, "transfer");
        balanceOf[sender] -= amount;
        balanceOf[recipient] += amount;
    }
}

contract LocalJourneyExternalRouteMock {
    function swapTokenForToken(
        address inputToken,
        address outputToken,
        uint256 amountIn,
        uint256 amountOut
    ) external {
        require(LocalJourneyToken(inputToken).transferFrom(msg.sender, address(this), amountIn));
        require(LocalJourneyToken(outputToken).transfer(msg.sender, amountOut));
    }
}

/// @dev Captures the outbound packet for local EVM-path tests. It does not deliver or authenticate
/// a LayerZero message and must never be treated as cross-chain end-to-end evidence.
contract LocalJourneyLayerZeroEndpoint is ILayerZeroEndpointV2Minimal {
    uint256 public nativeFee = 7e12;
    bytes public lastMessage;
    bytes public lastOptions;
    bytes32 public lastReceiver;
    uint32 public lastDestinationEid;
    uint64 private nonce;
    address public delegate;

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }

    function quote(MessagingParams calldata, address)
        external
        view
        returns (MessagingFee memory fee)
    {
        return MessagingFee({nativeFee: nativeFee, lzTokenFee: 0});
    }

    function send(MessagingParams calldata params, address)
        external
        payable
        returns (MessagingReceipt memory receipt)
    {
        require(msg.value == nativeFee, "messaging fee");
        lastMessage = params.message;
        lastOptions = params.options;
        lastReceiver = params.receiver;
        lastDestinationEid = params.dstEid;
        nonce += 1;
        bytes32 guid = keccak256(abi.encode(address(this), nonce, params.message));
        receipt = MessagingReceipt({
            guid: guid,
            nonce: nonce,
            fee: MessagingFee({nativeFee: nativeFee, lzTokenFee: 0})
        });
    }

    function deliver(
        address receiver,
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message
    ) external {
        NullpoolsCrossChainVault(payable(receiver)).lzReceive(
            origin, guid, message, address(this), ""
        );
    }
}

contract LocalJourneyStateView is IUniswapV4StateView {
    using StateLibrary for IPoolManager;

    IPoolManager private immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity) {
        return manager.getLiquidity(PoolId.wrap(poolId));
    }
}

contract NullpoolsLocalJourneyTest is PriceAttestationTestBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    bytes32 private constant REMOTE_PEER = bytes32(uint256(0x5354524b3230));
    bytes private constant LOCAL_LZ_OPTIONS = hex"010203";
    uint256 private constant STARKNET_MAINNET_CHAIN_ID = 0x534e5f4d41494e;
    uint256 private constant SWAP_AMOUNT = 1e15;
    uint256 private constant MAX_LZ_FEE = 14e12;

    PoolManager private manager;
    NullpoolsMarketRegistry private registry;
    NullpoolsFeeDistributor private feeDistributor;
    NullpoolsRouter private router;
    NullpoolsCrossChainVault private vault;
    NullpoolsFactory private factory;
    LocalJourneyLayerZeroEndpoint private endpoint;
    LocalJourneyToken private token0;
    LocalJourneyToken private token1;
    PoolKey private poolKey;
    bytes32 private poolId;
    bytes32 private inputAssetId;
    bytes32 private outputAssetId;

    receive() external payable {}

    function setUp() public {
        vm.deal(address(this), 10 ether);

        manager = new PoolManager(address(this));
        registry = UpgradeableTestDeploy.registry(address(this), address(this));
        feeDistributor = UpgradeableTestDeploy.feeDistributor(
            address(this), address(this), address(manager), address(0xBEEF)
        );
        router = UpgradeableTestDeploy.router(address(this), address(this), manager, registry);
        endpoint = new LocalJourneyLayerZeroEndpoint();
        vault = UpgradeableTestDeploy.crossChainVault(address(this), endpoint, address(this), 30416, 30500);
        vault.setRouter(address(router));
        vault.setStarknetPeer(REMOTE_PEER);
        vault.setSendOptions(LOCAL_LZ_OPTIONS);
        router.configureCrossChainVault(vault);

        NullpoolsHookDeployer hookDeployer = UpgradeableTestDeploy.hookDeployer(address(this));
        (bytes32 salt,) = hookDeployer.findSalt(
            address(this),
            manager,
            registry,
            feeDistributor,
            address(0xCAFE),
            address(this)
        );
        NullpoolsHook hook = hookDeployer.deployHook(
            salt,
            address(this),
            manager,
            registry,
            feeDistributor,
            address(0xCAFE),
            address(this)
        );
        factory = UpgradeableTestDeploy.factory(
            address(this),
            manager,
            registry,
            hook,
            new LocalJourneyStateView(manager),
            payable(address(0xBEEF))
        );
        registry.configureFactory(address(factory));
        feeDistributor.configureHook(address(hook));
        feeDistributor.configureRouter(address(router));
        router.configureHook(hook);
        hook.configureProtocol(address(factory), address(router));

        token0 = new LocalJourneyToken("Journey Token A", "JTA");
        token1 = new LocalJourneyToken("Journey Token B", "JTB");
        if (address(token0) > address(token1)) {
            (token0, token1) = (token1, token0);
        }

        inputAssetId = vault.computeAssetId(address(token0));
        outputAssetId = vault.computeAssetId(address(token1));
        vault.registerAsset(inputAssetId, address(token0), bytes32(uint256(0x1001)), 18);
        vault.registerAsset(outputAssetId, address(token1), bytes32(uint256(0x1002)), 18);
        vault.setAssetRateLimit(inputAssetId, 1e24, 1e24, 1 days);
        vault.setAssetRateLimit(outputAssetId, 1e24, 1e24, 1 days);

        poolId = _createPoolAtPrice(
            factory,
            Currency.wrap(address(token0)),
            Currency.wrap(address(token1)),
            3_000,
            60,
            uint160(1 << 96)
        );
        NullpoolsMarketRegistry.Market memory market = registry.getMarket(poolId);
        poolKey = PoolKey({
            currency0: Currency.wrap(market.currency0),
            currency1: Currency.wrap(market.currency1),
            fee: market.poolFee,
            tickSpacing: market.tickSpacing,
            hooks: IHooks(market.hook)
        });

        token0.mint(address(this), 1e24);
        token1.mint(address(this), 1e24);
        PoolModifyLiquidityTest liquidityHelper = new PoolModifyLiquidityTest(manager);
        token0.approve(address(liquidityHelper), type(uint256).max);
        token1.approve(address(liquidityHelper), type(uint256).max);
        liquidityHelper.modifyLiquidity(
            poolKey,
            IPoolManager.ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: int256(1e18),
                salt: bytes32(0)
            }),
            bytes("")
        );
        factory.activateMarket(poolId);
    }

    function testCreatePoolSwapAndLockMeasuredOutputInVault() public {
        router.registerStarknetRecipient(bytes32(uint256(0x4242)));
        token0.mint(address(this), SWAP_AMOUNT);
        token0.approve(address(router), SWAP_AMOUNT);
        uint256 vaultBalanceBefore = token1.balanceOf(address(vault));

        (bytes32 depositId, uint128 amountOut) = router.swapExactInputAndDeposit{
            value: MAX_LZ_FEE
        }(
            poolKey,
            true,
            uint128(SWAP_AMOUNT),
            1,
            block.timestamp + 60,
            outputAssetId,
            bytes32(uint256(0x4242)),
            MAX_LZ_FEE
        );

        assertTrue(depositId != bytes32(0), "deposit id missing");
        assertGt(amountOut, 0, "swap output missing");
        assertEq(token1.balanceOf(address(vault)) - vaultBalanceBefore, amountOut);
        assertEq(vault.outstandingBacking(outputAssetId), amountOut);
        assertTrue(endpoint.lastMessage().length > 0, "outbound packet missing");
        assertEq(endpoint.lastDestinationEid(), 30500);
        assertEq(endpoint.lastReceiver(), REMOTE_PEER);
        bytes32 activePoolId = PoolId.unwrap(poolKey.toId());
        assertEq(feeDistributor.totalLiability(address(token0)), 0, "fee must not be charged on input");
        assertGt(feeDistributor.totalLiability(address(token1)), 0, "output fee was not accounted");
        assertGt(
            feeDistributor.creatorAccrued(activePoolId, address(token1), address(this)),
            0,
            "creator output share missing"
        );
        assertGt(feeDistributor.treasuryAccrued(address(token1)), 0, "treasury output share missing");
        assertEq(address(0xBEEF).balance, factory.CREATION_FEE());
        assertEq(
            address(this).balance,
            10 ether - factory.CREATION_FEE() - endpoint.nativeFee()
        );
    }

    function testDirectDepositUsesRegisteredStarknetRecipientAndRecordsBacking() public {
        bytes32 recipient = bytes32(uint256(0x4242));
        uint128 amount = 5e17;
        router.registerStarknetRecipient(recipient);
        token1.mint(address(this), amount);
        token1.approve(address(router), amount);

        (bytes32 depositId, bytes32 guid) = router.depositToVault{value: MAX_LZ_FEE}(
            address(token1),
            amount,
            outputAssetId,
            MAX_LZ_FEE
        );

        assertTrue(depositId != bytes32(0), "deposit id missing");
        assertTrue(guid != bytes32(0), "LayerZero guid missing");
        assertEq(token1.balanceOf(address(vault)), amount, "vault did not receive exact deposit");
        assertEq(vault.outstandingBacking(outputAssetId), amount, "backing not recorded");
        assertTrue(vault.sentDeposit(depositId), "deposit message not recorded");
        assertEq(router.starknetRecipientForWallet(address(this)), recipient);

        (
            ,
            ,
            bytes32 sentDepositId,
            ,
            ,
            ,
            ,
            ,
            ,
            uint128 sentAmount,
            bytes32 sentRecipient
        ) = abi.decode(
            endpoint.lastMessage(),
            (uint8, uint8, bytes32, uint256, uint32, uint32, bytes32, address, bytes32, uint128, bytes32)
        );
        assertEq(sentDepositId, depositId);
        assertEq(sentAmount, amount);
        assertEq(sentRecipient, recipient);
    }

    function testAuthenticatedPrivateSwapExecutesAndReturnsMeasuredOutput() public {
        bytes32 recipient = bytes32(uint256(0x4242));
        bytes32 operationId = keccak256("private-swap-success");
        uint64 deadline = uint64(block.timestamp + 60);
        router.registerStarknetRecipient(recipient);
        token0.mint(address(this), SWAP_AMOUNT);
        token0.approve(address(router), SWAP_AMOUNT);

        router.depositToVault{value: MAX_LZ_FEE}(
            address(token0), uint128(SWAP_AMOUNT), inputAssetId, MAX_LZ_FEE
        );
        assertEq(vault.outstandingBacking(inputAssetId), SWAP_AMOUNT);

        bytes memory request = _privateSwapMessage(
            vault.PRIVATE_SWAP_REQUEST_MESSAGE(),
            operationId,
            inputAssetId,
            outputAssetId,
            bytes32(uint256(0x1001)),
            bytes32(uint256(0x1002)),
            uint128(SWAP_AMOUNT),
            1,
            recipient,
            bytes32(0),
            deadline
        );
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: 30500,
            sender: REMOTE_PEER,
            nonce: 1
        });
        bytes32 requestGuid = keccak256("private-swap-request");
        endpoint.deliver(address(vault), origin, requestGuid, request);
        assertTrue(vault.processedGuid(requestGuid));

        // The authenticated operation is idempotent across separate LayerZero GUIDs.
        bytes32 retryGuid = keccak256("private-swap-request-retry");
        endpoint.deliver(address(vault), origin, retryGuid, request);
        assertTrue(vault.processedGuid(retryGuid));

        uint256 outputBefore = token1.balanceOf(address(vault));
        (bytes32 settlementGuid, uint128 amountOut) = vault.executePrivateSwap{
            value: MAX_LZ_FEE
        }(operationId, bytes(""), 0, MAX_LZ_FEE);

        assertGt(amountOut, 0);
        assertEq(token1.balanceOf(address(vault)) - outputBefore, amountOut);
        assertEq(vault.outstandingBacking(inputAssetId), 0);
        assertEq(vault.outstandingBacking(outputAssetId), amountOut);
        assertTrue(settlementGuid != bytes32(0));
        assertEq(endpoint.lastDestinationEid(), 30500);

        (
            uint8 version,
            uint8 kind,
            bytes32 settledOperationId,
            uint256 sourceChainId,
            uint32 sourceEid,
            uint32 destinationEid,
            bytes32 settledAssetId,
            address sourceToken,
            bytes32 representation,
            uint128 settledAmount,
            bytes32 settledRecipient
        ) = abi.decode(
            endpoint.lastMessage(),
            (uint8, uint8, bytes32, uint256, uint32, uint32, bytes32, address, bytes32, uint128, bytes32)
        );
        assertEq(version, vault.MESSAGE_VERSION());
        assertEq(kind, vault.PRIVATE_SWAP_SETTLEMENT_MESSAGE());
        assertEq(settledOperationId, operationId);
        assertEq(sourceChainId, block.chainid);
        assertEq(sourceEid, 30416);
        assertEq(destinationEid, 30500);
        assertEq(settledAssetId, outputAssetId);
        assertEq(sourceToken, address(token1));
        assertEq(representation, bytes32(uint256(0x1002)));
        assertEq(settledAmount, amountOut);
        assertEq(settledRecipient, recipient);
    }

    function testAuthenticatedPrivateSwapCanUseAllowlistedAggregatorRoute() public {
        LocalJourneyExternalRouteMock aggregator = new LocalJourneyExternalRouteMock();
        router.configureExternalRoute(
            router.MATCHA_ROUTE_ID(), address(aggregator), address(aggregator)
        );
        router.configurePoolRouting(poolId, true, false, true);

        bytes32 recipient = bytes32(uint256(0x4545));
        bytes32 operationId = keccak256("private-swap-aggregator");
        uint64 deadline = uint64(block.timestamp + 60);
        uint256 grossOutput = SWAP_AMOUNT * 2;
        uint256 fee = grossOutput / 100;
        uint256 netOutput = grossOutput - fee;
        router.registerStarknetRecipient(recipient);
        token0.mint(address(this), SWAP_AMOUNT);
        token0.approve(address(router), SWAP_AMOUNT);
        token1.mint(address(aggregator), grossOutput);
        router.depositToVault{value: MAX_LZ_FEE}(
            address(token0), uint128(SWAP_AMOUNT), inputAssetId, MAX_LZ_FEE
        );

        bytes memory request = _privateSwapMessage(
            vault.PRIVATE_SWAP_REQUEST_MESSAGE(),
            operationId,
            inputAssetId,
            outputAssetId,
            bytes32(uint256(0x1001)),
            bytes32(uint256(0x1002)),
            uint128(SWAP_AMOUNT),
            1,
            recipient,
            router.MATCHA_ROUTE_ID(),
            deadline
        );
        endpoint.deliver(
            address(vault),
            ILayerZeroEndpointV2Minimal.Origin({
                srcEid: 30500,
                sender: REMOTE_PEER,
                nonce: 1
            }),
            keccak256("private-swap-aggregator-request"),
            request
        );

        (bytes32 settlementGuid, uint128 amountOut) =
            vault.executePrivateSwap{value: MAX_LZ_FEE}(
                operationId,
                abi.encodeCall(
                    LocalJourneyExternalRouteMock.swapTokenForToken,
                    (address(token0), address(token1), SWAP_AMOUNT, grossOutput)
                ),
                0,
                MAX_LZ_FEE
            );

        uint256 creatorShare = fee * 50 / 100;
        uint256 lpShare = fee * 30 / 100;
        uint256 treasuryShare = fee - creatorShare - lpShare;
        assertTrue(settlementGuid != bytes32(0));
        assertEq(amountOut, netOutput);
        assertEq(vault.outstandingBacking(inputAssetId), 0);
        assertEq(vault.outstandingBacking(outputAssetId), netOutput);
        assertEq(
            feeDistributor.creatorAccrued(poolId, address(token1), address(this)),
            creatorShare
        );
        assertEq(feeDistributor.treasuryAccrued(address(token1)), treasuryShare);
        assertGt(lpShare, 0);
    }

    function testPrivateSwapTimeoutRefundReturnsOriginalBackedInput() public {
        bytes32 recipient = bytes32(uint256(0x4343));
        bytes32 operationId = keccak256("private-swap-timeout");
        uint64 deadline = uint64(block.timestamp + 30);
        router.registerStarknetRecipient(recipient);
        token0.mint(address(this), SWAP_AMOUNT);
        token0.approve(address(router), SWAP_AMOUNT);
        router.depositToVault{value: MAX_LZ_FEE}(
            address(token0), uint128(SWAP_AMOUNT), inputAssetId, MAX_LZ_FEE
        );

        bytes memory request = _privateSwapMessage(
            vault.PRIVATE_SWAP_REQUEST_MESSAGE(),
            operationId,
            inputAssetId,
            outputAssetId,
            bytes32(uint256(0x1001)),
            bytes32(uint256(0x1002)),
            uint128(SWAP_AMOUNT),
            1,
            recipient,
            bytes32(0),
            deadline
        );
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: 30500,
            sender: REMOTE_PEER,
            nonce: 2
        });
        endpoint.deliver(address(vault), origin, keccak256("timeout-request"), request);
        bytes memory cancel = _privateSwapMessage(
            vault.PRIVATE_SWAP_CANCEL_MESSAGE(),
            operationId,
            inputAssetId,
            outputAssetId,
            bytes32(uint256(0x1001)),
            bytes32(uint256(0x1002)),
            uint128(SWAP_AMOUNT),
            1,
            recipient,
            bytes32(0),
            deadline
        );
        endpoint.deliver(address(vault), origin, keccak256("timeout-cancel"), cancel);

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsCrossChainVault.PrivateSwapNotExpired.selector,
                operationId,
                deadline
            )
        );
        vault.processPrivateSwapRefund{value: MAX_LZ_FEE}(operationId, MAX_LZ_FEE);

        vm.warp(deadline);
        bytes32 refundGuid =
            vault.processPrivateSwapRefund{value: MAX_LZ_FEE}(operationId, MAX_LZ_FEE);
        assertTrue(refundGuid != bytes32(0));
        assertEq(vault.outstandingBacking(inputAssetId), SWAP_AMOUNT);
        assertEq(vault.outstandingBacking(outputAssetId), 0);
        (
            ,
            uint8 kind,
            bytes32 refundedOperationId,
            ,
            ,
            ,
            bytes32 refundedAssetId,
            ,
            ,
            uint128 refundedAmount,
            bytes32 refundedRecipient
        ) = abi.decode(
            endpoint.lastMessage(),
            (uint8, uint8, bytes32, uint256, uint32, uint32, bytes32, address, bytes32, uint128, bytes32)
        );
        assertEq(kind, vault.PRIVATE_SWAP_REFUND_MESSAGE());
        assertEq(refundedOperationId, operationId);
        assertEq(refundedAssetId, inputAssetId);
        assertEq(refundedAmount, SWAP_AMOUNT);
        assertEq(refundedRecipient, recipient);
    }

    function testCreatedMarketIsActivatedAfterRealLiquidityExists() public view {
        assertTrue(poolId != bytes32(0), "pool not registered");
        assertTrue(registry.getMarket(poolId).active, "liquidity-backed market not activated");
        assertGt(
            StateLibrary.getLiquidity(IPoolManager(address(manager)), poolKey.toId()),
            0,
            "manager reports no liquidity"
        );
    }

    function _privateSwapMessage(
        uint8 messageKind,
        bytes32 operationId,
        bytes32 inputAsset,
        bytes32 outputAsset,
        bytes32 inputRepresentation,
        bytes32 outputRepresentation,
        uint128 amountIn,
        uint128 minAmountOut,
        bytes32 recipient,
        bytes32 routeId,
        uint64 deadline
    ) private view returns (bytes memory) {
        return abi.encode(
            uint8(1),
            messageKind,
            operationId,
            uint32(30500),
            uint32(30416),
            STARKNET_MAINNET_CHAIN_ID,
            inputAsset,
            outputAsset,
            inputRepresentation,
            outputRepresentation,
            amountIn,
            minAmountOut,
            recipient,
            poolId,
            routeId,
            deadline
        );
    }
}
