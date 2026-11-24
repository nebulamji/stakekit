// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakeSplitterV2, FoboKey} from "./StakeSplitterV2.sol";
import {StakeFeeRouter} from "./StakeFeeRouter.sol";
import {QStakeModule} from "./vendor/qhooks/QStakeModule.sol";

/// @title StakeKitV3
/// @notice Staking for any coin on Pons, Ripples and FOBO, paired with an ERC-20 or with native ETH, as StakeKitV2, with
/// one change: every vault's builder share (10% of what its stakers receive) is paid to a StakeFeeRouter this factory
/// deploys, which splits it 70% New Jazz City, 20% the coin's bringer, 10% QHooks. A bringer is named only on a setup
/// signed by the coin's current creator-fee recipient (the one wallet that can point the coin's fees at a splitter), so
/// nobody can claim another project's coin.
///
/// The vault is QHooks' open staking module (QStakeModule, MIT, the exact reviewed creation code, checked by hash),
/// deployed through the deterministic deployer at the QHooks marketplace address. A coin paired with native ETH gets a
/// vault paired with WETH. No owner and no upgrade; the escrow and hooks a splitter may claim from are fixed here.
contract StakeKitV3 {
    address public constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 public constant MODULE_SALT = 0x4028bb8d620d5f742219f423f33c73cdecf5c079517993436b5eaafa412d783f;
    bytes32 public constant QSTAKE_CREATION_HASH = 0xa262e77fafe2c1c90a7f81a3f117f3e82fc1f3e8c62f91a6980e17a702f0b4fe;
    uint16 public constant FEE_BPS = 1_000;

    /// @notice The vaults' builder: splits every builder share 70 / 20 / 10.
    address public immutable ROUTER;
    address public immutable WETH;
    address public immutable PONS_FACTORY;
    address public immutable PONS_ESCROW;
    address public immutable FOBO_HOOK;
    mapping(address => bool) public isRipplesHook;
    address[] public ripplesHooks;

    address[] public splitters;

    event VaultDeployed(address indexed coin, address indexed quote, address vault);
    event Created(address indexed coin, address indexed splitter, address indexed vault, address quote,
        StakeSplitterV2.Adapter adapter, address target, uint16 holderBps, address payee, address creator, address bringer);

    constructor(address njc, address weth, address ponsFactory, address ponsEscrow, address[] memory ripples, address foboHook) {
        require(keccak256(type(QStakeModule).creationCode) == QSTAKE_CREATION_HASH, "StakeKit: module code");
        require(weth.code.length != 0, "StakeKit: weth");
        ROUTER = address(new StakeFeeRouter(njc));
        WETH = weth;
        PONS_FACTORY = ponsFactory;
        PONS_ESCROW = ponsEscrow;
        FOBO_HOOK = foboHook;
        for (uint256 i; i < ripples.length; ++i) {
            isRipplesHook[ripples[i]] = true;
            ripplesHooks.push(ripples[i]);
        }
    }

    function vaultQuote(address quote) public view returns (address) {
        return quote == address(0) ? WETH : quote;
    }

    /// @notice The staking vault's address for a coin and what it trades against, deployed or not.
    function vaultFor(address coin, address quote) public view returns (address) {
        bytes32 h = keccak256(bytes.concat(bytes1(0xff), bytes20(DEPLOYER), MODULE_SALT, keccak256(_init(coin, vaultQuote(quote)))));
        return address(uint160(uint256(h)));
    }

    /// @notice Deploys the coin's staking vault if it does not exist yet, and registers it with the router. Anyone can call it.
    function deployVault(address coin, address quote) public returns (address vault) {
        vault = vaultFor(coin, quote);
        if (vault.code.length == 0) {
            (bool ok,) = DEPLOYER.call(bytes.concat(MODULE_SALT, _init(coin, vaultQuote(quote))));
            require(ok && vault.code.length != 0, "StakeKit: vault");
            emit VaultDeployed(coin, vaultQuote(quote), vault);
        }
        StakeFeeRouter(ROUTER).registerVault(vault);
    }

    /// @notice Makes a splitter for `coin`: `holderBps` of every creator fee goes to the coin's staking vault, the rest
    /// to `payee`. `quote` is what the coin trades against (address(0) for native ETH). `adapter` names where its fees
    /// are claimed: PUSH (target zero), PONS (the Pons escrow), RIPPLES (one of the Ripples hooks, with the coin launched
    /// on it) or FOBO (the FOBO hook). `bringer` (who integrated the coin) is recorded for the coin's vault only when the
    /// caller is the coin's current creator-fee recipient and the vault has no bringer yet. Point the coin's creator fees
    /// at the returned splitter to switch it on.
    function create(address coin, address quote, uint16 holderBps, address payee, StakeSplitterV2.Adapter adapter, address target, address bringer)
        external
        returns (address splitter, address vault)
    {
        uint24 fee;
        int24 spacing;
        if (adapter == StakeSplitterV2.Adapter.PONS) {
            require(target == PONS_ESCROW && target != address(0), "StakeKit: escrow");
        } else if (adapter == StakeSplitterV2.Adapter.RIPPLES) {
            require(isRipplesHook[target] && _ripplesPool(target, coin) != bytes32(0), "StakeKit: ripples");
        } else if (adapter == StakeSplitterV2.Adapter.FOBO) {
            require(target == FOBO_HOOK && target != address(0), "StakeKit: fobo");
            FoboKey memory k = IFoboHookV3(target).keyFor(quote, coin);
            require(k.currency0 == quote && k.currency1 == coin && k.hooks == target, "StakeKit: fobo key");
            (fee, spacing) = (k.fee, k.tickSpacing);
        } else {
            require(target == address(0), "StakeKit: target");
        }
        vault = deployVault(coin, quote);
        bytes32 salt = keccak256(abi.encode(coin, quote, holderBps, payee, adapter, target, msg.sender));
        splitter = address(new StakeSplitterV2{salt: salt}(coin, quote, vault, WETH, adapter, target, fee, spacing, holderBps, payee));
        splitters.push(splitter);
        if (bringer != address(0) && msg.sender == recipientOf(coin, quote, adapter, target)) StakeFeeRouter(ROUTER).setBringer(vault, bringer);
        emit Created(coin, splitter, vault, quote, adapter, target, holderBps, payee, msg.sender, bringer);
    }

    /// @notice The wallet that receives `coin`'s creator fees on its launchpad today (zero for PUSH or if unreadable).
    function recipientOf(address coin, address quote, StakeSplitterV2.Adapter adapter, address target) public view returns (address r) {
        if (adapter == StakeSplitterV2.Adapter.PONS) {
            (bool ok, bytes memory d) = PONS_FACTORY.staticcall(abi.encodeWithSignature("getLaunchedToken(address)", coin));
            if (ok && d.length >= 128) r = _word(d, 3);
        } else if (adapter == StakeSplitterV2.Adapter.RIPPLES) {
            bytes32 pid = _ripplesPool(target, coin);
            (bool ok, bytes memory d) = target.staticcall(abi.encodeWithSignature("configOf(bytes32)", pid));
            if (ok && d.length >= 480) r = _word(d, 14);
        } else if (adapter == StakeSplitterV2.Adapter.FOBO) {
            FoboKey memory k = IFoboHookV3(target).keyFor(quote, coin);
            (bool ok, bytes memory d) = target.staticcall(abi.encodeWithSignature("pools(bytes32)", keccak256(abi.encode(k))));
            if (ok && d.length >= 64) r = _word(d, 1);
        }
    }

    function splitterCount() external view returns (uint256) {
        return splitters.length;
    }

    function ripplesHookCount() external view returns (uint256) {
        return ripplesHooks.length;
    }

    function _ripplesPool(address hook, address coin) private view returns (bytes32 pid) {
        (bool ok, bytes memory d) = hook.staticcall(abi.encodeWithSignature("poolIdOfToken(address)", coin));
        if (ok && d.length >= 32) pid = abi.decode(d, (bytes32));
    }

    function _word(bytes memory d, uint256 i) private pure returns (address a) {
        assembly {
            a := and(mload(add(add(d, 32), mul(i, 32))), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }

    function _init(address coin, address vq) private view returns (bytes memory) {
        return bytes.concat(type(QStakeModule).creationCode, abi.encode(coin, vq, ROUTER, FEE_BPS));
    }
}

interface IFoboHookV3 {
    function keyFor(address quote, address token) external view returns (FoboKey memory);
}
