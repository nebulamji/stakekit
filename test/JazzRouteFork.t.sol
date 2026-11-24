// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedStakeVaultV2} from "../src/TimedStakeVaultV2.sol";
import {JazzFeeRouter} from "../src/JazzFeeRouter.sol";
import {CatPot} from "../src/CatPot.sol";
import {TimedSplitterV2} from "../src/TimedSplitterV2.sol";
import {IERC20Like, IPonsEscrowLike} from "./PonsFork.t.sol";

interface IPonsAdminF {
    function setCreatorFeeRecipient(address token, address recipient) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function getLaunchedToken(address token) external view returns (address, address, address, address, address, uint256, uint256, uint256,
        uint256, uint256, uint256, uint256, uint256, uint256, uint256);
}

interface IPonsCurveF {
    function buy(uint256 quoteIn, uint256 minOut, address recipient) external;
    function sweepFees(uint256) external;
}

interface IERC721F {
    function ownerOf(uint256) external view returns (address);
    function transferFrom(address, address, uint256) external;
}

/// The whole $JAZZ route on Robinhood Chain at the latest block: Pons points $JAZZ's creator fees at a TimedSplitterV2,
/// an outside trader buys, Pons sweeps, harvest pays the payee 80% and the router splits the 20% (stakers 60 + operator
/// 10 until set, CatPot 25, qHooks 5 accruing). A staker and an outside-held JazzCat earn over the next epoch; the Cat's
/// earnings land in its real ERC-6551 wallet; a sold Cat forfeits to stakers; the route exits only after 7 days.
/// Run: forge test --match-contract JazzRouteFork --fork-url https://rpc.mainnet.chain.robinhood.com
contract JazzRouteForkTest is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant CURVE = 0xEDc210Ba50AC7Ed9939646e98152898F1F865a6f;
    address constant SWEEP = 0xa1018c1D9655292A2dE0F7dEa9a0F848EaA8cA83;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant CATS = 0xB3D33Af2cE8cE0792942B487E2213ac665DD83E2;
    address constant REGISTRY = 0x000000006551c19487814612e58FE06813775758;
    address constant TBA_IMPL = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant HOUSE_V1 = 0xb7E507034618E122Aef4a032D1678453b3c9f60b;
    address constant HOUSE_V2 = 0xFf122DFEC6029510aA36996ec6f5A67c84d75bDB;
    address constant CAT1_WALLET = 0x1479bE07E26976Fd712db34f7Bc1B8Ac523f806e;
    uint256 constant OUTSIDE_CAT = 569; // held by an outside wallet at the time of writing
    address constant RABBY = 0x4830BF3F2C0d554DBDcBa6e60Fa55bfDEa1C4e26; // KB's exit key and payee (from KB, 11-24)
    address rabby = RABBY;

    TimedStakeVaultV2 vault;
    CatPot pot;
    JazzFeeRouter router;
    TimedSplitterV2 s;

    function _recipient() internal view returns (address r) {
        (,,, r,,,,,,,,,,,) = IPonsAdminF(FACTORY).getLaunchedToken(JAZZ);
    }

    function test_theWholeJazzRoute() public {
        address[] memory related = new address[](5);
        (related[0], related[1], related[2], related[3], related[4]) = (CITY, HOUSE_V1, HOUSE_V2, rabby, CAT1_WALLET);
        vault = new TimedStakeVaultV2(JAZZ, USDG);
        pot = new CatPot(CATS, REGISTRY, TBA_IMPL, bytes32(0), address(vault), related);
        router = new JazzFeeRouter(address(vault), address(pot), rabby, 6_000, 2_500, 1_000, 500);
        s = new TimedSplitterV2(address(router), ESCROW, FACTORY, rabby, 2_000, rabby);
        assertEq(pot.walletOf(1), CAT1_WALLET, "CatPot computes the Cats' real 6551 wallets");

        // Pons points $JAZZ's creator fees at the splitter (its protocol power, 3-day timelock).
        vm.prank(PONS_OWNER);
        IPonsAdminF(FACTORY).setCreatorFeeRecipient(JAZZ, address(s));
        vm.warp(vm.getBlockTimestamp() + 3 days + 1);
        IPonsAdminF(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        assertEq(_recipient(), address(s));

        // A staker locks for a year, and an outside Cat holder registers.
        address alice = makeAddr("alice");
        deal(JAZZ, alice, 5_000_000e18);
        vm.startPrank(alice);
        IERC20Like(JAZZ).approve(address(vault), 5_000_000e18);
        uint256 pos = vault.deposit(5_000_000e18, 365);
        vm.stopPrank();
        address catOwner = IERC721F(CATS).ownerOf(OUTSIDE_CAT);
        vm.assume(!pot.relatedRoot(catOwner));
        vm.prank(catOwner);
        pot.register(OUTSIDE_CAT);

        // An outside trader buys on the curve; Pons's operator sweeps the tax; anyone harvests.
        address trader = makeAddr("trader");
        deal(USDG, trader, 1_000e6);
        vm.startPrank(trader);
        IERC20Like(USDG).approve(CURVE, 1_000e6);
        IPonsCurveF(CURVE).buy(1_000e6, 0, trader);
        vm.stopPrank();
        vm.prank(SWEEP);
        IPonsCurveF(CURVE).sweepFees(0);
        uint256 credited = IPonsEscrowLike(ESCROW).balanceOfToken(address(s), USDG);
        assertGt(credited, 0);
        uint256 rabbyBefore = IERC20Like(USDG).balanceOf(rabby);
        s.harvest();
        uint256 holders = credited * 2_000 / 10_000;
        assertEq(IERC20Like(USDG).balanceOf(rabby) - rabbyBefore, credited - holders, "80% to the payee");
        uint256 toPot = holders * 2_500 / 10_000;
        uint256 toQ = holders * 500 / 10_000;
        assertEq(pot.funded(1), toPot, "25% to CatPot");
        assertEq(router.qhooksOwed(USDG), toQ, "5% accrues for qHooks");
        assertEq(vault.funded(1), holders - toPot - toQ, "60% + the unset operator 10% to stakers");

        // Two epochs later both have earned; the Cat's earnings land in its own wallet.
        vm.warp((vault.nextEpochDay() + 14) * 1 days);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pos;
        vault.claim(ids);
        assertApproxEqAbs(IERC20Like(USDG).balanceOf(alice), holders - toPot - toQ, 4, "the only staker");
        ids[0] = OUTSIDE_CAT;
        address catWallet = pot.walletOf(OUTSIDE_CAT);
        uint256 catWalletBefore = IERC20Like(USDG).balanceOf(catWallet);
        pot.claim(ids);
        assertApproxEqAbs(IERC20Like(USDG).balanceOf(catWallet) - catWalletBefore, toPot, 4, "the only registered Cat, paid into its 6551 wallet");
        assertTrue(catWallet.code.length != 0);

        // More fees; the Cat is sold before its next claim: its unclaimed share goes to stakers.
        deal(USDG, trader, 1_000e6);
        vm.startPrank(trader);
        IERC20Like(USDG).approve(CURVE, 1_000e6);
        IPonsCurveF(CURVE).buy(1_000e6, 0, trader);
        vm.stopPrank();
        vm.prank(SWEEP);
        IPonsCurveF(CURVE).sweepFees(0);
        s.harvest();
        vm.warp((vault.nextEpochDay() + 3) * 1 days);
        address buyer = makeAddr("buyer");
        vm.prank(catOwner);
        IERC721F(CATS).transferFrom(catOwner, buyer, OUTSIDE_CAT);
        uint256 stakersBefore = vault.funded(1);
        uint256 walletBefore = IERC20Like(USDG).balanceOf(catWallet);
        pot.claim(ids);
        assertEq(IERC20Like(USDG).balanceOf(catWallet), walletBefore, "nothing paid after a sale");
        assertGt(vault.funded(1) - stakersBefore, 0, "forfeited to stakers");

        // The route exits only after 7 days' notice, and then without asking Pons.
        address next = makeAddr("next recipient");
        vm.prank(rabby);
        s.proposeExit(next);
        vm.expectRevert("Splitter: notice");
        s.exit();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        s.exit();
        assertEq(_recipient(), next);
    }
}
