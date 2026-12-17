// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {NullpoolsVault} from "../../src/vault/NullpoolsVault.sol";
import {IMLDSAVerifier} from "../../src/vault/IMLDSAVerifier.sol";

/// @dev Accepts any signature equal to keccak256("ok") so tests can toggle validity.
contract MockVerifier is IMLDSAVerifier {
    function verify(address, bytes calldata, bytes calldata signature) external pure returns (bool) {
        return keccak256(signature) == keccak256("ok");
    }
}

contract MockToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public feeBps; // fee-on-transfer toggle
    uint256 public senderExtraBps; // takes extra from the sender on top of the amount

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setFeeBps(uint256 bps) external {
        feeBps = bps;
    }

    function setSenderExtraBps(uint256 bps) external {
        senderExtraBps = bps;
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
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        balanceOf[from] -= amount + (amount * senderExtraBps) / 10_000;
        uint256 received = amount - (amount * feeBps) / 10_000;
        balanceOf[to] += received;
    }
}

contract NullpoolsVaultTest is Test {
    NullpoolsVault vault;
    MockToken token;

    // The account id is keccak256 of the 20,545-byte key blob. The mock verifier does not
    // parse the blob, so any blob of the right length works as a key in these tests.
    bytes publicKey;
    bytes32 account;
    address user = address(0xA11CE);
    address relayer = address(0xBEEF);
    address recipient = address(0xCAFE);

    function setUp() public {
        vault = new NullpoolsVault(new MockVerifier(), address(0xFEE));
        token = new MockToken();
        publicKey = new bytes(20_545);
        publicKey[0] = 0x01;
        account = keccak256(publicKey);
        token.mint(user, 1_000e18);
        vm.prank(user);
        token.approve(address(vault), type(uint256).max);
    }

    function _order(uint256 amount, uint256 fee, uint256 nonce) internal view returns (NullpoolsVault.Withdraw memory) {
        return NullpoolsVault.Withdraw({
            account: account,
            token: address(token),
            amount: amount,
            to: recipient,
            relayerFee: fee,
            relayer: address(0),
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
    }

    function _deposit(uint256 amount) internal {
        vm.prank(user);
        vault.deposit(account, address(token), amount);
    }

    function test_depositCreditsAccount() public {
        _deposit(100e18);
        assertEq(vault.balanceOf(account, address(token)), 100e18);
        assertEq(vault.totalClaims(address(token)), 100e18);
        assertEq(vault.unaccountedBalance(address(token)), 0);
    }

    function test_depositCreditsWhatArrivesForTaxToken() public {
        token.setFeeBps(100);
        vm.prank(user);
        vault.deposit(account, address(token), 100e18);
        assertEq(vault.balanceOf(account, address(token)), 99e18);
        assertEq(vault.totalClaims(address(token)), 99e18);
        assertEq(vault.unaccountedBalance(address(token)), 0);
    }

    function test_depositAtFivePercentTaxPasses() public {
        token.setFeeBps(500);
        vm.prank(user);
        vault.deposit(account, address(token), 100e18);
        assertEq(vault.balanceOf(account, address(token)), 95e18);
    }

    function test_depositAboveFivePercentTaxReverts() public {
        token.setFeeBps(501);
        vm.prank(user);
        vm.expectRevert(NullpoolsVault.DepositLossTooHigh.selector);
        vault.deposit(account, address(token), 100e18);
    }

    function test_depositWhereNothingArrivesReverts() public {
        token.setFeeBps(10_000);
        vm.prank(user);
        vm.expectRevert(NullpoolsVault.DepositLossTooHigh.selector);
        vault.deposit(account, address(token), 100e18);
    }

    function test_depositNative() public {
        vm.deal(user, 5 ether);
        vm.prank(user);
        vault.deposit{value: 2 ether}(account, address(0), 2 ether);
        assertEq(vault.balanceOf(account, address(0)), 2 ether);
        assertEq(address(vault).balance, 2 ether);
    }

    function test_depositNativeWrongValue() public {
        vm.deal(user, 5 ether);
        vm.prank(user);
        vm.expectRevert(NullpoolsVault.WrongNativeValue.selector);
        vault.deposit{value: 1 ether}(account, address(0), 2 ether);
    }

    function test_withdrawPaysRecipientAndRelayer() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(50e18, 0.1e18, 1); // fee 0.2% of amount
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        assertEq(token.balanceOf(recipient), 50e18);
        assertEq(token.balanceOf(relayer), 0.1e18);
        assertEq(vault.balanceOf(account, address(token)), 100e18 - 50e18 - 0.1e18);
        assertEq(vault.unaccountedBalance(address(token)), 0);
    }

    function test_withdrawRevertsWhenTokenTakesMoreThanItSends() public {
        _deposit(100e18);
        token.setSenderExtraBps(100);
        NullpoolsVault.Withdraw memory o = _order(50e18, 0, 21);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.TransferAmountMismatch.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawOfTaxTokenSendsFullLedgerAmount() public {
        _deposit(100e18);
        token.setFeeBps(100);
        NullpoolsVault.Withdraw memory o = _order(50e18, 0, 22);
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        assertEq(token.balanceOf(recipient), 49.5e18);
        assertEq(vault.balanceOf(account, address(token)), 50e18);
    }

    function test_withdrawReplayReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 7);
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.NonceUsed.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawBadSignatureReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.BadSignature.selector);
        vault.withdraw(o, publicKey, bytes("bad"));
        // failed attempt must not burn the nonce
        assertFalse(vault.nonceUsed(account, 1));
    }

    function test_withdrawWrongKeyBlobReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        bytes memory other = new bytes(20_545);
        other[0] = 0x02; // right length, hashes to a different account
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.BadKeyBlob.selector);
        vault.withdraw(o, other, bytes("ok"));
    }

    function test_withdrawWithoutRegisteredKeyReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.KeyNotRegistered.selector);
        vault.withdraw(o, hex"aabb", bytes("ok"));
    }

    function test_keyIsRegisteredOnceAndReused() public {
        _deposit(100e18);
        vm.prank(relayer);
        vault.withdraw(_order(10e18, 0, 1), publicKey, bytes("ok"));
        assertTrue(vault.keyOf(account) != address(0));
        // second order needs no blob
        vm.prank(relayer);
        vault.withdraw(_order(10e18, 0, 2), bytes(""), bytes("ok"));
        assertEq(token.balanceOf(recipient), 20e18);
    }

    function test_withdrawExpiredReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        vm.warp(o.deadline + 1);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.Expired.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawFeeCapReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0.11e18, 1); // 1.1% > 1%
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.FeeTooHigh.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawFeeAtCapPasses() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0.1e18, 1); // exactly 1%
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        assertEq(token.balanceOf(relayer), 0.1e18);
    }

    function test_withdrawRestrictedRelayer() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        o.relayer = relayer;
        vm.prank(address(0xBAD));
        vm.expectRevert(NullpoolsVault.WrongRelayer.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawInsufficientBalanceReverts() public {
        _deposit(5e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.InsufficientBalance.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_cancelNonceBlocksOrder() public {
        _deposit(100e18);
        vault.cancelNonce(account, 3, publicKey, bytes("ok"));
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 3);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.NonceUsed.selector);
        vault.withdraw(o, publicKey, bytes("ok"));
    }

    function test_withdrawNative() public {
        vm.deal(user, 5 ether);
        vm.prank(user);
        vault.deposit{value: 3 ether}(account, address(0), 3 ether);
        NullpoolsVault.Withdraw memory o = _order(1 ether, 0.005 ether, 1);
        o.token = address(0);
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        assertEq(recipient.balance, 1 ether);
        assertEq(relayer.balance, 0.005 ether);
        assertEq(vault.unaccountedBalance(address(0)), 0);
    }


    // ---------------------------------------------------------------------
    // Pools
    // ---------------------------------------------------------------------

    function _sortedTokens() internal returns (MockToken t0, MockToken t1) {
        MockToken a = new MockToken();
        MockToken b = new MockToken();
        (t0, t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(user, 10_000e18);
        t1.mint(user, 10_000e18);
        vm.startPrank(user);
        t0.approve(address(vault), type(uint256).max);
        t1.approve(address(vault), type(uint256).max);
        vault.deposit(account, address(t0), 5_000e18);
        vault.deposit(account, address(t1), 5_000e18);
        vm.stopPrank();
    }

    function _createMarket(MockToken t0, MockToken t1, uint256 a0, uint256 a1, uint256 nonce)
        internal
        view
        returns (NullpoolsVault.CreateMarket memory)
    {
        return NullpoolsVault.CreateMarket({
            account: account,
            token0: address(t0),
            token1: address(t1),
            amount0: a0,
            amount1: a1,
            feeSide: 0,
            relayerFee: 0,
            relayer: address(0),
            nonce: nonce,
            deadline: block.timestamp + 1 hours
        });
    }

    function test_createMarketSeedsReserves() public {
        (MockToken t0, MockToken t1) = _sortedTokens();
        vm.prank(relayer);
        vault.createMarket(_createMarket(t0, t1, 1_000e18, 1_000e18, 1), publicKey, bytes("ok"));
        bytes32 id = vault.poolId(address(t0), address(t1));
        (uint128 r0, uint128 r1,,,, bytes32 creator) = vault.pools(id);
        assertEq(uint256(r0), 1_000e18);
        assertEq(uint256(r1), 1_000e18);
        assertEq(creator, account);
        assertEq(vault.balanceOf(account, address(t0)), 4_000e18);
        assertEq(vault.unaccountedBalance(address(t0)), 0);
        assertEq(vault.unaccountedBalance(address(t1)), 0);
    }

    function test_createMarketRejectsUnsortedTokens() public {
        (MockToken t0, MockToken t1) = _sortedTokens();
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.UnsortedTokens.selector);
        vault.createMarket(_createMarket(t1, t0, 1_000e18, 1_000e18, 1), publicKey, bytes("ok"));
    }

    function test_createMarketTwiceReverts() public {
        (MockToken t0, MockToken t1) = _sortedTokens();
        vm.prank(relayer);
        vault.createMarket(_createMarket(t0, t1, 1_000e18, 1_000e18, 1), publicKey, bytes("ok"));
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.PoolExists.selector);
        vault.createMarket(_createMarket(t0, t1, 1_000e18, 1_000e18, 2), publicKey, bytes("ok"));
    }

    function test_poolSwapKeepsInvariantAndLedger() public {
        (MockToken t0, MockToken t1) = _sortedTokens();
        vm.prank(relayer);
        vault.createMarket(_createMarket(t0, t1, 1_000e18, 1_000e18, 1), publicKey, bytes("ok"));
        bytes32 id = vault.poolId(address(t0), address(t1));

        NullpoolsVault.PoolSwap memory o = NullpoolsVault.PoolSwap({
            account: account,
            tokenIn: address(t0),
            tokenOut: address(t1),
            amountIn: 10e18,
            minOut: 1,
            relayerFee: 0,
            relayer: address(0),
            nonce: 2,
            deadline: block.timestamp + 1 hours
        });
        uint256 before1 = vault.balanceOf(account, address(t1));
        vm.prank(relayer);
        vault.swapPool(o, bytes(""), bytes("ok"));

        uint256 received = vault.balanceOf(account, address(t1)) - before1;
        assertGt(received, 0);
        assertLt(received, 10e18); // price impact plus the 1% pool fee
        (uint128 r0, uint128 r1,,,,) = vault.pools(id);
        assertGe(uint256(r0) * uint256(r1), 1_000e18 * 1_000e18); // k never shrinks
        assertEq(vault.unaccountedBalance(address(t0)), 0);
        assertEq(vault.unaccountedBalance(address(t1)), 0);
    }

    function test_poolSwapSlippageReverts() public {
        (MockToken t0, MockToken t1) = _sortedTokens();
        vm.prank(relayer);
        vault.createMarket(_createMarket(t0, t1, 1_000e18, 1_000e18, 1), publicKey, bytes("ok"));
        NullpoolsVault.PoolSwap memory o = NullpoolsVault.PoolSwap({
            account: account,
            tokenIn: address(t0),
            tokenOut: address(t1),
            amountIn: 10e18,
            minOut: 10e18, // impossible: more than the input at a 1:1 pool with fees
            relayerFee: 0,
            relayer: address(0),
            nonce: 2,
            deadline: block.timestamp + 1 hours
        });
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.SlippageExceeded.selector);
        vault.swapPool(o, bytes(""), bytes("ok"));
    }

    function testFuzz_ledgerMatchesBalance(uint96 dep, uint96 wd) public {
        dep = uint96(bound(dep, 1, 1_000e18));
        _deposit(dep);
        wd = uint96(bound(wd, 1, dep));
        NullpoolsVault.Withdraw memory o = _order(wd, 0, 1);
        vm.prank(relayer);
        vault.withdraw(o, publicKey, bytes("ok"));
        assertEq(vault.unaccountedBalance(address(token)), 0);
    }
}
