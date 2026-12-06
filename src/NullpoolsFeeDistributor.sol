// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {NullpoolsUpgradeable} from "./NullpoolsUpgradeable.sol";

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

interface IERC20FeeToken {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice Accounts the creator and treasury shares of the single 1% market-swap fee.
/// @dev The LP share is donated to the Uniswap v4 pool by the hook and claimed through LP positions.
contract NullpoolsFeeDistributor is NullpoolsUpgradeable {
    address public poolManager;
    address public deploymentAdmin;
    address public hook;
    address public router;
    address public treasury;
    bool private hookConfigured;
    bool private routerConfigured;

    mapping(bytes32 poolId => mapping(address currency => mapping(address creator => uint256 amount)))
        public creatorAccrued;
    mapping(address currency => uint256 amount) public treasuryAccrued;
    mapping(address currency => uint256 amount) public totalLiability;
    bool private entered;

    error InvalidConfiguration();
    error OnlyDeploymentAdmin();
    error HookAlreadyConfigured();
    error RouterAlreadyConfigured();
    error OnlyHook();
    error OnlyRouter();
    error OnlyTreasury();
    error InvalidRecipient();
    error InvalidFeeAmount();
    error InsufficientBacking(address currency, uint256 balance, uint256 liability, uint256 requested);
    error NothingToClaim();
    error NativeTransferFailed();
    error TokenTransferFailed(address token);
    error ReentrantCall();

    event FeeAccounted(
        bytes32 indexed poolId,
        address indexed currency,
        address indexed creator,
        uint256 creatorAmount,
        uint256 treasuryAmount
    );
    event CreatorClaimed(address indexed currency, address indexed creator, address indexed recipient, uint256 amount);
    event TreasuryClaimed(address indexed currency, address indexed recipient, uint256 amount);

    function initialize(
        address initialUpgradeAdmin,
        address deploymentAdmin_,
        address poolManager_,
        address treasury_
    ) external initializer {
        __NullpoolsUpgradeable_init(initialUpgradeAdmin);
        if (poolManager_ == address(0) || treasury_ == address(0)) {
            revert InvalidConfiguration();
        }
        if (deploymentAdmin_ == address(0)) revert InvalidConfiguration();
        poolManager = poolManager_;
        treasury = treasury_;
        deploymentAdmin = deploymentAdmin_;
    }

    /// @notice One-time hook wiring required to break the Hook/FeeDistributor deployment cycle.
    function configureHook(address hook_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (hookConfigured) revert HookAlreadyConfigured();
        if (hook_ == address(0)) revert InvalidConfiguration();
        hook = hook_;
        hookConfigured = true;
    }

    function configureRouter(address router_) external whenNotEmergencyPaused {
        if (msg.sender != deploymentAdmin) revert OnlyDeploymentAdmin();
        if (routerConfigured) revert RouterAlreadyConfigured();
        if (router_.code.length == 0) revert InvalidConfiguration();
        router = router_;
        routerConfigured = true;
    }

    modifier onlyHook() {
        if (!hookConfigured || msg.sender != hook) revert OnlyHook();
        _;
    }

    modifier onlyRouter() {
        if (!routerConfigured || msg.sender != router) revert OnlyRouter();
        _;
    }

    modifier nonReentrant() {
        if (entered) revert ReentrantCall();
        entered = true;
        _;
        entered = false;
    }

    /// @dev PoolManager.take sends native currency directly to this contract.
    receive() external payable {
        if (msg.sender != poolManager && (!routerConfigured || msg.sender != router)) {
            revert InvalidConfiguration();
        }
    }

    /// @notice Credit fee shares already transferred from PoolManager by the authorized hook.
    /// @param currency Token contract address, or address(0) for native ETH.
    function accountFee(
        bytes32 poolId,
        address currency,
        address creator,
        uint256 creatorAmount,
        uint256 treasuryAmount
    ) external onlyHook whenNotEmergencyPaused {
        _accountFee(poolId, currency, creator, creatorAmount, treasuryAmount);
    }

    /// @notice Credit external-route fee shares already transferred by the configured router.
    function accountExternalFee(
        bytes32 poolId,
        address currency,
        address creator,
        uint256 creatorAmount,
        uint256 treasuryAmount
    ) external onlyRouter whenNotEmergencyPaused {
        _accountFee(poolId, currency, creator, creatorAmount, treasuryAmount);
    }

    function _accountFee(
        bytes32 poolId,
        address currency,
        address creator,
        uint256 creatorAmount,
        uint256 treasuryAmount
    ) private {
        if (poolId == bytes32(0) || creator == address(0)) revert InvalidFeeAmount();
        uint256 amount = creatorAmount + treasuryAmount;
        if (amount == 0) revert InvalidFeeAmount();

        uint256 balance = _balanceOf(currency);
        uint256 liability = totalLiability[currency];
        if (balance < liability || amount > balance - liability) {
            revert InsufficientBacking(currency, balance, liability, amount);
        }

        creatorAccrued[poolId][currency][creator] += creatorAmount;
        treasuryAccrued[currency] += treasuryAmount;
        totalLiability[currency] = liability + amount;

        emit FeeAccounted(poolId, currency, creator, creatorAmount, treasuryAmount);
    }

    function claimCreator(bytes32 poolId, address currency, address recipient)
        external
        nonReentrant
        whenNotEmergencyPaused
        returns (uint256 amount)
    {
        if (poolId == bytes32(0)) revert InvalidFeeAmount();
        if (recipient == address(0)) revert InvalidRecipient();
        amount = creatorAccrued[poolId][currency][msg.sender];
        if (amount == 0) revert NothingToClaim();

        creatorAccrued[poolId][currency][msg.sender] = 0;
        totalLiability[currency] -= amount;
        _transfer(currency, recipient, amount);

        emit CreatorClaimed(currency, msg.sender, recipient, amount);
    }

    function claimTreasury(address currency, address recipient)
        external
        nonReentrant
        whenNotEmergencyPaused
        returns (uint256 amount)
    {
        if (msg.sender != treasury) revert OnlyTreasury();
        if (recipient == address(0)) revert InvalidRecipient();
        amount = treasuryAccrued[currency];
        if (amount == 0) revert NothingToClaim();

        treasuryAccrued[currency] = 0;
        totalLiability[currency] -= amount;
        _transfer(currency, recipient, amount);

        emit TreasuryClaimed(currency, recipient, amount);
    }

    function _balanceOf(address currency) private view returns (uint256) {
        if (currency == address(0)) return address(this).balance;
        return IERC20FeeToken(currency).balanceOf(address(this));
    }

    function _protectedNativeBalance() internal view override returns (uint256) {
        return totalLiability[address(0)];
    }

    function _protectedERC20Balance(address token) internal view override returns (uint256) {
        return totalLiability[token];
    }

    function _transfer(address currency, address recipient, uint256 amount) private {
        if (currency == address(0)) {
            (bool nativeSent,) = recipient.call{value: amount}("");
            if (!nativeSent) revert NativeTransferFailed();
            return;
        }

        (bool success, bytes memory result) =
            currency.call(abi.encodeWithSelector(IERC20FeeToken.transfer.selector, recipient, amount));
        if (!success || (result.length != 0 && (result.length < 32 || !abi.decode(result, (bool))))) {
            revert TokenTransferFailed(currency);
        }
    }
}
