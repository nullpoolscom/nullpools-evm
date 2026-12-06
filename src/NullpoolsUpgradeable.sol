// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {
    Initializable
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/utils/Initializable.sol";
import {
    UUPSUpgradeable
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/proxy/utils/UUPSUpgradeable.sol";
import {
    IERC20
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {
    SafeERC20
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    IERC721
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC721/IERC721.sol";
import {
    IERC1155
} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC1155/IERC1155.sol";

/// @notice Shared UUPS upgrade control and emergency asset recovery for Nullpools contracts.
/// @dev Native/ERC20 recovery is restricted to surplus above liabilities reported by each vault.
abstract contract NullpoolsUpgradeable is Initializable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    address public upgradeAdmin;
    address public pendingUpgradeAdmin;
    bool public emergencyPaused;

    error InvalidUpgradeAdmin();
    error OnlyUpgradeAdmin();
    error EmergencyPauseRequired();
    error InvalidRecoveryRecipient();
    error NativeRecoveryFailed();
    error InsufficientEmergencySurplus(address asset, uint256 requested, uint256 available);

    event UpgradeAdminProposed(address indexed currentAdmin, address indexed proposedAdmin);
    event UpgradeAdminChanged(address indexed previousAdmin, address indexed newAdmin);
    event EmergencyPauseChanged(address indexed account, bool paused);
    event EmergencyNativeWithdrawn(address indexed recipient, uint256 amount);
    event EmergencyERC20Withdrawn(address indexed token, address indexed recipient, uint256 amount);
    event EmergencyERC721Withdrawn(address indexed token, uint256 indexed tokenId, address indexed recipient);
    event EmergencyERC1155Withdrawn(
        address indexed token,
        uint256 indexed tokenId,
        address indexed recipient,
        uint256 amount
    );

    constructor() {
        _disableInitializers();
    }

    modifier onlyUpgradeAdmin() {
        if (msg.sender != upgradeAdmin) revert OnlyUpgradeAdmin();
        _;
    }

    modifier whenNotEmergencyPaused() {
        if (emergencyPaused) revert EmergencyPauseRequired();
        _;
    }

    modifier whenEmergencyPaused() {
        if (!emergencyPaused) revert EmergencyPauseRequired();
        _;
    }

    function __NullpoolsUpgradeable_init(address initialUpgradeAdmin) internal onlyInitializing {
        if (initialUpgradeAdmin == address(0)) revert InvalidUpgradeAdmin();
        upgradeAdmin = initialUpgradeAdmin;
        emit UpgradeAdminChanged(address(0), initialUpgradeAdmin);
    }

    function proposeUpgradeAdmin(address proposedAdmin) external onlyUpgradeAdmin {
        if (proposedAdmin == address(0) || proposedAdmin == upgradeAdmin) {
            revert InvalidUpgradeAdmin();
        }
        pendingUpgradeAdmin = proposedAdmin;
        emit UpgradeAdminProposed(upgradeAdmin, proposedAdmin);
    }

    function acceptUpgradeAdmin() external {
        if (msg.sender != pendingUpgradeAdmin || pendingUpgradeAdmin == address(0)) {
            revert InvalidUpgradeAdmin();
        }
        address previousAdmin = upgradeAdmin;
        upgradeAdmin = msg.sender;
        pendingUpgradeAdmin = address(0);
        emit UpgradeAdminChanged(previousAdmin, msg.sender);
    }

    function pauseEmergency() external onlyUpgradeAdmin {
        emergencyPaused = true;
        emit EmergencyPauseChanged(msg.sender, true);
    }

    function resumeEmergency() external onlyUpgradeAdmin {
        emergencyPaused = false;
        emit EmergencyPauseChanged(msg.sender, false);
    }

    function emergencyWithdrawNative(address payable recipient, uint256 amount)
        external
        onlyUpgradeAdmin
        whenEmergencyPaused
    {
        if (recipient == address(0) || recipient == address(this)) revert InvalidRecoveryRecipient();
        uint256 available = availableEmergencyNative();
        if (amount > available) {
            revert InsufficientEmergencySurplus(address(0), amount, available);
        }
        (bool success,) = recipient.call{value: amount}("");
        if (!success) revert NativeRecoveryFailed();
        emit EmergencyNativeWithdrawn(recipient, amount);
    }

    function emergencyWithdrawERC20(address token, address recipient, uint256 amount)
        external
        onlyUpgradeAdmin
        whenEmergencyPaused
    {
        if (token == address(0) || recipient == address(0) || recipient == address(this)) {
            revert InvalidRecoveryRecipient();
        }
        uint256 available = availableEmergencyERC20(token);
        if (amount > available) {
            revert InsufficientEmergencySurplus(token, amount, available);
        }
        IERC20(token).safeTransfer(recipient, amount);
        emit EmergencyERC20Withdrawn(token, recipient, amount);
    }

    function emergencyWithdrawERC20Balance(address token, address recipient)
        external
        onlyUpgradeAdmin
        whenEmergencyPaused
        returns (uint256 amount)
    {
        if (token == address(0) || recipient == address(0) || recipient == address(this)) {
            revert InvalidRecoveryRecipient();
        }
        amount = availableEmergencyERC20(token);
        IERC20(token).safeTransfer(recipient, amount);
        emit EmergencyERC20Withdrawn(token, recipient, amount);
    }

    /// @notice Native currency that can be recovered without touching recorded liabilities.
    function availableEmergencyNative() public view returns (uint256) {
        return _availableSurplus(address(this).balance, _protectedNativeBalance());
    }

    /// @notice ERC20 tokens that can be recovered without touching recorded liabilities.
    function availableEmergencyERC20(address token) public view returns (uint256) {
        if (token == address(0)) revert InvalidRecoveryRecipient();
        return _availableSurplus(IERC20(token).balanceOf(address(this)), _protectedERC20Balance(token));
    }

    function _protectedNativeBalance() internal view virtual returns (uint256) {
        return 0;
    }

    function _protectedERC20Balance(address) internal view virtual returns (uint256) {
        return 0;
    }

    function _availableSurplus(uint256 balance, uint256 protectedAmount) private pure returns (uint256) {
        return balance > protectedAmount ? balance - protectedAmount : 0;
    }

    function emergencyWithdrawERC721(address token, uint256 tokenId, address recipient)
        external
        onlyUpgradeAdmin
        whenEmergencyPaused
    {
        if (token == address(0) || recipient == address(0) || recipient == address(this)) {
            revert InvalidRecoveryRecipient();
        }
        IERC721(token).transferFrom(address(this), recipient, tokenId);
        emit EmergencyERC721Withdrawn(token, tokenId, recipient);
    }

    function emergencyWithdrawERC1155(
        address token,
        uint256 tokenId,
        uint256 amount,
        address recipient,
        bytes calldata data
    ) external onlyUpgradeAdmin whenEmergencyPaused {
        if (token == address(0) || recipient == address(0) || recipient == address(this)) {
            revert InvalidRecoveryRecipient();
        }
        IERC1155(token).safeTransferFrom(address(this), recipient, tokenId, amount, data);
        emit EmergencyERC1155Withdrawn(token, tokenId, recipient, amount);
    }

    function _authorizeUpgrade(address) internal override onlyUpgradeAdmin {}

    uint256[48] private __gap;
}
