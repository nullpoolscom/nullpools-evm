// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {NullpoolsCrossChainVault, ILayerZeroEndpointV2Minimal} from "../src/NullpoolsCrossChainVault.sol";
import {NullpoolsUpgradeable} from "../src/NullpoolsUpgradeable.sol";
import {Test} from "forge-std/Test.sol";
import {UpgradeableTestDeploy} from "./UpgradeableTestDeploy.sol";

contract MockLayerZeroEndpointV2 is ILayerZeroEndpointV2Minimal {
    uint256 public nativeFee = 7e12;
    bytes public lastMessage;
    bytes public lastOptions;
    bytes32 public lastReceiver;
    uint32 public lastDstEid;
    uint64 public nonce;
    address public lastDelegate;
    address public lastDelegateCaller;

    function setNativeFee(uint256 newFee) external {
        nativeFee = newFee;
    }

    function setDelegate(address delegate) external {
        lastDelegate = delegate;
        lastDelegateCaller = msg.sender;
    }

    function quote(MessagingParams calldata params, address)
        external
        view
        returns (MessagingFee memory fee)
    {
        params;
        return MessagingFee({nativeFee: nativeFee, lzTokenFee: 0});
    }

    function send(MessagingParams calldata params, address)
        external
        payable
        returns (MessagingReceipt memory receipt)
    {
        require(msg.value == nativeFee, "fee mismatch");
        require(!params.payInLzToken, "unexpected LZ token fee");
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

    function deliver(
        address receiver,
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message
    ) external {
        NullpoolsCrossChainVault(payable(receiver)).lzReceive(origin, guid, message, address(this), "");
    }
}

contract MockCrossChainToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint16 public feeBps;

    function setFeeBps(uint16 value) external {
        feeBps = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 permitted = allowance[from][msg.sender];
        require(permitted >= amount, "allowance");
        allowance[from][msg.sender] = permitted - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        require(balanceOf[from] >= amount, "balance");
        uint256 fee = amount * feeBps / 10_000;
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
    }
}

