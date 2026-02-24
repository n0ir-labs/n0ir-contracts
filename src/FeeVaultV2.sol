// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

/**
 * @title FeeVaultV2
 * @notice Upgradeable trustless wrapper for ERC4626 yield vaults that enforces a 10% performance fee on profits
 * @dev Uses UUPS proxy pattern for upgradeability
 *
 * Architecture:
 * - User deposits USDC through FeeVault
 * - FeeVault deposits to underlying yield vault
 * - FeeVault tracks per-user principal (cost basis) using FIFO
 * - On withdrawal, calculates profit and takes exactly 10% fee
 * - User receives remaining assets
 *
 * Non-custodial guarantees:
 * - User's EOA can always call withdraw() directly (bypassing agent)
 * - Fee calculation is on-chain and auditable
 * - All deposits/withdrawals emit events with full details
 *
 * V2 Changes:
 * - Made upgradeable using UUPS proxy pattern
 * - Fixed recoverToken() to also block vault share token withdrawals
 * - Added reentrancy guard manually (not using ReentrancyGuard due to storage layout)
 */

interface IERC4626 {
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    function previewDeposit(uint256 assets) external view returns (uint256 shares);
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
    function convertToAssets(uint256 shares) external view returns (uint256 assets);
    function convertToShares(uint256 assets) external view returns (uint256 shares);
    function asset() external view returns (address);
    function maxDeposit(address receiver) external view returns (uint256 maxAssets);
    function maxRedeem(address owner) external view returns (uint256 maxShares);
    function balanceOf(address account) external view returns (uint256);
}

interface IEVC {
    function call(
        address targetContract,
        address onBehalfOfAccount,
        uint256 value,
        bytes calldata data
    ) external payable returns (bytes memory result);
}

interface IComet {
    function supply(address asset, uint256 amount) external;
    function withdraw(address asset, uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
    function baseToken() external view returns (address);
}

interface IMoonwell {
    function mint(uint256 mintAmount) external returns (uint256);
    function redeem(uint256 redeemTokens) external returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function underlying() external view returns (address);
    function exchangeRateCurrent() external returns (uint256);
    function exchangeRateStored() external view returns (uint256);
}

/**
 * @title FeeVaultV2
 * @notice Upgradeable version - Wraps an underlying yield vault and enforces 10% performance fee on profits
 */
contract FeeVaultV2 is Initializable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    // ============ Constants ============

    uint256 public constant FEE_BPS = 1000; // 10% = 1000 basis points
    uint256 public constant BPS_DENOMINATOR = 10000;

    // ============ Storage (must maintain layout for upgrades) ============

    /// @notice The underlying ERC4626 vault (or Compound Comet)
    address public underlyingVault;

    /// @notice The underlying asset (USDC)
    IERC20 public underlyingAsset;

    /// @notice Euler Vault Connector (address(0) for non-Euler vaults)
    IEVC public evc;

    /// @notice Vault type: 0=Standard ERC4626, 1=Euler (via EVC), 2=Compound v3, 3=Moonwell
    uint8 public vaultType;

    /// @notice Address that receives performance fees
    address public feeRecipient;

    /// @notice Contract owner (for upgrades and admin functions)
    address public owner;

    /// @notice Reentrancy guard status
    uint256 private _reentrancyStatus;

    /// @notice FIFO deposit records per user
    struct DepositRecord {
        uint256 assets;    // USDC amount deposited
        uint256 shares;    // Vault shares received
        uint256 timestamp; // When deposit occurred
    }

    /// @notice User address => array of deposit records (FIFO order)
    mapping(address => DepositRecord[]) public userDeposits;

    /// @notice User address => total shares owned
    mapping(address => uint256) public userShares;

    /// @notice Total shares managed by this FeeVault
    uint256 public totalManagedShares;

    /// @notice Total fees collected (for analytics)
    uint256 public totalFeesCollected;

    // ============ Constants for reentrancy guard ============

    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;

    // ============ Events ============

