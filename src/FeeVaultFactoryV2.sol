// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "./FeeVaultV2.sol";

/**
 * @title FeeVaultFactoryV2
 * @notice Upgradeable factory contract for deploying FeeVault proxies
 * @dev Uses UUPS proxy pattern for both factory and created FeeVaults
 *
 * Deployment order:
 * 1. Deploy FeeVaultV2 implementation
 * 2. Deploy FeeVaultFactoryV2 implementation
 * 3. Deploy ERC1967Proxy pointing to FeeVaultFactoryV2 with initialize() call
 * 4. Call createFeeVault() for each underlying vault (creates proxies)
 * 5. Update n0ir agent config with FeeVault proxy addresses
 *
 * V2 Changes:
 * - Made upgradeable using UUPS proxy pattern
 * - FeeVaults are now deployed as UUPS proxies (upgradeable)
 * - Stores implementation address for creating new FeeVault proxies
 */
contract FeeVaultFactoryV2 is Initializable, UUPSUpgradeable {
    // ============ Storage ============

    /// @notice Address of the FeeVaultV2 implementation contract
    address public feeVaultImplementation;

    /// @notice Default fee recipient for new FeeVaults
    address public defaultFeeRecipient;

    /// @notice Euler Vault Connector address for this chain (address(0) if no Euler vaults)
    address public evcAddress;

    /// @notice Contract owner (for upgrades and admin functions)
    address public owner;

    /// @notice Mapping of underlying vault => FeeVault proxy
    mapping(address => address) public feeVaults;

    /// @notice Array of all created FeeVault proxies for enumeration
    address[] public allFeeVaults;

    /// @notice Mapping of underlying vault => vault type
    mapping(address => uint8) public vaultTypes;

    // ============ Events ============

    event FeeVaultCreated(
        address indexed underlyingVault,
        address indexed feeVault,
        uint8 vaultType,
        address feeRecipient
    );

    event DefaultFeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event EVCAddressUpdated(address indexed oldEVC, address indexed newEVC);
    event ImplementationUpdated(address indexed oldImpl, address indexed newImpl);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ============ Errors ============

    error ZeroAddress();
    error FeeVaultAlreadyExists(address underlyingVault);
    error InvalidVaultType();
    error NotOwner();
    error FeeVaultDoesNotExist();

    // ============ Modifiers ============

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ============ Constructor (for implementation contract) ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    // ============ Initializer ============

    /**
     * @notice Initialize the factory (replaces constructor for proxy)
     * @param _feeVaultImplementation Address of the FeeVaultV2 implementation
     * @param _defaultFeeRecipient Address that receives fees from all FeeVaults
     * @param _evcAddress Euler Vault Connector address (address(0) if no Euler vaults)
     * @param _owner Address that owns this factory (can upgrade and admin)
     */
    function initialize(
        address _feeVaultImplementation,
        address _defaultFeeRecipient,
        address _evcAddress,
        address _owner
    ) external initializer {
        if (_feeVaultImplementation == address(0)) revert ZeroAddress();
        if (_defaultFeeRecipient == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();

        feeVaultImplementation = _feeVaultImplementation;
        defaultFeeRecipient = _defaultFeeRecipient;
        evcAddress = _evcAddress;
        owner = _owner;
    }

    // ============ UUPS Upgrade Authorization ============

    /**
     * @dev Required by UUPS pattern - only owner can upgrade
     */
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    // ============ Factory Functions ============

    /**
     * @notice Create a new FeeVault proxy for an underlying yield vault
     * @param underlyingVault Address of the underlying ERC4626 vault (or Compound Comet)
     * @param vaultType 0=Standard ERC4626, 1=Euler (via EVC), 2=Compound v3, 3=Moonwell
     * @return feeVault Address of the newly created FeeVault proxy
     */
    function createFeeVault(
        address underlyingVault,
        uint8 vaultType
    ) external onlyOwner returns (address feeVault) {
        if (underlyingVault == address(0)) revert ZeroAddress();
        if (feeVaults[underlyingVault] != address(0)) {
            revert FeeVaultAlreadyExists(underlyingVault);
        }
        if (vaultType > 3) revert InvalidVaultType();

        // For Euler vaults, require EVC address to be set
        address evc = vaultType == 1 ? evcAddress : address(0);
        if (vaultType == 1 && evc == address(0)) {
            revert ZeroAddress(); // EVC required for Euler vaults
        }

        // Encode initialization data
        bytes memory initData = abi.encodeWithSelector(
            FeeVaultV2.initialize.selector,
            underlyingVault,
            defaultFeeRecipient,
            evc,
            vaultType,
            address(this) // Factory owns all FeeVaults (can upgrade them)
        );

        // Deploy ERC1967 proxy pointing to FeeVaultV2 implementation
        ERC1967Proxy proxy = new ERC1967Proxy(feeVaultImplementation, initData);

        feeVault = address(proxy);
        feeVaults[underlyingVault] = feeVault;
        vaultTypes[underlyingVault] = vaultType;
        allFeeVaults.push(feeVault);

        emit FeeVaultCreated(underlyingVault, feeVault, vaultType, defaultFeeRecipient);

        return feeVault;
    }

    /**
     * @notice Create multiple FeeVault proxies in a single transaction
     * @param underlyingVaults Array of underlying vault addresses
     * @param types Array of vault types (must match length of underlyingVaults)
     * @return feeVaultAddresses Array of created FeeVault proxy addresses
     */
    function createFeeVaultsBatch(
        address[] calldata underlyingVaults,
        uint8[] calldata types
    ) external onlyOwner returns (address[] memory feeVaultAddresses) {
        require(underlyingVaults.length == types.length, "Array length mismatch");

        feeVaultAddresses = new address[](underlyingVaults.length);

        for (uint256 i = 0; i < underlyingVaults.length; i++) {
            if (underlyingVaults[i] == address(0)) revert ZeroAddress();
            if (feeVaults[underlyingVaults[i]] != address(0)) {
                revert FeeVaultAlreadyExists(underlyingVaults[i]);
            }
            if (types[i] > 3) revert InvalidVaultType();

            address evc = types[i] == 1 ? evcAddress : address(0);
            if (types[i] == 1 && evc == address(0)) {
                revert ZeroAddress();
            }

            bytes memory initData = abi.encodeWithSelector(
                FeeVaultV2.initialize.selector,
                underlyingVaults[i],
                defaultFeeRecipient,
                evc,
                types[i],
                address(this)
            );

            ERC1967Proxy proxy = new ERC1967Proxy(feeVaultImplementation, initData);

            address feeVault = address(proxy);
            feeVaults[underlyingVaults[i]] = feeVault;
            vaultTypes[underlyingVaults[i]] = types[i];
            allFeeVaults.push(feeVault);
            feeVaultAddresses[i] = feeVault;

            emit FeeVaultCreated(underlyingVaults[i], feeVault, types[i], defaultFeeRecipient);
        }

        return feeVaultAddresses;
    }

    // ============ View Functions ============

    /**
     * @notice Get FeeVault proxy address for an underlying vault
     * @param underlyingVault Address of the underlying vault
     * @return FeeVault proxy address (address(0) if not created)
     */
    function getFeeVault(address underlyingVault) external view returns (address) {
        return feeVaults[underlyingVault];
    }

    /**
     * @notice Get total number of FeeVaults created
     */
    function getFeeVaultCount() external view returns (uint256) {
        return allFeeVaults.length;
    }

    /**
     * @notice Get all FeeVault proxy addresses
     */
    function getAllFeeVaults() external view returns (address[] memory) {
        return allFeeVaults;
    }

    /**
     * @notice Check if a FeeVault exists for an underlying vault
     */
    function hasFeeVault(address underlyingVault) external view returns (bool) {
        return feeVaults[underlyingVault] != address(0);
    }

    /**
     * @notice Get contract version for upgrade tracking
     */
    function version() external pure returns (string memory) {
        return "2.0.0";
    }

    // ============ Admin Functions ============

    /**
     * @notice Update the FeeVaultV2 implementation for future deployments
     * @dev Does not upgrade existing FeeVaults - use upgradeFeeVault() for those
     */
    function setFeeVaultImplementation(address _implementation) external onlyOwner {
        if (_implementation == address(0)) revert ZeroAddress();

        address oldImpl = feeVaultImplementation;
        feeVaultImplementation = _implementation;

        emit ImplementationUpdated(oldImpl, _implementation);
    }

    /**
     * @notice Update the default fee recipient for future FeeVaults
     * @dev Does not update existing FeeVaults - use updateFeeVaultRecipient() for those
     */
    function setDefaultFeeRecipient(address _feeRecipient) external onlyOwner {
        if (_feeRecipient == address(0)) revert ZeroAddress();

        address oldRecipient = defaultFeeRecipient;
        defaultFeeRecipient = _feeRecipient;

        emit DefaultFeeRecipientUpdated(oldRecipient, _feeRecipient);
    }

    /**
     * @notice Update the EVC address (for Euler vault support)
     * @dev Only affects future FeeVault deployments
     */
    function setEVCAddress(address _evcAddress) external onlyOwner {
        address oldEVC = evcAddress;
        evcAddress = _evcAddress;

        emit EVCAddressUpdated(oldEVC, _evcAddress);
    }

    /**
     * @notice Update fee recipient for an existing FeeVault
     * @param underlyingVault Address of the underlying vault
     * @param newFeeRecipient New fee recipient address
     */
    function updateFeeVaultRecipient(
        address underlyingVault,
        address newFeeRecipient
    ) external onlyOwner {
        address feeVault = feeVaults[underlyingVault];
        if (feeVault == address(0)) revert FeeVaultDoesNotExist();

        FeeVaultV2(feeVault).setFeeRecipient(newFeeRecipient);
    }

    /**
     * @notice Upgrade a FeeVault to a new implementation
     * @param underlyingVault Address of the underlying vault
     * @param newImplementation Address of the new implementation
     */
    function upgradeFeeVault(
        address underlyingVault,
        address newImplementation
    ) external onlyOwner {
        address feeVault = feeVaults[underlyingVault];
        if (feeVault == address(0)) revert FeeVaultDoesNotExist();

        FeeVaultV2(feeVault).upgradeTo(newImplementation);
    }

    /**
     * @notice Upgrade a FeeVault to a new implementation with initialization call
     * @param underlyingVault Address of the underlying vault
     * @param newImplementation Address of the new implementation
     * @param data Initialization data for the new implementation
     */
    function upgradeFeeVaultAndCall(
        address underlyingVault,
        address newImplementation,
        bytes calldata data
    ) external onlyOwner {
        address feeVault = feeVaults[underlyingVault];
        if (feeVault == address(0)) revert FeeVaultDoesNotExist();

        FeeVaultV2(feeVault).upgradeToAndCall(newImplementation, data);
    }

    /**
     * @notice Upgrade all FeeVaults to a new implementation
     * @param newImplementation Address of the new implementation
     */
    function upgradeAllFeeVaults(address newImplementation) external onlyOwner {
        for (uint256 i = 0; i < allFeeVaults.length; i++) {
            FeeVaultV2(allFeeVaults[i]).upgradeTo(newImplementation);
        }
    }

    /**
     * @notice Transfer ownership of a FeeVault
     * @dev Use with caution - this transfers upgrade authority away from factory
     */
    function transferFeeVaultOwnership(
        address underlyingVault,
        address newOwner
    ) external onlyOwner {
        address feeVault = feeVaults[underlyingVault];
        if (feeVault == address(0)) revert FeeVaultDoesNotExist();

        FeeVaultV2(feeVault).transferOwnership(newOwner);
    }

    /**
     * @notice Transfer ownership of this factory
     * @param newOwner Address of the new owner
     */
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();

        address oldOwner = owner;
        owner = newOwner;

        emit OwnershipTransferred(oldOwner, newOwner);
    }
}
