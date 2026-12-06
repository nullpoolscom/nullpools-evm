// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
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

interface IForkPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IForkPositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function nextTokenId() external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IRobinhoodV4Quoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);

    function quoteExactOutputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountIn, uint256 gasEstimate);
}

contract ForkTestToken {
    string public name;
    string public symbol;
    mapping(address account => uint256 balance) public balanceOf;
    mapping(address owner => mapping(address spender => uint256 amount)) public allowance;

    constructor(string memory name_) {
        name = name_;
        symbol = "FORK";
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
        require(balanceOf[sender] >= amount, "balance");
        balanceOf[sender] -= amount;
        balanceOf[recipient] += amount;
    }
}

contract ForkExternalRouteMock {
    function swapTokenForToken(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) external {
        ForkTestToken(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        ForkTestToken(tokenOut).transfer(msg.sender, amountOut);
    }

    function swapNativeForToken(address tokenOut, uint256 amountOut) external payable {
        require(msg.value > 0, "native input");
        ForkTestToken(tokenOut).transfer(msg.sender, amountOut);
    }
}

contract ForkMockLayerZeroEndpoint is ILayerZeroEndpointV2Minimal {
    uint256 public nativeFee;
    bytes public lastMessage;
    bytes public lastOptions;
    bytes32 public lastReceiver;
    uint32 public lastDstEid;
    uint64 public nonce;
    address public delegate;

    function setDelegate(address delegate_) external {
        delegate = delegate_;
    }

    function setNativeFee(uint256 amount) external {
        nativeFee = amount;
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
        require(msg.value == nativeFee, "fee mismatch");
        lastMessage = params.message;
        lastOptions = params.options;
        lastReceiver = params.receiver;
        lastDstEid = params.dstEid;
        nonce += 1;
        bytes32 guid = keccak256(abi.encode(address(this), nonce, params.message));
        return MessagingReceipt({
            guid: guid,
            nonce: nonce,
            fee: MessagingFee({nativeFee: nativeFee, lzTokenFee: 0})
        });
    }
}

contract NullpoolsProtocolForkTest is PriceAttestationTestBase {
    using PoolIdLibrary for PoolKey;

    address private constant POOL_MANAGER_ADDRESS = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address private constant POSITION_MANAGER_ADDRESS = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    address private constant PERMIT2_ADDRESS = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address private constant QUOTER_ADDRESS = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
    address private constant STATE_VIEW_ADDRESS = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address private constant ROBINHOOD_LZ_ENDPOINT = 0x6F475642a6e85809B1c36Fa62763669b1b48DD5B;
    address private constant TREASURY = address(0xBEEF);
    bytes32 private constant STARKNET_PEER = bytes32(uint256(0x123456));
    bytes private constant TEST_LZ_OPTIONS = hex"010203";

    IPoolManager private poolManager;
    NullpoolsMarketRegistry private registry;
    NullpoolsFeeDistributor private feeDistributor;
    NullpoolsHook private hook;
    NullpoolsRouter private router;
    NullpoolsCrossChainVault private crossChainVault;
    ForkMockLayerZeroEndpoint private layerZeroEndpoint;
    NullpoolsFactory private factory;
    ForkTestToken private token0;
    ForkTestToken private token1;
    PoolKey private key;
    bytes32 private poolId;
    bytes32 private token0AssetId;
    bytes32 private token1AssetId;
    uint256 private positionTokenId;

    function setUp() public {
        vm.createSelectFork("robinhood");
        vm.deal(address(this), 5 ether);
        poolManager = IPoolManager(POOL_MANAGER_ADDRESS);
        registry = UpgradeableTestDeploy.registry(address(this), address(this));
        feeDistributor = UpgradeableTestDeploy.feeDistributor(
            address(this), address(this), POOL_MANAGER_ADDRESS, TREASURY
        );
        router = UpgradeableTestDeploy.router(address(this), address(this), poolManager, registry);
        vm.etch(ROBINHOOD_LZ_ENDPOINT, type(ForkMockLayerZeroEndpoint).runtimeCode);
        layerZeroEndpoint = ForkMockLayerZeroEndpoint(payable(ROBINHOOD_LZ_ENDPOINT));
        layerZeroEndpoint.setNativeFee(7e12);
        crossChainVault = UpgradeableTestDeploy.crossChainVault(
            address(this),
            ILayerZeroEndpointV2Minimal(ROBINHOOD_LZ_ENDPOINT),
            address(this),
            30416,
            30500
        );
        crossChainVault.setRouter(address(router));
        crossChainVault.setStarknetPeer(STARKNET_PEER);
        crossChainVault.setSendOptions(TEST_LZ_OPTIONS);
        router.configureCrossChainVault(crossChainVault);
        router.registerStarknetRecipient(bytes32(uint256(0x234567)));

        NullpoolsHookDeployer hookDeployer = UpgradeableTestDeploy.hookDeployer(address(this));
        (bytes32 salt,) = hookDeployer.findSalt(
            address(this),
            poolManager,
            registry,
            feeDistributor,
            QUOTER_ADDRESS,
            address(this)
        );
        hook = hookDeployer.deployHook(
            salt,
            address(this),
            poolManager,
            registry,
            feeDistributor,
            QUOTER_ADDRESS,
            address(this)
        );
        factory = UpgradeableTestDeploy.factory(
            address(this),
            poolManager,
            registry,
            hook,
            IUniswapV4StateView(STATE_VIEW_ADDRESS),
            payable(TREASURY)
        );

        registry.configureFactory(address(factory));
        feeDistributor.configureHook(address(hook));
        feeDistributor.configureRouter(address(router));
        router.configureHook(hook);
        hook.configureProtocol(address(factory), address(router));

        token0 = new ForkTestToken("Fork token A");
        token1 = new ForkTestToken("Fork token B");
        if (address(token0) > address(token1)) {
            (token0, token1) = (token1, token0);
        }
        token0AssetId = crossChainVault.computeAssetId(address(token0));
        token1AssetId = crossChainVault.computeAssetId(address(token1));
        crossChainVault.registerAsset(token0AssetId, address(token0), bytes32(uint256(0x1001)), 18);
        crossChainVault.registerAsset(token1AssetId, address(token1), bytes32(uint256(0x1002)), 18);
        crossChainVault.setAssetRateLimit(token0AssetId, 1e24, 1e24, 1 days);
        crossChainVault.setAssetRateLimit(token1AssetId, 1e24, 1e24, 1 days);

        poolId = _createPoolAtPrice(
            factory,
            Currency.wrap(address(token0)),
            Currency.wrap(address(token1)),
            3_000,
            60,
            uint160(1 << 96)
        );
        NullpoolsMarketRegistry.Market memory market = registry.getMarket(poolId);
        key = PoolKey({
            currency0: Currency.wrap(market.currency0),
            currency1: Currency.wrap(market.currency1),
            fee: market.poolFee,
            tickSpacing: market.tickSpacing,
            hooks: IHooks(market.hook)
        });

        token0.mint(address(this), 1e24);
        token1.mint(address(this), 1e24);
        token0.approve(PERMIT2_ADDRESS, 1e24);
        token1.approve(PERMIT2_ADDRESS, 1e24);
        IForkPermit2(PERMIT2_ADDRESS).approve(
            address(token0),
            POSITION_MANAGER_ADDRESS,
            uint160(1e24),
            uint48(block.timestamp + 1 days)
        );
        IForkPermit2(PERMIT2_ADDRESS).approve(
            address(token1),
            POSITION_MANAGER_ADDRESS,
            uint160(1e24),
            uint48(block.timestamp + 1 days)
        );

        IForkPositionManager positionManager = IForkPositionManager(POSITION_MANAGER_ADDRESS);
        positionTokenId = positionManager.nextTokenId();
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            key,
            int24(-887_220),
            int24(887_220),
            uint256(1e18),
            uint128(1e24),
            uint128(1e24),
            address(this),
            bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        positionManager.modifyLiquidities(abi.encode(hex"020d", params), block.timestamp + 60);
        assertEq(positionManager.ownerOf(positionTokenId), address(this));
        factory.activateMarket(poolId);
    }

    function testExactInputExecutesAndDistributesOnePercentFeeAcrossCreatorLpAndTreasury() public {
        uint128 grossInput = 1e15;
        Currency inputCurrency = key.currency0;
        Currency outputCurrency = key.currency1;
        ForkTestToken(Currency.unwrap(inputCurrency)).mint(address(this), grossInput);
        ForkTestToken(Currency.unwrap(inputCurrency)).approve(address(router), grossInput);
        uint256 outputBefore = ForkTestToken(Currency.unwrap(outputCurrency)).balanceOf(address(crossChainVault));

        (uint256 quotedOutput,) = IRobinhoodV4Quoter(QUOTER_ADDRESS).quoteExactInputSingle(
            IRobinhoodV4Quoter.QuoteExactSingleParams({
                poolKey: key,
                zeroForOne: true,
                exactAmount: grossInput,
                hookData: bytes("")
            })
        );
        (bytes32 depositId, uint128 output) = router.swapExactInputAndDeposit{value: 7e12}(
            key,
            true,
            grossInput,
            1,
            block.timestamp + 60,
            token1AssetId,
            bytes32(uint256(0x234567)),
            7e12
        );

        assertGt(output, 0);
        assertEq(output, quotedOutput);
        assertEq(
            ForkTestToken(Currency.unwrap(outputCurrency)).balanceOf(address(crossChainVault)) - outputBefore,
            output
        );
        assertEq(crossChainVault.outstandingBacking(token1AssetId), output);
        assertTrue(crossChainVault.sentDeposit(depositId));
        assertEq(feeDistributor.totalLiability(Currency.unwrap(inputCurrency)), 0);
        assertGt(feeDistributor.totalLiability(Currency.unwrap(outputCurrency)), 0);
        assertGt(
            feeDistributor.creatorAccrued(
                PoolId.unwrap(key.toId()), Currency.unwrap(outputCurrency), address(this)
            ),
            0
        );
        assertGt(feeDistributor.treasuryAccrued(Currency.unwrap(outputCurrency)), 0);
    }

    function testExactInputDepositsMeasuredOutputForStarknetRecipient() public {
        uint128 amountIn = 1e15;
        bytes32 starknetRecipient = bytes32(uint256(0x234567));
        token0.mint(address(this), amountIn);
        token0.approve(address(router), amountIn);

        (bytes32 depositId, uint128 amountOut) = router.swapExactInputAndDeposit{value: 7e12}(
            key,
            true,
            amountIn,
            1,
            block.timestamp + 60,
            token1AssetId,
            starknetRecipient,
            7e12
        );

        assertGt(amountOut, 0);
        assertEq(ForkTestToken(address(token1)).balanceOf(address(crossChainVault)), amountOut);
        assertEq(crossChainVault.outstandingBacking(token1AssetId), amountOut);
        assertTrue(crossChainVault.sentDeposit(depositId));
        assertEq(layerZeroEndpoint.lastDstEid(), 30500);
        assertEq(layerZeroEndpoint.lastReceiver(), STARKNET_PEER);
        assertEq(layerZeroEndpoint.lastOptions(), TEST_LZ_OPTIONS);

        (
            uint8 version,
            uint8 kind,
            bytes32 sentDepositId,
            uint256 sourceChain,
            uint32 sourceEid,
            uint32 destinationEid,
            bytes32 sentAssetId,
            address originalToken,
            bytes32 representation,
            uint128 sentAmount,
            bytes32 sentRecipient
        ) = abi.decode(
            layerZeroEndpoint.lastMessage(),
            (uint8, uint8, bytes32, uint256, uint32, uint32, bytes32, address, bytes32, uint128, bytes32)
        );
        assertEq(version, crossChainVault.MESSAGE_VERSION());
        assertEq(kind, crossChainVault.DEPOSIT_MESSAGE());
        assertEq(sentDepositId, depositId);
        assertEq(sourceChain, 4663);
        assertEq(sourceEid, 30416);
        assertEq(destinationEid, 30500);
        assertEq(sentAssetId, token1AssetId);
        assertEq(originalToken, address(token1));
        assertEq(representation, bytes32(uint256(0x1002)));
        assertEq(sentAmount, amountOut);
        assertEq(sentRecipient, starknetRecipient);
        assertEq(router.swapDepositNonce(address(this)), 1);
    }

    function testExactOutputExecutesAndChargesOnePercentOfGrossOutput() public {
        uint128 desiredOutput = 1e14;
        uint128 maximumInput = 1e15;
        Currency inputCurrency = key.currency0;
        Currency outputCurrency = key.currency1;
        ForkTestToken(Currency.unwrap(inputCurrency)).mint(address(this), maximumInput);
        ForkTestToken(Currency.unwrap(inputCurrency)).approve(address(router), maximumInput);
        uint256 inputBefore = ForkTestToken(Currency.unwrap(inputCurrency)).balanceOf(address(this));
        uint256 outputBefore = ForkTestToken(Currency.unwrap(outputCurrency)).balanceOf(address(crossChainVault));

        (uint256 quotedInput,) = IRobinhoodV4Quoter(QUOTER_ADDRESS).quoteExactOutputSingle(
            IRobinhoodV4Quoter.QuoteExactSingleParams({
                poolKey: key,
                zeroForOne: true,
                exactAmount: desiredOutput,
                hookData: bytes("")
            })
        );
        (bytes32 depositId, uint128 actualInput) = router.swapExactOutputAndDeposit{value: 7e12}(
            key,
            true,
            desiredOutput,
            maximumInput,
            block.timestamp + 60,
            token1AssetId,
            bytes32(uint256(0x234567)),
            7e12
        );

        assertEq(actualInput, quotedInput, "exact-output Quoter estimate must match router settlement");
        assertLe(actualInput, maximumInput);
        assertEq(
            inputBefore - ForkTestToken(Currency.unwrap(inputCurrency)).balanceOf(address(this)),
            actualInput,
            "unused maximum input must be refunded"
        );
        assertEq(
            ForkTestToken(Currency.unwrap(outputCurrency)).balanceOf(address(crossChainVault)) - outputBefore,
            desiredOutput
        );
        assertEq(crossChainVault.outstandingBacking(token1AssetId), desiredOutput);
        assertTrue(crossChainVault.sentDeposit(depositId));
        uint256 tax = uint256(desiredOutput) / 99 + (uint256(desiredOutput) % 99 == 0 ? 0 : 1);
        uint256 creatorShare = tax * 50 / 100;
        uint256 lpShare = tax * 30 / 100;
        uint256 treasuryShare = tax - creatorShare - lpShare;
        assertEq(feeDistributor.totalLiability(Currency.unwrap(inputCurrency)), 0);
        assertEq(feeDistributor.totalLiability(Currency.unwrap(outputCurrency)), creatorShare + treasuryShare);
        assertEq(
            feeDistributor.creatorAccrued(PoolId.unwrap(key.toId()), Currency.unwrap(outputCurrency), address(this)),
            creatorShare
        );
        assertEq(feeDistributor.treasuryAccrued(Currency.unwrap(outputCurrency)), treasuryShare);
        assertGt(lpShare, 0);
    }

    function testExactOutputRevertsWhenInputCapIsBelowRequiredAmount() public {
        uint128 desiredOutput = 1e14;
        uint128 maximumInput = 1;
        Currency inputCurrency = key.currency0;
        ForkTestToken(Currency.unwrap(inputCurrency)).mint(address(this), maximumInput);
        ForkTestToken(Currency.unwrap(inputCurrency)).approve(address(router), maximumInput);

        vm.expectPartialRevert(NullpoolsRouter.InputLimitExceeded.selector);
        router.swapExactOutputAndDeposit{value: 7e12}(
            key,
            true,
            desiredOutput,
            maximumInput,
            block.timestamp + 60,
            token1AssetId,
            bytes32(uint256(0x234567)),
            7e12
        );
    }

    function testPoolCannotBeRoutedBeforeLiquidityIsAdded() public {
        ForkTestToken tokenA = new ForkTestToken("Inactive A");
        ForkTestToken tokenB = new ForkTestToken("Inactive B");
        bytes32 inactivePoolId = _createPoolAtPrice(
            factory,
            Currency.wrap(address(tokenA)),
            Currency.wrap(address(tokenB)),
            3_000,
            60,
            uint160(1 << 96)
        );
        NullpoolsMarketRegistry.Market memory market = registry.getMarket(inactivePoolId);
        PoolKey memory inactiveKey = PoolKey({
            currency0: Currency.wrap(market.currency0),
            currency1: Currency.wrap(market.currency1),
            fee: market.poolFee,
            tickSpacing: market.tickSpacing,
            hooks: IHooks(market.hook)
        });

        vm.expectRevert(abi.encodeWithSelector(NullpoolsRouter.MarketNotActive.selector, inactivePoolId));
        router.swapExactInputAndDeposit{value: 7e12}(
            inactiveKey,
            true,
            100,
            1,
            block.timestamp + 60,
            token1AssetId,
            bytes32(uint256(0x234567)),
            7e12
        );
    }

    function testExternalRouteDepositsOutputAndReturnsCrossChainGuid() public {
        ForkExternalRouteMock aggregator = new ForkExternalRouteMock();
        router.configureExternalRoute(router.MATCHA_ROUTE_ID(), address(aggregator), address(aggregator));

        uint256 amountIn = 1e18;
        uint256 routeAmountIn = amountIn;
        uint256 grossAmountOut = 9e17;
        uint256 protocolFee = grossAmountOut / 100 + (grossAmountOut % 100 == 0 ? 0 : 1);
        uint256 amountOut = grossAmountOut - protocolFee;
        uint256 creatorShare = protocolFee * 50 / 100;
        uint256 lpShare = protocolFee * 30 / 100;
        uint256 treasuryShare = protocolFee - creatorShare - lpShare;
        bytes32 recipient = bytes32(uint256(0x765432));
        router.registerStarknetRecipient(recipient);
        token0.approve(address(router), amountIn);
        token1.mint(address(aggregator), grossAmountOut);

        (bytes32 depositId, uint256 depositedAmount) = router.swapExternalAndDeposit{value: 7e12}(
            poolId,
            router.MATCHA_ROUTE_ID(),
            address(token0),
            address(token1),
            amountIn,
            amountOut,
            0,
            block.timestamp + 300,
            abi.encodeCall(
                ForkExternalRouteMock.swapTokenForToken,
                (address(token0), address(token1), routeAmountIn, grossAmountOut)
            ),
            token1AssetId,
            recipient,
            7e12
        );

        assertEq(depositedAmount, amountOut);
        assertTrue(crossChainVault.sentDeposit(depositId));
        assertEq(token1.balanceOf(address(crossChainVault)), amountOut);
        assertEq(crossChainVault.outstandingBacking(token1AssetId), amountOut);
        assertEq(feeDistributor.totalLiability(address(token0)), 0);
        assertEq(feeDistributor.totalLiability(address(token1)), creatorShare + treasuryShare);
        assertEq(feeDistributor.creatorAccrued(poolId, address(token1), address(this)), creatorShare);
        assertEq(feeDistributor.treasuryAccrued(address(token1)), treasuryShare);
        assertGt(lpShare, 0);
    }

    function testExternalNativeInputReservesMessagingFeeAndDepositsTokenOutput() public {
        ForkExternalRouteMock aggregator = new ForkExternalRouteMock();
        router.configureExternalRoute(router.KYBER_ROUTE_ID(), address(aggregator), address(aggregator));
        (bytes32 nativePoolId,) = _createSeededNativeMarket();
        router.registerStarknetRecipient(bytes32(uint256(0x987654)));

        uint256 amountIn = 0.1 ether;
        uint256 routeAmountIn = amountIn;
        uint256 grossAmountOut = 7e17;
        uint256 protocolFee = grossAmountOut / 100 + (grossAmountOut % 100 == 0 ? 0 : 1);
        uint256 amountOut = grossAmountOut - protocolFee;
        uint256 creatorShare = protocolFee * 50 / 100;
        uint256 lpShare = protocolFee * 30 / 100;
        uint256 treasuryShare = protocolFee - creatorShare - lpShare;
        token0.mint(address(aggregator), grossAmountOut);

        (bytes32 depositId, uint256 depositedAmount) = router.swapExternalAndDeposit{value: amountIn + 7e12}(
            nativePoolId,
            router.KYBER_ROUTE_ID(),
            address(0),
            address(token0),
            amountIn,
            amountOut,
            routeAmountIn,
            block.timestamp + 300,
            abi.encodeCall(ForkExternalRouteMock.swapNativeForToken, (address(token0), grossAmountOut)),
            token0AssetId,
            bytes32(uint256(0x987654)),
            7e12
        );

        assertEq(depositedAmount, amountOut);
        assertTrue(crossChainVault.sentDeposit(depositId));
        assertEq(token0.balanceOf(address(crossChainVault)), amountOut);
        assertEq(crossChainVault.outstandingBacking(token0AssetId), amountOut);
        assertEq(address(aggregator).balance, routeAmountIn);
        assertEq(feeDistributor.totalLiability(address(0)), 0);
        assertEq(feeDistributor.totalLiability(address(token0)), creatorShare + treasuryShare);
        assertEq(feeDistributor.creatorAccrued(nativePoolId, address(token0), address(this)), creatorShare);
        assertEq(feeDistributor.treasuryAccrued(address(token0)), treasuryShare);
        assertGt(lpShare, 0);
    }

    function testSwapRejectsRecipientThatDoesNotMatchRegisteredStarknetAccount() public {
        bytes32 mappedRecipient = bytes32(uint256(0x123456));
        bytes32 suppliedRecipient = bytes32(uint256(0x654321));
        router.registerStarknetRecipient(mappedRecipient);

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsRouter.StarknetRecipientMismatch.selector,
                mappedRecipient,
                suppliedRecipient
            )
        );
        router.swapExactInputAndDeposit{value: 7e12}(
            key,
            true,
            1e15,
            1,
            block.timestamp + 60,
            token1AssetId,
            suppliedRecipient,
            7e12
        );
    }

    function _createSeededNativeMarket() private returns (bytes32 nativePoolId, PoolKey memory nativeKey) {
        nativePoolId = _createPoolAtPrice(
            factory,
            Currency.wrap(address(0)),
            Currency.wrap(address(token0)),
            3_000,
            60,
            uint160(1 << 96)
        );
        NullpoolsMarketRegistry.Market memory nativeMarket = registry.getMarket(nativePoolId);
        nativeKey = PoolKey({
            currency0: Currency.wrap(nativeMarket.currency0),
            currency1: Currency.wrap(nativeMarket.currency1),
            fee: nativeMarket.poolFee,
            tickSpacing: nativeMarket.tickSpacing,
            hooks: IHooks(nativeMarket.hook)
        });

        IForkPositionManager positionManager = IForkPositionManager(POSITION_MANAGER_ADDRESS);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            nativeKey,
            int24(-887_220),
            int24(887_220),
            uint256(1e18),
            uint128(1e24),
            uint128(1e24),
            address(this),
            bytes("")
        );
        params[1] = abi.encode(nativeKey.currency0, nativeKey.currency1);
        positionManager.modifyLiquidities{value: 1 ether}(
            abi.encode(hex"020d", params),
            block.timestamp + 60
        );
        factory.activateMarket(nativePoolId);
    }

    function testExternalRouteRejectsUnconfiguredProviders() public {
        bytes32 routeId = router.MATCHA_ROUTE_ID();
        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsRouter.ExternalRouteNotConfigured.selector,
                routeId
            )
        );
        router.swapExternalAndDeposit(
            poolId,
            routeId,
            address(token0),
            address(token1),
            1e18,
            1,
            0,
            block.timestamp + 300,
            bytes(""),
            token1AssetId,
            bytes32(uint256(789)),
            0
        );
    }
}