    event Deposit(
        address indexed user,
        address indexed onBehalfOf,
        uint256 assets,
        uint256 shares,
        uint256 timestamp
    );

    event Withdraw(
        address indexed user,
        address indexed receiver,
        uint256 shares,
        uint256 grossAssets,
        uint256 costBasis,
        uint256 profit,
        uint256 fee,
        uint256 netAssets
    );

    event FeeCollected(
        address indexed user,
        uint256 feeAmount,
        uint256 timestamp
    );

    event FeeRecipientUpdated(
        address indexed oldRecipient,
        address indexed newRecipient
    );

    event OwnershipTransferred(
        address indexed previousOwner,
        address indexed newOwner
    );

    // ============ Errors ============

    error ZeroAmount();
    error ZeroAddress();
    error InsufficientShares(uint256 requested, uint256 available);
    error DepositFailed();
    error WithdrawFailed();
    error InvalidVaultType();
    error NotOwner();
    error ReentrancyGuardReentrantCall();

    // ============ Modifiers ============

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (_reentrancyStatus == _ENTERED) revert ReentrancyGuardReentrantCall();
        _reentrancyStatus = _ENTERED;
        _;
        _reentrancyStatus = _NOT_ENTERED;
    }

    // ============ Constructor (for implementation contract) ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    // ============ Initializer ============

    /**
     * @notice Initialize the FeeVault (replaces constructor for proxy)
     * @param _underlyingVault Address of the underlying yield vault
     * @param _feeRecipient Address that receives performance fees
     * @param _evc Euler Vault Connector address (address(0) for non-Euler)
     * @param _vaultType 0=Standard ERC4626, 1=Euler (via EVC), 2=Compound v3, 3=Moonwell
     * @param _owner Address that owns this FeeVault (can upgrade and admin)
     */
    function initialize(
        address _underlyingVault,
        address _feeRecipient,
        address _evc,
        uint8 _vaultType,
        address _owner
    ) external initializer {
        if (_underlyingVault == address(0)) revert ZeroAddress();
        if (_feeRecipient == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();
        if (_vaultType > 3) revert InvalidVaultType();

        underlyingVault = _underlyingVault;
        feeRecipient = _feeRecipient;
        evc = IEVC(_evc);
        vaultType = _vaultType;
        owner = _owner;
        _reentrancyStatus = _NOT_ENTERED;

        // Get underlying asset based on vault type
        if (_vaultType == 2) {
            underlyingAsset = IERC20(IComet(_underlyingVault).baseToken());
        } else if (_vaultType == 3) {
            underlyingAsset = IERC20(IMoonwell(_underlyingVault).underlying());
        } else {
            underlyingAsset = IERC20(IERC4626(_underlyingVault).asset());
        }

        // Approve underlying vault to spend our assets (max approval)
        underlyingAsset.safeIncreaseAllowance(_underlyingVault, type(uint256).max);
    }

    // ============ UUPS Upgrade Authorization ============

    /**
     * @dev Required by UUPS pattern - only owner can upgrade
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    // ============ Core Functions ============

    /**
     * @notice Deposit assets on behalf of a user
     * @param assets Amount of underlying asset (USDC) to deposit
     * @param onBehalfOf Address to credit the deposit to
     * @return shares Number of underlying vault shares received
     */
    function deposit(
        uint256 assets,
        address onBehalfOf
    ) external nonReentrant returns (uint256 shares) {
        if (assets == 0) revert ZeroAmount();
        if (onBehalfOf == address(0)) revert ZeroAddress();

        // Transfer assets from caller to this contract
        underlyingAsset.safeTransferFrom(msg.sender, address(this), assets);

        // Deposit to underlying vault
        shares = _depositToUnderlying(assets);
        if (shares == 0) revert DepositFailed();

        // Record deposit for FIFO cost basis
        userDeposits[onBehalfOf].push(DepositRecord({
            assets: assets,
            shares: shares,
            timestamp: block.timestamp
        }));

        // Update share tracking
        userShares[onBehalfOf] += shares;
        totalManagedShares += shares;

        emit Deposit(msg.sender, onBehalfOf, assets, shares, block.timestamp);

        return shares;
    }

    /**
     * @notice Withdraw shares and receive assets minus performance fee
     * @param shares Number of shares to withdraw
     * @param receiver Address to receive the net assets
     * @return netAssets Amount of assets received after fee deduction
     */
    function withdraw(
        uint256 shares,
        address receiver
    ) external nonReentrant returns (uint256 netAssets) {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        if (shares > userShares[msg.sender]) {
            revert InsufficientShares(shares, userShares[msg.sender]);
        }

        // Calculate FIFO cost basis and consume deposit records
        uint256 costBasis = _calculateAndConsumeCostBasis(msg.sender, shares);

        // Redeem from underlying vault
        uint256 grossAssets = _redeemFromUnderlying(shares);
        if (grossAssets == 0) revert WithdrawFailed();

        // Calculate profit and fee (only on profit, not principal)
        uint256 profit = grossAssets > costBasis ? grossAssets - costBasis : 0;
        uint256 fee = (profit * FEE_BPS) / BPS_DENOMINATOR;
        netAssets = grossAssets - fee;

        // Update share tracking
        userShares[msg.sender] -= shares;
        totalManagedShares -= shares;

        // Transfer fee to recipient (if any)
        if (fee > 0) {
            underlyingAsset.safeTransfer(feeRecipient, fee);
            totalFeesCollected += fee;
            emit FeeCollected(msg.sender, fee, block.timestamp);
        }

        // Transfer net assets to receiver
        underlyingAsset.safeTransfer(receiver, netAssets);

        emit Withdraw(
            msg.sender,
            receiver,
            shares,
            grossAssets,
            costBasis,
            profit,
            fee,
            netAssets
        );

        return netAssets;
    }

    // ============ Internal Functions ============

    /**
     * @dev Deposit assets to underlying vault based on vault type
     */
    function _depositToUnderlying(uint256 assets) internal returns (uint256 shares) {
        if (vaultType == 0) {
            // Standard ERC4626
            shares = IERC4626(underlyingVault).deposit(assets, address(this));
        } else if (vaultType == 1) {
            // Euler via EVC
            bytes memory depositData = abi.encodeWithSelector(
                IERC4626.deposit.selector,
                assets,
                address(this)
            );
            bytes memory result = evc.call(underlyingVault, address(this), 0, depositData);
            shares = abi.decode(result, (uint256));
        } else if (vaultType == 2) {
            // Compound v3 - supply returns void, shares = assets (1:1 for tracking)
            IComet(underlyingVault).supply(address(underlyingAsset), assets);
            shares = assets; // Compound uses 1:1 for base token
        } else if (vaultType == 3) {
            // Moonwell (Compound v2 style) - mint returns 0 on success
            uint256 balanceBefore = IMoonwell(underlyingVault).balanceOf(address(this));
            uint256 result = IMoonwell(underlyingVault).mint(assets);
            require(result == 0, "Moonwell mint failed");
            shares = IMoonwell(underlyingVault).balanceOf(address(this)) - balanceBefore;
        }
    }

    /**
     * @dev Redeem shares from underlying vault based on vault type
     */
    function _redeemFromUnderlying(uint256 shares) internal returns (uint256 assets) {
        if (vaultType == 0) {
            // Standard ERC4626
            assets = IERC4626(underlyingVault).redeem(shares, address(this), address(this));
        } else if (vaultType == 1) {
            // Euler via EVC
            bytes memory redeemData = abi.encodeWithSelector(
                IERC4626.redeem.selector,
                shares,
                address(this),
                address(this)
            );
            bytes memory result = evc.call(underlyingVault, address(this), 0, redeemData);
            assets = abi.decode(result, (uint256));
        } else if (vaultType == 2) {
            // Compound v3 - withdraw amount = shares (1:1 tracking)
            uint256 balanceBefore = underlyingAsset.balanceOf(address(this));
            IComet(underlyingVault).withdraw(address(underlyingAsset), shares);
            assets = underlyingAsset.balanceOf(address(this)) - balanceBefore;
        } else if (vaultType == 3) {
            // Moonwell (Compound v2 style) - redeem returns 0 on success
            uint256 balanceBefore = underlyingAsset.balanceOf(address(this));
            uint256 result = IMoonwell(underlyingVault).redeem(shares);
            require(result == 0, "Moonwell redeem failed");
            assets = underlyingAsset.balanceOf(address(this)) - balanceBefore;
        }
    }

    /**
     * @dev Calculate cost basis using FIFO and consume deposit records
     * @param user Address of the user withdrawing
     * @param sharesToWithdraw Number of shares being withdrawn
     * @return costBasis The FIFO-calculated cost basis for withdrawn shares
     */
    function _calculateAndConsumeCostBasis(
        address user,
        uint256 sharesToWithdraw
    ) internal returns (uint256 costBasis) {
        DepositRecord[] storage deposits = userDeposits[user];
        uint256 remainingShares = sharesToWithdraw;

        for (uint256 i = 0; remainingShares > 0 && i < deposits.length; i++) {
            DepositRecord storage record = deposits[i];

            // Skip already consumed records
            if (record.shares == 0) continue;

            if (remainingShares >= record.shares) {
                // Consume entire deposit record
                costBasis += record.assets;
                remainingShares -= record.shares;
                record.shares = 0;
                record.assets = 0;
            } else {
                // Partial consumption - proportional cost basis
                uint256 proportionalCost = (remainingShares * record.assets) / record.shares;
                costBasis += proportionalCost;
                record.assets -= proportionalCost;
                record.shares -= remainingShares;
                remainingShares = 0;
            }
        }

        // Clean up empty records to save gas on future operations
        _cleanupDeposits(user);

        return costBasis;
    }

    /**
     * @dev Remove consumed deposit records to reduce storage costs
     */
    function _cleanupDeposits(address user) internal {
        DepositRecord[] storage deposits = userDeposits[user];
        uint256 writeIndex = 0;

        for (uint256 readIndex = 0; readIndex < deposits.length; readIndex++) {
            if (deposits[readIndex].shares > 0) {
                if (writeIndex != readIndex) {
                    deposits[writeIndex] = deposits[readIndex];
                }
                writeIndex++;
            }
        }

        // Pop empty slots from the end
        while (deposits.length > writeIndex) {
            deposits.pop();
        }
    }

    // ============ View Functions ============

    /**
     * @notice Get user's total share balance
     */
    function balanceOf(address user) external view returns (uint256) {
        return userShares[user];
    }

    /**
     * @notice Get user's current asset value (before any fees)
     */
    function assetsOf(address user) external view returns (uint256) {
        uint256 shares = userShares[user];
        if (shares == 0) return 0;

        if (vaultType == 2) {
            // Compound v3 - 1:1 for base token
            return shares;
        } else if (vaultType == 3) {
            // Moonwell - use exchangeRateStored to convert
            // exchangeRate is scaled by 1e18
            uint256 exchangeRate = IMoonwell(underlyingVault).exchangeRateStored();
            return (shares * exchangeRate) / 1e18;
        }
        return IERC4626(underlyingVault).convertToAssets(shares);
    }

    /**
     * @notice Preview withdrawal to see expected net assets and fee
     * @param user Address of the user
     * @param shares Number of shares to withdraw
     * @return netAssets Expected assets after fee
     * @return fee Expected fee amount
     */
    function previewWithdraw(
        address user,
        uint256 shares
    ) external view returns (uint256 netAssets, uint256 fee) {
        if (shares > userShares[user]) {
            revert InsufficientShares(shares, userShares[user]);
        }

        uint256 costBasis = _previewCostBasis(user, shares);
        uint256 grossAssets;

        if (vaultType == 2) {
            grossAssets = shares; // Compound 1:1
        } else if (vaultType == 3) {
            // Moonwell - use exchangeRateStored to convert
            uint256 exchangeRate = IMoonwell(underlyingVault).exchangeRateStored();
            grossAssets = (shares * exchangeRate) / 1e18;
        } else {
            grossAssets = IERC4626(underlyingVault).previewRedeem(shares);
        }

        uint256 profit = grossAssets > costBasis ? grossAssets - costBasis : 0;
        fee = (profit * FEE_BPS) / BPS_DENOMINATOR;
        netAssets = grossAssets - fee;
    }

    /**
     * @dev Preview cost basis calculation without modifying state
     */
    function _previewCostBasis(
        address user,
        uint256 sharesToWithdraw
    ) internal view returns (uint256 costBasis) {
        DepositRecord[] storage deposits = userDeposits[user];
        uint256 remainingShares = sharesToWithdraw;

        for (uint256 i = 0; remainingShares > 0 && i < deposits.length; i++) {
            if (deposits[i].shares == 0) continue;

            if (remainingShares >= deposits[i].shares) {
                costBasis += deposits[i].assets;
                remainingShares -= deposits[i].shares;
            } else {
                costBasis += (remainingShares * deposits[i].assets) / deposits[i].shares;
                remainingShares = 0;
            }
        }
    }

    /**
     * @notice Get maximum redeemable shares for a user
     * @dev Limited by both user's balance and underlying vault liquidity
     */
    function maxRedeem(address user) external view returns (uint256) {
        uint256 userBalance = userShares[user];
        if (userBalance == 0) return 0;

        uint256 vaultMax;
        if (vaultType == 2) {
            // Compound v3 - check balance
            vaultMax = IComet(underlyingVault).balanceOf(address(this));
        } else if (vaultType == 3) {
            // Moonwell - check mToken balance
            vaultMax = IMoonwell(underlyingVault).balanceOf(address(this));
        } else {
            vaultMax = IERC4626(underlyingVault).maxRedeem(address(this));
        }

        return userBalance < vaultMax ? userBalance : vaultMax;
    }

    /**
     * @notice Get user's deposit history (for UI display)
     */
    function getDeposits(address user) external view returns (DepositRecord[] memory) {
        return userDeposits[user];
    }

    /**
     * @notice Get number of active deposit records for a user
     */
    function getDepositCount(address user) external view returns (uint256 count) {
        DepositRecord[] storage deposits = userDeposits[user];
        for (uint256 i = 0; i < deposits.length; i++) {
            if (deposits[i].shares > 0) count++;
        }
    }

    /**
     * @notice Get contract version for upgrade tracking
     */
    function version() external pure returns (string memory) {
        return "2.0.0";
    }

    // ============ Admin Functions ============

    /**
     * @notice Update the fee recipient address
     * @param _feeRecipient New fee recipient address
     */
    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        if (_feeRecipient == address(0)) revert ZeroAddress();

        address oldRecipient = feeRecipient;
        feeRecipient = _feeRecipient;

        emit FeeRecipientUpdated(oldRecipient, _feeRecipient);
    }

    /**
     * @notice Transfer ownership of this FeeVault
     * @param newOwner Address of the new owner
     */
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();

        address oldOwner = owner;
        owner = newOwner;

        emit OwnershipTransferred(oldOwner, newOwner);
    }

    /**
     * @notice Emergency function to recover stuck tokens (not underlying asset or vault shares)
     * @dev V2 FIX: Now also blocks vault share token recovery to prevent draining user positions
     * @param token Token address to recover
     * @param to Address to send tokens to
     * @param amount Amount to recover
     */
    function recoverToken(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner {
        // Don't allow recovering the underlying asset (user funds)
        if (token == address(underlyingAsset)) {
            revert("Cannot recover underlying asset");
        }

        // V2 FIX: Don't allow recovering vault shares (user positions)
        if (token == underlyingVault) {
            revert("Cannot recover vault shares");
        }

        IERC20(token).safeTransfer(to, amount);
    }
}
