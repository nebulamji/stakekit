// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20G {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @title JazzGasForwarder
/// @notice The flywheel's gas leg (KB 11-26: 1% of $JAZZ fees from City Jobs and 1% from the burn auction "= gas station").
/// JazzFlywheelSplitter v3 pays 2% of every fee here. Anyone may `forward()` what it holds to the gas station that
/// keeps the City's agents running (Cat Calls, Patron Cards, receipts). The splitter is ownerless and can never change
/// who it pays, so this forwarder sits in between: the JazzCats Safe can re-point it if a gas key is ever rotated,
/// and nothing else can move funds. Any $JAZZ that reaches it goes to JazzFeeFlow to be burned, never sold for gas.
contract JazzGasForwarder {
    address public immutable USDG;
    address public immutable JAZZ;
    address public immutable FEE_FLOW;
    address public owner;
    address public target;

    event Forwarded(address indexed to, uint256 eth, uint256 usdg);
    event Burned(uint256 jazz);
    event TokenForwarded(address indexed token, address indexed to, uint256 amount);
    event TargetSet(address target);
    event OwnerSet(address owner);

    error NotOwner();
    error BadConfig();
    error TransferFailed();

    constructor(address usdg, address jazz, address feeFlow, address owner_, address target_) {
        if (usdg == address(0) || jazz == address(0) || feeFlow == address(0) || owner_ == address(0) || target_ == address(0)) {
            revert BadConfig();
        }
        (USDG, JAZZ, FEE_FLOW, owner, target) = (usdg, jazz, feeFlow, owner_, target_);
        emit OwnerSet(owner_);
        emit TargetSet(target_);
    }

    receive() external payable {}

    /// @notice Send everything held to the gas station: ETH and USDG to the target, $JAZZ to JazzFeeFlow. Anyone, any time.
    function forward() external {
        address to = target;
        uint256 eth = address(this).balance;
        uint256 usdg = IERC20G(USDG).balanceOf(address(this));
        uint256 jazz = IERC20G(JAZZ).balanceOf(address(this));
        if (eth != 0) {
            (bool ok,) = to.call{value: eth}("");
            if (!ok) revert TransferFailed();
        }
        if (usdg != 0 && !IERC20G(USDG).transfer(to, usdg)) revert TransferFailed();
        if (jazz != 0) {
            if (!IERC20G(JAZZ).transfer(FEE_FLOW, jazz)) revert TransferFailed();
            emit Burned(jazz);
        }
        emit Forwarded(to, eth, usdg);
    }

    /// @notice Any other token that lands here goes to the gas station too ($JAZZ still goes to be burned).
    function forwardToken(address token) external {
        uint256 amt = IERC20G(token).balanceOf(address(this));
        if (amt == 0) return;
        address to = token == JAZZ ? FEE_FLOW : target;
        if (!IERC20G(token).transfer(to, amt)) revert TransferFailed();
        emit TokenForwarded(token, to, amt);
    }

    /// @notice Re-point the gas station (the JazzCats Safe only).
    function setTarget(address target_) external {
        if (msg.sender != owner) revert NotOwner();
        if (target_ == address(0)) revert BadConfig();
        target = target_;
        emit TargetSet(target_);
    }

    function setOwner(address owner_) external {
        if (msg.sender != owner) revert NotOwner();
        if (owner_ == address(0)) revert BadConfig();
        owner = owner_;
        emit OwnerSet(owner_);
    }
}
