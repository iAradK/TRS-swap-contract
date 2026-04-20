pragma solidity ^0.8.20;

interface IOracle {
    function latestPrice(address asset) external view returns (uint256 price, uint256 updatedAt);
}

interface IERC4626 {
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
}