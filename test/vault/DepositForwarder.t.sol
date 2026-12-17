// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {NullpoolsVault} from "../../src/vault/NullpoolsVault.sol";
import {IMLDSAVerifier} from "../../src/vault/IMLDSAVerifier.sol";
import {DepositForwarder} from "../../src/vault/DepositForwarder.sol";

contract AcceptAllVerifier is IMLDSAVerifier {
    function verify(address, bytes calldata, bytes calldata) external pure returns (bool) {
        return true;
    }
}

contract FwdToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public feeBps;

    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function setFeeBps(uint256 b) external { feeBps = b; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a - (a * feeBps) / 10_000;
        return true;
    }

    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        allowance[f][msg.sender] -= a;
        balanceOf[f] -= a;
        balanceOf[t] += a - (a * feeBps) / 10_000;
        return true;
    }
}

contract DepositForwarderTest is Test {
    NullpoolsVault vault;
    FwdToken token;
    bytes32 constant ACCOUNT = keccak256("account");
    address stranger = address(0xBEEF);

    function setUp() public {
        vault = new NullpoolsVault(IMLDSAVerifier(address(new AcceptAllVerifier())), address(0x7EA5));
        token = new FwdToken();
    }

    function _predict(address t) internal view returns (address) {
        bytes32 salt = keccak256(abi.encode(ACCOUNT, t));
        bytes32 h = keccak256(abi.encodePacked(type(DepositForwarder).creationCode, abi.encode(address(vault), ACCOUNT, t)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, h)))));
    }

    function _claim(address t) internal returns (DepositForwarder) {
        return new DepositForwarder{salt: keccak256(abi.encode(ACCOUNT, t))}(address(vault), ACCOUNT, t);
    }

    function test_nativeSweptOnDeploy() public {
        address addr = _predict(address(0));
        vm.deal(addr, 2 ether);
        DepositForwarder f = _claim(address(0));
        assertEq(address(f), addr);
        assertEq(vault.balanceOf(ACCOUNT, address(0)), 2 ether);
        assertEq(addr.balance, 0);
    }

    function test_nativeLaterSweepByAnyone() public {
        DepositForwarder f = _claim(address(0)); // nothing waiting
        vm.deal(address(f), 1 ether);
        vm.prank(stranger);
        f.sweep();
        assertEq(vault.balanceOf(ACCOUNT, address(0)), 1 ether);
    }

    function test_sweepWithNothingReverts() public {
        DepositForwarder f = _claim(address(0));
        vm.expectRevert(DepositForwarder.NothingToSweep.selector);
        f.sweep();
    }

    function test_erc20SweptOnDeployAndLater() public {
        address addr = _predict(address(token));
        token.mint(addr, 500);
        DepositForwarder f = _claim(address(token));
        assertEq(vault.balanceOf(ACCOUNT, address(token)), 500);
        token.mint(address(f), 70);
        vm.prank(stranger);
        f.sweep();
        assertEq(vault.balanceOf(ACCOUNT, address(token)), 570);
        assertEq(token.allowance(address(f), address(vault)), 0);
    }

    function test_taxTokenIsCreditedWhatArrives() public {
        token.setFeeBps(100);
        address addr = _predict(address(token));
        token.mint(addr, 1000);
        _claim(address(token));
        assertEq(vault.balanceOf(ACCOUNT, address(token)), 990);
        assertEq(token.balanceOf(addr), 0);
    }

    function test_taxAboveFivePercentRevertsAndKeepsFunds() public {
        token.setFeeBps(600);
        address addr = _predict(address(token));
        token.mint(addr, 1000);
        vm.expectRevert();
        this.claimExternal(address(token));
        assertEq(vault.balanceOf(ACCOUNT, address(token)), 0);
        assertEq(token.balanceOf(addr), 1000);
    }

    function claimExternal(address t) external { _claim(t); }

    function test_immutablesCannotBeRedirected() public {
        DepositForwarder f = _claim(address(0));
        assertEq(f.VAULT(), address(vault));
        assertEq(f.ACCOUNT(), ACCOUNT);
        assertEq(f.TOKEN(), address(0));
    }
}
