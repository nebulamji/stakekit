// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakeSplitter} from "./StakeSplitter.sol";
import {QStakeModule} from "./vendor/qhooks/QStakeModule.sol";

/// @title StakeKit
/// @notice Staking for any coin. For a coin and its pair, StakeKit deploys QHooks' open staking module (QStakeModule,
/// MIT, the exact reviewed creation code, checked by hash at deployment) through the deterministic deployer at the
/// QHooks marketplace address, and a StakeSplitter that takes the coin's creator fees and sends a fixed share of every
/// fee to that vault. Stakers stake the coin and earn the fees in the pair currency and the coin, streamed over a day.
///
/// The vault's builder share (`FEE_BPS` of what the vault receives, at most 10%) is paid to `FEE_TO` by QHooks' module
/// itself: anyone can call the vault's `claimBuilder()`, and it always pays `FEE_TO`. Nothing else is charged.
/// No owner and no upgrade; the one escrow a splitter may claim from is fixed at deployment.
contract StakeKit {
    /// The deterministic deployer and the QHooks marketplace salt, keccak256("qhooks.module.v1").
    address public constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 public constant MODULE_SALT = 0x4028bb8d620d5f742219f423f33c73cdecf5c079517993436b5eaafa412d783f;
    /// keccak256 of QStakeModule's creation code as QHooks published it (market-modules.json, module id 0).
    bytes32 public constant QSTAKE_CREATION_HASH = 0xa262e77fafe2c1c90a7f81a3f117f3e82fc1f3e8c62f91a6980e17a702f0b4fe;

    address public immutable FEE_TO;
    uint16 public immutable FEE_BPS;
    /// @notice The one fee escrow splitters may claim from (Pons), or zero for push-only.
    address public immutable PONS_ESCROW;

    address[] public splitters;

    event VaultDeployed(address indexed coin, address indexed quote, address vault);
    event Created(address indexed coin, address indexed splitter, address indexed vault, address quote, address escrow,
        uint16 holderBps, address payee, address creator);

    constructor(address feeTo, uint16 feeBps, address ponsEscrow) {
        require(feeBps <= 1_000 && (feeTo == address(0)) == (feeBps == 0), "StakeKit: fee");
        require(keccak256(type(QStakeModule).creationCode) == QSTAKE_CREATION_HASH, "StakeKit: module code");
        FEE_TO = feeTo;
        FEE_BPS = feeBps;
        PONS_ESCROW = ponsEscrow;
    }

    /// @notice The staking vault's address for a coin and its pair, deployed or not.
    function vaultFor(address coin, address quote) public view returns (address) {
        bytes32 h = keccak256(bytes.concat(DEPLOYER_PREFIX, bytes20(DEPLOYER), MODULE_SALT, keccak256(_init(coin, quote))));
        return address(uint160(uint256(h)));
    }

    /// @notice Deploys the coin's staking vault if it does not exist yet. Anyone can call it.
    function deployVault(address coin, address quote) public returns (address vault) {
        vault = vaultFor(coin, quote);
        if (vault.code.length != 0) return vault;
        (bool ok,) = DEPLOYER.call(bytes.concat(MODULE_SALT, _init(coin, quote)));
        require(ok && vault.code.length != 0, "StakeKit: vault");
        emit VaultDeployed(coin, quote, vault);
    }

    /// @notice Makes a splitter for `coin`: `holderBps` of every creator fee goes to the coin's staking vault, the rest
    /// to `payee`. `usePons` makes it claim from the Pons fee escrow; otherwise fees are pushed to it. Point the coin's
    /// creator fees at the returned address to switch it on (on Pons: `transferCreatorFeeRecipient(coin, splitter)`
    /// from the current recipient).
    function create(address coin, address quote, uint16 holderBps, address payee, bool usePons)
        external
        returns (address splitter, address vault)
    {
        require(!usePons || PONS_ESCROW != address(0), "StakeKit: escrow");
        vault = deployVault(coin, quote);
        address escrow = usePons ? PONS_ESCROW : address(0);
        bytes32 salt = keccak256(abi.encode(coin, quote, holderBps, payee, escrow, msg.sender));
        splitter = address(new StakeSplitter{salt: salt}(coin, quote, vault, escrow, holderBps, payee));
        splitters.push(splitter);
        emit Created(coin, splitter, vault, quote, escrow, holderBps, payee, msg.sender);
    }

    function splitterCount() external view returns (uint256) {
        return splitters.length;
    }

    bytes1 private constant DEPLOYER_PREFIX = 0xff;

    function _init(address coin, address quote) private view returns (bytes memory) {
        return bytes.concat(type(QStakeModule).creationCode, abi.encode(coin, quote, FEE_TO, FEE_BPS));
    }
}
