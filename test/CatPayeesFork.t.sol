// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Test} from "forge-std/Test.sol";
import {CatPayees, CatPayee, IERC20Min} from "../src/CatPayees.sol";

/// Against Robinhood Chain: the real ERC-6551 registry, AccountV3, JazzCats Genesis, USDG and JazzFeeFlow.
///   forge test --match-contract CatPayeesFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract CatPayeesForkTest is Test {
    address constant ACCOUNT_V3 = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    address constant GENESIS = 0xB3D33Af2cE8cE0792942B487E2213ac665DD83E2;
    address constant FLOW = 0x338363c90595b8a35539c5F232108Cb4090f0d8e;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant CAT1_WALLET = 0x1479bE07E26976Fd712db34f7Bc1B8Ac523f806e;
    CatPayees f;

    function setUp() public {
        f = new CatPayees(ACCOUNT_V3, GENESIS, FLOW);
    }

    function test_fork_catOnesWalletIsItsRealWallet() public view {
        assertEq(f.walletOf(1), CAT1_WALLET);
    }

    function test_fork_usdgPaidToTheCounterfactualPayeeSplits90To10() public {
        address p = f.payeeOf(1);
        assertEq(p.code.length, 0, "known before anyone deploys it");
        deal(USDG, p, 10_000_001); // what x402 would leave there
        uint256 w0 = IERC20Min(USDG).balanceOf(CAT1_WALLET);
        uint256 c0 = IERC20Min(USDG).balanceOf(FLOW);
        (uint256 toCat, uint256 toCity) = f.flush(1, USDG);
        assertEq(toCity, 1_000_000); assertEq(toCat, 9_000_001, "the Cat takes the remainder");
        assertEq(IERC20Min(USDG).balanceOf(CAT1_WALLET) - w0, toCat);
        assertEq(IERC20Min(USDG).balanceOf(FLOW) - c0, toCity);
        assertEq(IERC20Min(USDG).balanceOf(p), 0);
        assertGt(p.code.length, 0);
        vm.expectRevert(CatPayees.Empty.selector);
        f.flush(1, USDG);
        // paid again later, flushed again by anyone
        deal(USDG, p, 50);
        vm.prank(address(0xBEEF));
        (toCat, toCity) = f.flush(1, USDG);
        assertEq(toCity, 5); assertEq(toCat, 45);
    }

    function test_fork_ethAndOtherCats_andOnlyTheFactoryMovesFunds() public {
        address p2 = f.payeeOf(2);
        assertTrue(p2 != f.payeeOf(1));
        vm.deal(p2, 1 ether);
        address w2 = f.walletOf(2);
        uint256 w0 = w2.balance;
        uint256 c0 = FLOW.balance;
        f.flush(2, address(0));
        assertEq(w2.balance - w0, 0.9 ether); assertEq(FLOW.balance - c0, 0.1 ether);
        vm.expectRevert(CatPayee.NotFactory.selector);
        CatPayee(payable(p2)).pay(address(0), address(this), 0);
    }
}
