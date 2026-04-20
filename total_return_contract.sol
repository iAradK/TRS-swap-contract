// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

error InvalidPrice();
error StalePrice();
error Unauthorized();
error InvalidStatus();
error InsufficientBalance();
error VaultNotApproved();
error ParamsOutOfRange();

interface IOracle {
    function latestPrice(address asset) external view returns (uint256 price, uint256 updatedAt);
}

interface IERC4626 {
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
}

contract SwapFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant WAD = 1e18;

    enum Status { None, Active, Settled }

    struct Position {
        address buyer;
        address counterparty;
        address asset;
        address reserveVault;
        uint256 size;           // 18-decimal fixed point
        uint256 entryPrice;     // 18-decimal fixed point
        uint256 margin;         // liquid settlement tokens
        uint256 reserve;        // liquid settlement tokens
        uint256 principalInVault; 
        uint256 vaultShares;
        uint64 expiration;
        Status status;
    }

    IERC20 public immutable stablecoin;
    IOracle public immutable oracle;

    uint256 public freshnessThreshold;
    uint256 public safetyGamma; // in BPS

    mapping(address => uint8) public oracleDecimals;
    mapping(address => bool) public approvedVaults;
    mapping(uint256 => Position) public positions;
    uint256 public nextPositionId;

    event PositionOpened(uint256 indexed id, address indexed buyer, uint256 collateral, uint256 size);
    event ReserveAllocated(uint256 indexed id, address indexed vault, uint256 assets);
    event ReserveWithdrawn(uint256 indexed id, uint256 assets);
    event PositionSettled(uint256 indexed id, int256 payoff, uint256 buyerReturned);

    constructor(
        address _oracle,
        address _stablecoin,
        uint256 _freshness,
        uint256 _gamma
    ) Ownable(msg.sender) {
        oracle = IOracle(_oracle);
        stablecoin = IERC20(_stablecoin);
        freshnessThreshold = _freshness;
        safetyGamma = _gamma;
    }

    function configureAsset(address asset, uint8 decimals) external onlyOwner {
        if (decimals > 18) revert ParamsOutOfRange();
        oracleDecimals[asset] = decimals;
    }

    function setVaultApproval(address vault, bool approved) external onlyOwner {
        if (IERC4626(vault).asset() != address(stablecoin)) revert VaultNotApproved();
        approvedVaults[vault] = approved;
    }

    function openPosition(
        address asset,
        address counterparty,
        uint256 collateral,
        uint256 marginRatioBps,
        uint256 duration
    ) external nonReentrant returns (uint256 id) {
        if (marginRatioBps >= BPS_DENOMINATOR || duration == 0) revert ParamsOutOfRange();
        
        uint256 entryPrice = _getFreshPrice(asset, 0);
        stablecoin.safeTransferFrom(msg.sender, address(this), collateral);

        uint256 size = (collateral * WAD) / entryPrice;
        uint256 marginAmount = (collateral * marginRatioBps) / BPS_DENOMINATOR;

        id = nextPositionId++;
        positions[id] = Position({
            buyer: msg.sender,
            counterparty: counterparty,
            asset: asset,
            reserveVault: address(0),
            size: size,
            entryPrice: entryPrice,
            margin: marginAmount,
            reserve: collateral - marginAmount,
            principalInVault: 0,
            vaultShares: 0,
            expiration: uint64(block.timestamp + duration),
            status: Status.Active
        });

        emit PositionOpened(id, msg.sender, collateral, size);
    }

    function allocateReserve(uint256 id, address vault, uint256 amount) external nonReentrant {
        Position storage pos = positions[id];

        if (pos.status != Status.Active) revert InvalidStatus();
        if (msg.sender != pos.buyer) revert Unauthorized();
        if (!approvedVaults[vault]) revert VaultNotApproved();
        if (amount > pos.reserve || pos.vaultShares > 0) revert InsufficientBalance();

        pos.reserveVault = vault;
        pos.reserve -= amount;
        pos.principalInVault = amount;

        stablecoin.forceApprove(vault, amount);
        uint256 shares = IERC4626(vault).deposit(amount, address(this));
        
        pos.vaultShares = shares;
        emit ReserveAllocated(id, vault, amount);
    }

    function checkSafety(uint256 id) external nonReentrant {
        Position storage pos = positions[id];
        if (pos.status != Status.Active || pos.vaultShares == 0) return;

        uint256 currentVal = IERC4626(pos.reserveVault).previewRedeem(pos.vaultShares);
        uint256 threshold = (pos.principalInVault * (BPS_DENOMINATOR - safetyGamma)) / BPS_DENOMINATOR;

        if (currentVal < threshold) {
            _unwindVault(pos);
        }
    }

    function settlePosition(uint256 id) external nonReentrant {
        Position storage pos = positions[id];
        if (pos.status != Status.Active) revert InvalidStatus();
        if (block.timestamp < pos.expiration) revert InvalidStatus();

        uint256 exitPrice = _getFreshPrice(pos.asset, pos.expiration);

        if (pos.vaultShares > 0) {
            _unwindVault(pos);
        }

        int256 payoff = int256((pos.size * exitPrice) / WAD) - int256((pos.size * pos.entryPrice) / WAD);
        
        uint256 totalCollateral = pos.margin + pos.reserve;
        uint256 toCounterparty = 0;
        uint256 toBuyer = totalCollateral;

        if (payoff < 0) {
            uint256 loss = uint256(-payoff);
            toCounterparty = loss > totalCollateral ? totalCollateral : loss;
            toBuyer = totalCollateral - toCounterparty;
        }

        pos.margin = 0;
        pos.reserve = 0;
        pos.status = Status.Settled;

        if (toCounterparty > 0) stablecoin.safeTransfer(pos.counterparty, toCounterparty);
        if (toBuyer > 0) stablecoin.safeTransfer(pos.buyer, toBuyer);

        emit PositionSettled(id, payoff, toBuyer);
    }

    function _unwindVault(Position storage pos) internal {
        uint256 shares = pos.vaultShares;
        pos.vaultShares = 0;
        pos.principalInVault = 0;
        
        uint256 redeemed = IERC4626(pos.reserveVault).redeem(shares, address(this), address(this));
        pos.reserve += redeemed;
        
        emit ReserveWithdrawn(nextPositionId, redeemed); // nextPositionId is a placeholder logic here
    }

    function _getFreshPrice(address asset, uint256 minTs) internal view returns (uint256) {
        (uint256 price, uint256 ts) = oracle.latestPrice(asset);
        
        if (price == 0) revert InvalidPrice();
        if (ts < minTs || ts > block.timestamp) revert StalePrice();
        if (block.timestamp - ts > freshnessThreshold) revert StalePrice();

        uint8 decimals = oracleDecimals[asset];
        return (decimals == 18) ? price : price * (10 ** (18 - decimals));
    }
}