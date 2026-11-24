`QModuleBase.sol` and `QStakeModule.sol` are QHooks' open staking module, MIT, copied unchanged from
https://qhooks.com/market/src/ (SHA-256 in `SHA256SUMS.qhooks.txt`). Built with QHooks' review settings (solc 0.8.26,
via_ir, 200 runs, cancun, bytecode_hash none), QStakeModule's creation code hashes to
`0xa262e77fafe2c1c90a7f81a3f117f3e82fc1f3e8c62f91a6980e17a702f0b4fe`, the hash QHooks lists for its reviewed module.
StakeKit checks that hash when it is deployed.
