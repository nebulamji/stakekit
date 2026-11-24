// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedSplitter} from "../src/TimedSplitter.sol";
import {TimedStakeVault} from "../src/TimedStakeVault.sol";
import {IERC20Like, IPonsEscrowLike} from "./PonsFork.t.sol";

interface IPonsCurve {
    function buy(uint256 quoteIn, uint256 minOut, address recipient) external;
    function creatorTaxBalance() external view returns (uint256);
    function sweepFees(uint256) external;
}

interface IPonsAdmin {
    function setCreatorFeeRecipient(address token, address recipient) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function getLaunchedToken(address token) external view returns (address, address, address, address, address, uint256, uint256, uint256,
        uint256, uint256, uint256, uint256, uint256, uint256, uint256);
}

/// The $JAZZ path end to end at the latest block: Pons's owner points $JAZZ's creator fees at a TimedSplitter (its
/// protocol power, 3-day timelock), an outside trader buys $JAZZ, Pons sweeps the tax to the splitter, and `harvest()`
/// funds the TimedStakeVault's members with 20% and pays the City 80%. The plain staking vault gets nothing new.
/// Run: forge test --match-contract TimedSplitterFork --fork-url https://rpc.mainnet.chain.robinhood.com
contract TimedSplitterForkTest is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd; // Pons's 2-of-3 Safe
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant CURVE = 0xEDc210Ba50AC7Ed9939646e98152898F1F865a6f; // $JAZZ's bonding curve (not graduated)
    address constant SWEEP = 0xa1018c1D9655292A2dE0F7dEa9a0F848EaA8cA83;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant OLD_VAULT = 0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d;
    address constant TIMED = 0x280Eef094c68f6d6c33100f7890a25BFFd89f0fB;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;

    function _recipient() internal view returns (address r) {
        (,,, r,,,,,,,,,,,) = IPonsAdmin(FACTORY).getLaunchedToken(JAZZ);
    }

    function test_jazzFeesFundTimedVaultMembers() public {
        TimedSplitter s = new TimedSplitter(TIMED, ESCROW, 2_000, CITY);
        vm.prank(PONS_OWNER);
        IPonsAdmin(FACTORY).setCreatorFeeRecipient(JAZZ, address(s));
        vm.expectRevert();
        IPonsAdmin(FACTORY).executeCreatorFeeRecipientChange(JAZZ); // the timelock holds
        vm.warp(vm.getBlockTimestamp() + 3 days + 1);
        IPonsAdmin(FACTORY).executeCreatorFeeRecipientChange(JAZZ); // anyone, inside the window
        assertEq(_recipient(), address(s), "Pons pays $JAZZ's creator fees to the TimedSplitter");

        // An outside trader buys $JAZZ on its curve; Pons's operator sweeps the creator tax to the new recipient's escrow.
        address trader = makeAddr("trader");
        deal(USDG, trader, 1_000e6);
        vm.startPrank(trader);
        IERC20Like(USDG).approve(CURVE, 1_000e6);
        IPonsCurve(CURVE).buy(1_000e6, 0, trader);
        vm.stopPrank();
        assertGt(IPonsCurve(CURVE).creatorTaxBalance(), 0, "the trade added creator tax");
        vm.prank(SWEEP);
        IPonsCurve(CURVE).sweepFees(0);
        uint256 credited = IPonsEscrowLike(ESCROW).balanceOfToken(address(s), USDG);
        assertGt(credited, 0, "the sweep credits the TimedSplitter");

        uint256 oldVault = IERC20Like(USDG).balanceOf(OLD_VAULT);
        uint256 city = IERC20Like(USDG).balanceOf(CITY);
        uint256 funded = TimedStakeVault(TIMED).funded(1);
        s.harvest();
        uint256 holders = credited * 2_000 / 10_000;
        assertEq(TimedStakeVault(TIMED).funded(1) - funded, holders, "20% into the members-only queue");
        assertEq(IERC20Like(USDG).balanceOf(CITY) - city, credited - holders, "80% to the City");
        assertEq(IERC20Like(USDG).balanceOf(OLD_VAULT), oldVault, "the plain staking vault gets nothing new");
        emit log_named_decimal_uint("credited to the splitter", credited, 6);
        emit log_named_decimal_uint("funded for members", holders, 6);
    }
}
