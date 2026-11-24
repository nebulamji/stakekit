// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakeSplitterV2, FoboKey} from "./StakeSplitterV2.sol";
import {QStakeModule} from "./vendor/qhooks/QStakeModule.sol";

interface IRipplesHookLookup {
    function poolIdOfToken(address token) external view returns (bytes32);
}

interface IFoboHookLookup {
    function keyFor(address quote, address token) external view returns (FoboKey memory);
}

/// @title StakeKitV2
/// @notice Staking for any coin on Pons, Ripples and FOBO, paired with an ERC-20 or with native ETH. For a coin,
/// StakeKitV2 deploys QHooks' open staking module (QStakeModule, MIT, the exact reviewed creation code, checked by hash
/// at deployment) through the deterministic deployer at the QHooks marketplace address, and a StakeSplitterV2 that
/// takes the coin's creator fees and sends a fixed share of every fee to that vault. A coin paired with native ETH gets
/// a vault paired with WETH. Stakers stake the coin and earn the fees, streamed over a day.
///
/// The vault's builder share (`FEE_BPS` of what the vault receives, at most 10%) is paid to `FEE_TO` by QHooks' module
/// itself: anyone can call the vault's `claimBuilder()`, and it always pays `FEE_TO`. Nothing else is charged.
/// No owner and no upgrade; the escrow and hooks a splitter may claim from are fixed at deployment.
contract StakeKitV2 {
    address public constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 public constant MODULE_SALT = 0x4028bb8d620d5f742219f423f33c73cdecf5c079517993436b5eaafa412d783f;
    bytes32 public constant QSTAKE_CREATION_HASH = 0xa262e77fafe2c1c90a7f81a3f117f3e82fc1f3e8c62f91a6980e17a702f0b4fe;

    address public immutable FEE_TO;
    uint16 public immutable FEE_BPS;
    address public immutable WETH;
    address public immutable PONS_ESCROW;
    address public immutable FOBO_HOOK;
    /// @notice The Ripples launch hooks a splitter may claim from, fixed at deployment.
    mapping(address => bool) public isRipplesHook;
    address[] public ripplesHooks;

    address[] public splitters;

    event VaultDeployed(address indexed coin, address indexed quote, address vault);
    event Created(address indexed coin, address indexed splitter, address indexed vault, address quote,
        StakeSplitterV2.Adapter adapter, address target, uint16 holderBps, address payee, address creator);

    constructor(address feeTo, uint16 feeBps, address weth, address ponsEscrow, address[] memory ripples, address foboHook) {
        require(feeBps <= 1_000 && (feeTo == address(0)) == (feeBps == 0), "StakeKit: fee");
        require(keccak256(type(QStakeModule).creationCode) == QSTAKE_CREATION_HASH, "StakeKit: module code");
        require(weth.code.length != 0, "StakeKit: weth");
        FEE_TO = feeTo;
        FEE_BPS = feeBps;
        WETH = weth;
        PONS_ESCROW = ponsEscrow;
        FOBO_HOOK = foboHook;
        for (uint256 i; i < ripples.length; ++i) {
            isRipplesHook[ripples[i]] = true;
            ripplesHooks.push(ripples[i]);
        }
    }

    /// @notice The pair currency a coin's vault pays in: WETH for a coin paired with native ETH (address(0)).
    function vaultQuote(address quote) public view returns (address) {
        return quote == address(0) ? WETH : quote;
    }

    /// @notice The staking vault's address for a coin and what it trades against, deployed or not.
    function vaultFor(address coin, address quote) public view returns (address) {
        bytes32 h = keccak256(bytes.concat(bytes1(0xff), bytes20(DEPLOYER), MODULE_SALT, keccak256(_init(coin, vaultQuote(quote)))));
        return address(uint160(uint256(h)));
    }

    /// @notice Deploys the coin's staking vault if it does not exist yet. Anyone can call it.
    function deployVault(address coin, address quote) public returns (address vault) {
        vault = vaultFor(coin, quote);
        if (vault.code.length != 0) return vault;
        (bool ok,) = DEPLOYER.call(bytes.concat(MODULE_SALT, _init(coin, vaultQuote(quote))));
        require(ok && vault.code.length != 0, "StakeKit: vault");
        emit VaultDeployed(coin, vaultQuote(quote), vault);
    }

    /// @notice Makes a splitter for `coin`: `holderBps` of every creator fee goes to the coin's staking vault, the rest
    /// to `payee`. `quote` is what the coin trades against (address(0) for native ETH). `adapter` names where its fees
    /// are claimed: PUSH (target zero), PONS (the Pons escrow), RIPPLES (one of the Ripples hooks, with the coin
    /// launched on it) or FOBO (the FOBO hook). Point the coin's creator fees at the returned splitter to switch it on.
    function create(address coin, address quote, uint16 holderBps, address payee, StakeSplitterV2.Adapter adapter, address target)
        external
        returns (address splitter, address vault)
    {
        uint24 fee;
        int24 spacing;
        if (adapter == StakeSplitterV2.Adapter.PONS) {
            require(target == PONS_ESCROW && target != address(0), "StakeKit: escrow");
        } else if (adapter == StakeSplitterV2.Adapter.RIPPLES) {
            require(isRipplesHook[target] && IRipplesHookLookup(target).poolIdOfToken(coin) != bytes32(0), "StakeKit: ripples");
        } else if (adapter == StakeSplitterV2.Adapter.FOBO) {
            require(target == FOBO_HOOK && target != address(0), "StakeKit: fobo");
            FoboKey memory k = IFoboHookLookup(target).keyFor(quote, coin);
            require(k.currency0 == quote && k.currency1 == coin && k.hooks == target, "StakeKit: fobo key");
            (fee, spacing) = (k.fee, k.tickSpacing);
        } else {
            require(target == address(0), "StakeKit: target");
        }
        vault = deployVault(coin, quote);
        bytes32 salt = keccak256(abi.encode(coin, quote, holderBps, payee, adapter, target, msg.sender));
        splitter = address(new StakeSplitterV2{salt: salt}(coin, quote, vault, WETH, adapter, target, fee, spacing, holderBps, payee));
        splitters.push(splitter);
        emit Created(coin, splitter, vault, quote, adapter, target, holderBps, payee, msg.sender);
    }

    function splitterCount() external view returns (uint256) {
        return splitters.length;
    }

    function ripplesHookCount() external view returns (uint256) {
        return ripplesHooks.length;
    }

    function _init(address coin, address vq) private view returns (bytes memory) {
        return bytes.concat(type(QStakeModule).creationCode, abi.encode(coin, vq, FEE_TO, FEE_BPS));
    }
}