contract NullpoolsCrossChainVaultTest is Test {
    uint32 private constant ROBINHOOD_EID = 30416;
    uint32 private constant STARKNET_EID = 30500;
    bytes32 private ASSET_ID;
    bytes32 private constant STARKNET_RECIPIENT = bytes32(uint256(123));
    bytes32 private constant REMOTE_PEER = bytes32(uint256(789));
    bytes32 private constant REMOTE_TOKEN = bytes32(uint256(321));
    bytes private constant TEST_OPTIONS = hex"010203";

    MockLayerZeroEndpointV2 private endpoint;
    MockCrossChainToken private token;
    NullpoolsCrossChainVault private vault;

    function setUp() public {
        vm.deal(address(this), 100 ether);

        endpoint = new MockLayerZeroEndpointV2();
        token = new MockCrossChainToken();
        vault = UpgradeableTestDeploy.crossChainVault(
            address(this),
            ILayerZeroEndpointV2Minimal(address(endpoint)),
            address(this),
            ROBINHOOD_EID,
            STARKNET_EID
        );
        ASSET_ID = vault.computeAssetId(address(token));
        vault.setRouter(address(this));
        vault.setStarknetPeer(REMOTE_PEER);
        vault.setSendOptions(TEST_OPTIONS);
        vault.registerAsset(ASSET_ID, address(token), REMOTE_TOKEN, 18);
        vault.setAssetRateLimit(ASSET_ID, 1_000_000 ether, 1_000_000 ether, 1 days);
    }

    function testDepositLocksExactOutputAndQueuesAuthenticatedMessage() public {
        uint128 amount = 25 ether;
        bytes32 depositId = bytes32(uint256(1));
        token.mint(address(this), amount);
        token.approve(address(vault), amount);

        uint256 fee = vault.quoteDeposit(depositId, ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS);
        bytes32 guid = vault.depositAndSend{value: fee}(
            depositId,
            ASSET_ID,
            amount,
            STARKNET_RECIPIENT,
            TEST_OPTIONS
        );

        assertEq(vault.outstandingBacking(ASSET_ID), amount);
        assertEq(token.balanceOf(address(vault)), amount);
        assertTrue(vault.sentDeposit(depositId));
        assertEq(endpoint.lastDstEid(), STARKNET_EID);
        assertEq(endpoint.lastReceiver(), REMOTE_PEER);
        assertEq(endpoint.lastOptions(), hex"010203");
        assertEq(guid, keccak256(abi.encode(address(endpoint), uint64(1), endpoint.lastMessage())));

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
        bytes32 starknetRecipient
        ) = abi.decode(
            endpoint.lastMessage(),
            (uint8, uint8, bytes32, uint256, uint32, uint32, bytes32, address, bytes32, uint128, bytes32)
        );
        assertEq(version, vault.MESSAGE_VERSION());
        assertEq(kind, vault.DEPOSIT_MESSAGE());
        assertEq(sentDepositId, depositId);
        assertEq(sourceChain, block.chainid);
        assertEq(sourceEid, ROBINHOOD_EID);
        assertEq(destinationEid, STARKNET_EID);
        assertEq(sentAssetId, ASSET_ID);
        assertEq(originalToken, address(token));
        assertEq(representation, REMOTE_TOKEN);
        assertEq(sentAmount, amount);
        assertEq(starknetRecipient, STARKNET_RECIPIENT);
    }

    function testOwnerCanSetEndpointDelegateFromVaultAddress() public {
        address delegate = address(0xBEEF);

        vault.setEndpointDelegate(delegate);

        assertEq(endpoint.lastDelegate(), delegate);
        assertEq(endpoint.lastDelegateCaller(), address(vault));
    }

    function testNonOwnerCannotSetEndpointDelegate() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsCrossChainVault.NotOwner.selector);
        vault.setEndpointDelegate(address(0xBEEF));
    }

    function testEmergencySweepCannotConsumeOutstandingCrossChainBacking() public {
        uint128 amount = 25 ether;
        bytes32 depositId = bytes32(uint256(31));
        token.mint(address(this), amount);
        token.approve(address(vault), amount);

        uint256 fee = vault.quoteDeposit(depositId, ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS);
        vault.depositAndSend{value: fee}(depositId, ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS);
        vault.pauseEmergency();

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsUpgradeable.InsufficientEmergencySurplus.selector,
                address(token),
                amount,
                0
            )
        );
        vault.emergencyWithdrawERC20(address(token), address(this), amount);

        token.mint(address(vault), 3 ether);
        assertEq(vault.availableEmergencyERC20(address(token)), 3 ether);
        assertEq(vault.emergencyWithdrawERC20Balance(address(token), address(this)), 3 ether);
        assertEq(vault.outstandingBacking(ASSET_ID), amount);
        assertEq(token.balanceOf(address(vault)), amount);
        assertEq(token.balanceOf(address(this)), 3 ether);
    }

    function testRejectsFeeOnTransferAssets() public {
        uint128 amount = 100 ether;
        token.setFeeBps(100);
        token.mint(address(this), amount);
        token.approve(address(vault), amount);
        uint256 fee = vault.quoteDeposit(
            bytes32(uint256(2)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsCrossChainVault.NonExactTokenTransfer.selector,
                address(token),
                uint256(amount),
                uint256(99 ether)
            )
        );
        vault.depositAndSend{value: fee}(
            bytes32(uint256(2)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );
    }

    function testReleaseRequiresAuthenticatedPeerAndTransfersOnlyBackedAsset() public {
        uint128 amount = 20 ether;
        token.mint(address(this), amount);
        token.approve(address(vault), amount);
        uint256 fee = vault.quoteDeposit(
            bytes32(uint256(3)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );
        vault.depositAndSend{value: fee}(
            bytes32(uint256(3)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );

        address recipient = address(0xBEEF);
        bytes32 releaseGuid = keccak256("lz-release-guid");
        bytes32 claimId = _releaseClaimId(amount, recipient);
        bytes memory releaseMessage = _releaseMessage(amount, recipient);
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: STARKNET_EID,
            sender: REMOTE_PEER,
            nonce: 1
        });

        endpoint.deliver(address(vault), origin, releaseGuid, releaseMessage);

        assertEq(token.balanceOf(recipient), amount);
        assertEq(vault.outstandingBacking(ASSET_ID), 0);
        assertTrue(vault.consumedClaim(claimId));
        assertTrue(vault.processedGuid(releaseGuid));
    }

    function testRejectsReplayClaimAndReplayGuid() public {
        uint128 amount = 10 ether;
        token.mint(address(this), amount);
        token.approve(address(vault), amount);
        uint256 fee = vault.quoteDeposit(
            bytes32(uint256(4)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );
        vault.depositAndSend{value: fee}(
            bytes32(uint256(4)), ASSET_ID, amount, STARKNET_RECIPIENT, TEST_OPTIONS
        );

        bytes32 guid = keccak256("guid-once");
        bytes32 claimId = _releaseClaimId(amount, address(0xBEEF));
        bytes memory message = _releaseMessage(amount, address(0xBEEF));
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: STARKNET_EID,
            sender: REMOTE_PEER,
            nonce: 1
        });
        endpoint.deliver(address(vault), origin, guid, message);

        vm.expectRevert(
            abi.encodeWithSelector(NullpoolsCrossChainVault.DuplicateMessage.selector, guid)
        );
        endpoint.deliver(address(vault), origin, guid, message);

        vm.expectRevert(
            abi.encodeWithSelector(NullpoolsCrossChainVault.DuplicateClaim.selector, claimId)
        );
        endpoint.deliver(address(vault), origin, keccak256("second-guid"), message);
        assertEq(vault.outstandingBacking(ASSET_ID), 0);
    }

    function testRejectsUnbackedReleaseAndWrongPeer() public {
        bytes32 guid = keccak256("unbacked");
        bytes memory message = _releaseMessage(1 ether, address(0xBEEF));
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: STARKNET_EID,
            sender: REMOTE_PEER,
            nonce: 1
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                NullpoolsCrossChainVault.InsufficientBacking.selector,
                ASSET_ID,
                uint256(0),
                uint256(1 ether)
            )
        );
        endpoint.deliver(address(vault), origin, guid, message);

        origin.sender = bytes32(uint256(999));
        vm.expectRevert(NullpoolsCrossChainVault.OnlyStarknetPeer.selector);
        endpoint.deliver(address(vault), origin, keccak256("wrong-peer"), message);
    }

    function testRejectsCallerChosenAssetIdentity() public {
        vm.expectRevert(NullpoolsCrossChainVault.InvalidAsset.selector);
        vault.registerAsset(keccak256("not-canonical"), address(token), REMOTE_TOKEN, 18);
    }

    function testRejectsDirectReceiveAndUnauthorizedDeposit() public {
        ILayerZeroEndpointV2Minimal.Origin memory origin = ILayerZeroEndpointV2Minimal.Origin({
            srcEid: STARKNET_EID,
            sender: REMOTE_PEER,
            nonce: 1
        });
        vm.expectRevert(NullpoolsCrossChainVault.OnlyEndpoint.selector);
        vault.lzReceive(origin, keccak256("direct"), "", address(this), "");

        vm.prank(address(0xCAFE));
        vm.expectRevert(NullpoolsCrossChainVault.NotRouter.selector);
        vault.depositAndSend(bytes32(uint256(5)), ASSET_ID, 1, STARKNET_RECIPIENT, "");
    }

    function testDepositRecipientMustBeAValidNonzeroStarknetAddress() public {
        vm.expectRevert(NullpoolsCrossChainVault.InvalidRemoteRecipient.selector);
        vault.quoteDeposit(bytes32(uint256(6)), ASSET_ID, 1, bytes32(0), TEST_OPTIONS);

        vm.expectRevert(NullpoolsCrossChainVault.InvalidRemoteRecipient.selector);
        vault.quoteDeposit(
            bytes32(uint256(7)),
            ASSET_ID,
            1,
            bytes32(uint256(1) << 251),
            TEST_OPTIONS
        );
    }

    function _releaseMessage(uint128 amount, address recipient) private view returns (bytes memory) {
        bytes32 requestNonce = bytes32(uint256(1));
        bytes32 recipientWord = bytes32(uint256(uint160(recipient)));
        return abi.encode(
            vault.MESSAGE_VERSION(),
            vault.RELEASE_MESSAGE(),
            _releaseClaimId(amount, recipient),
            STARKNET_EID,
            ROBINHOOD_EID,
            uint256(block.chainid),
            ASSET_ID,
            REMOTE_TOKEN,
            amount,
            recipientWord,
            requestNonce
        );
    }

    function _releaseClaimId(uint128 amount, address recipient) private view returns (bytes32) {
        bytes32 recipientWord = bytes32(uint256(uint160(recipient)));
        return keccak256(
            abi.encode(
                keccak256("NULLPOOLS_RELEASE_V1"),
                STARKNET_EID,
                ROBINHOOD_EID,
                uint256(block.chainid),
                ASSET_ID,
                REMOTE_TOKEN,
                amount,
                recipientWord,
                bytes32(uint256(1))
            )
        );
    }
}
