// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedStakeVaultV2} from "../src/TimedStakeVaultV2.sol";
import {JazzFeeRouter} from "../src/JazzFeeRouter.sol";
import {CatPot} from "../src/CatPot.sol";
import {TimedSplitterV2} from "../src/TimedSplitterV2.sol";
import {IPonsAdminF} from "./JazzRouteFork.t.sol";

interface IPonsCreatorF {
    function transferCreatorFeeRecipient(address token, address recipient) external;
}

/// KB 11-26: Pons switches $JAZZ creator fees back to the City wallet (their owner redirect, 3-day timelock), and we can
/// then allocate 20% again ourselves: 2906 points the fees at a TimedSplitterV2, which can hand them back after 7 days.
/// Run: forge test --match-contract RecipientBackFork --fork-url https://rpc.mainnet.chain.robinhood.com
contract RecipientBackForkTest is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant CATS = 0xB3D33Af2cE8cE0792942B487E2213ac665DD83E2;
    address constant REGISTRY = 0x000000006551c19487814612e58FE06813775758;
    address constant TBA_IMPL = 0x41C8f39463A868d3A88af00cd0fe7102F30E44eC;
    address constant OLD_SPLITTER = 0x6cF1456958a7853b4E9114e08b723745fCD857A2;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant RABBY = 0x4830BF3F2C0d554DBDcBa6e60Fa55bfDEa1C4e26;

    function _recipient() internal view returns (address r) {
        (,,, r,,,,,,,,,,,) = IPonsAdminF(FACTORY).getLaunchedToken(JAZZ);
    }

    function test_backToCity_thenTwentyPercentAgain_thenNeverStuck() public {
        assertEq(_recipient(), OLD_SPLITTER, "today: the no-exit splitter holds the fees");

        // Pons: the owner proposes publicly; after 3 days anyone carries it out.
        vm.prank(PONS_OWNER);
        IPonsAdminF(FACTORY).setCreatorFeeRecipient(JAZZ, CITY);
        vm.expectRevert();
        IPonsAdminF(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        vm.warp(vm.getBlockTimestamp() + 3 days + 1);
        IPonsAdminF(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        assertEq(_recipient(), CITY, "fees back with the City wallet");

        // 20% again, whenever we choose: 2906 points the fees at a splitter with an exit. Instant, no Pons.
        address[] memory related = new address[](2);
        (related[0], related[1]) = (CITY, RABBY);
        TimedStakeVaultV2 vault = new TimedStakeVaultV2(JAZZ, USDG);
        CatPot pot = new CatPot(CATS, REGISTRY, TBA_IMPL, bytes32(0), address(vault), related);
        JazzFeeRouter router = new JazzFeeRouter(address(vault), address(pot), RABBY, 6_000, 2_500, 1_000, 500);
        TimedSplitterV2 s = new TimedSplitterV2(address(router), ESCROW, FACTORY, RABBY, 2_000, CITY);
        vm.prank(CITY);
        IPonsCreatorF(FACTORY).transferCreatorFeeRecipient(JAZZ, address(s));
        assertEq(_recipient(), address(s), "the 20% route holds the fees");
        assertEq(s.HOLDER_BPS(), 2_000, "20% to holders, 80% to the City");

        // Never stuck again: 7 days after the exit key proposes, the splitter hands the fees back.
        vm.prank(RABBY);
        s.proposeExit(CITY);
        vm.expectRevert("Splitter: notice");
        s.exit();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        s.exit();
        assertEq(_recipient(), CITY, "fees back with the City wallet, without Pons");
    }
}
