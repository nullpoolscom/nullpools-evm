// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {NullpoolsVault} from "../../src/vault/NullpoolsVault.sol";
import {IMLDSAVerifier} from "../../src/vault/IMLDSAVerifier.sol";

/// @dev Accepts any signature equal to keccak256("ok") so tests can toggle validity.
contract MockVerifier is IMLDSAVerifier {
    function verify(bytes calldata, bytes32, bytes calldata signature) external pure returns (bool) {
        return keccak256(signature) == keccak256("ok");
    }
}

contract MockToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public feeBps; // fee-on-transfer toggle

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setFeeBps(uint256 bps) external {
        feeBps = bps;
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
        balanceOf[from] -= amount;
        uint256 received = amount - (amount * feeBps) / 10_000;
        balanceOf[to] += received;
    }
}

contract NullpoolsVaultTest is Test {
    NullpoolsVault vault;
    MockToken token;

    bytes publicKey = hex"aabbccdd";
    bytes32 account;
    address user = address(0xA11CE);
    address relayer = address(0xBEEF);
    address recipient = address(0xCAFE);

    function setUp() public {
        vault = new NullpoolsVault(new MockVerifier(), address(0xFEE));
        token = new MockToken();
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

    function test_depositRejectsFeeOnTransfer() public {
        token.setFeeBps(100);
        vm.prank(user);
        vm.expectRevert(NullpoolsVault.TransferAmountMismatch.selector);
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

    function test_withdrawWrongPublicKeyReverts() public {
        _deposit(100e18);
        NullpoolsVault.Withdraw memory o = _order(10e18, 0, 1);
        vm.prank(relayer);
        vm.expectRevert(NullpoolsVault.PublicKeyMismatch.selector);
        vault.withdraw(o, hex"deadbeef", bytes("ok"));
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
