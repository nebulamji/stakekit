// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface IERC6551Registry {
    function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId) external view returns (address);
}

/// A JazzCat's payee: the address its sales (x402 reads of its call history, its intel) are paid to. A minimal clone
/// that holds what it is paid until anyone flushes it through CatPayees; it moves funds only when its factory says so,
/// and only to the Cat's own wallet and the City's fee leg.
contract CatPayee {
    address public immutable factory;

    error NotFactory();
    error Payment();

    constructor() {
        factory = msg.sender;
    }

    receive() external payable {}

    function pay(address token, address to, uint256 amount) external {
        if (msg.sender != factory) revert NotFactory();
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert Payment();
        } else {
            (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20Min.transfer.selector, to, amount));
            if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert Payment();
        }
    }
}

/// One payee per JazzCat, known before anyone deploys it: x402 and any wallet can pay a Cat's payee address from day
/// one. flush(cat, token) deploys the payee if needed and splits its whole balance of a token (or ETH): 90% to the
/// Cat's own ERC-6551 wallet (it goes with the Cat when it sells) and 10% to the City's fee leg (JazzFeeFlow, whose
/// auction sells it for $JAZZ that is burned). Anyone can flush. No owner, no admin, no way to change the split or the
/// payees; the Cat takes the rounding remainder, so nothing is ever stranded.
contract CatPayees {
    IERC6551Registry public constant REGISTRY = IERC6551Registry(0x000000006551c19487814612e58FE06813775758);
    uint16 public constant CITY_BPS = 1000;

    address public immutable accountImpl;
    address public immutable collection;
    address public immutable city;
    address public immutable payeeImpl;
    bool private entered;

    error Config();
    error Empty();
    error Deploy();
    error Reentry();

    event PayeeDeployed(uint256 indexed cat, address payee);
    event Flushed(uint256 indexed cat, address indexed token, address payee, address wallet, uint256 toCat, uint256 toCity);

    constructor(address accountImpl_, address collection_, address city_) {
        if (accountImpl_ == address(0) || collection_ == address(0) || city_ == address(0)) revert Config();
        accountImpl = accountImpl_;
        collection = collection_;
        city = city_;
        payeeImpl = address(new CatPayee());
    }

    /// The Cat's own wallet: its ERC-6551 account (AccountV3, salt 0) on this chain.
    function walletOf(uint256 cat) public view returns (address) {
        return REGISTRY.account(accountImpl, bytes32(0), block.chainid, collection, cat);
    }

    /// The EIP-1167 clone of the payee implementation; its CREATE2 address is fixed by this factory and the Cat.
    function _initcode() internal view returns (bytes memory) {
        return abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", payeeImpl, hex"5af43d82803e903d91602b57fd5bf3");
    }

    function payeeOf(uint256 cat) public view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(cat), keccak256(_initcode()))))));
    }

    function flush(uint256 cat, address token) external returns (uint256 toCat, uint256 toCity) {
        if (entered) revert Reentry();
        entered = true;
        address payee = payeeOf(cat);
        if (payee.code.length == 0) {
            bytes memory code = _initcode();
            address got;
            assembly {
                got := create2(0, add(code, 0x20), mload(code), cat)
            }
            if (got != payee) revert Deploy();
            emit PayeeDeployed(cat, payee);
        }
        uint256 balance = token == address(0) ? payee.balance : IERC20Min(token).balanceOf(payee);
        if (balance == 0) revert Empty();
        toCity = balance * CITY_BPS / 10000;
        toCat = balance - toCity;
        address wallet = walletOf(cat);
        if (toCity != 0) CatPayee(payable(payee)).pay(token, city, toCity);
        CatPayee(payable(payee)).pay(token, wallet, toCat);
        entered = false;
        emit Flushed(cat, token, payee, wallet, toCat, toCity);
    }
}
