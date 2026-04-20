pragma solidity ^0.8.20;

enum Status { None, Active, Settled }

struct Position {
    address buyer;
    address counterparty;
    address asset;
    address reserveVault;
    uint256 size;
    uint256 entryPrice;
    uint256 margin;
    uint256 reserve;
    uint256 principalInVault; 
    uint256 vaultShares;
    uint64 expiration;
    Status status;
}

error InvalidPrice();
error StalePrice();
error Unauthorized();
error InvalidStatus();
error InsufficientBalance();
error VaultNotApproved();
error ParamsOutOfRange();