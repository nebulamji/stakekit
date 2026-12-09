// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {JazzPayeeSplit} from "../src/JazzPayeeSplit.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

interface ISplitterF {
    function harvest() external;
    function setPayee(address) external;
    function payee() external view returns (address);
    function HOLDER_BPS() external view returns (uint16);
    function vault() external view returns (address);
    function quote() external view returns (address);
    function coin() external view returns (address);
    function received(address) external view returns (uint256);
    function toHolders(address) external view returns (uint256);
    function payeeOwed(address) external view returns (uint256);
}

/// A newer cheatcode than the vendored forge-std lists.
interface IVmEvm {
    function setEvmVersion(string calldata) external;
}

/// $JAZZ's live fee route on Robinhood Chain, forked at the current block: the City wallet signs one setPayee, and from
/// then on a fee splits 20% stakers / 73% City / 7% Cats. Simulated only; nothing is broadcast.
/// Run: forge test --match-contract JazzPayeeSplitFork --fork-url https://rpc.mainnet.chain.robinhood.com -vv
contract JazzPayeeSplitForkTest is Test {
    ISplitterF constant SPLITTER = ISplitterF(0x6cF1456958a7853b4E9114e08b723745fCD857A2);
    address constant VAULT = 0x0E96f2514d87B7B48BE2E4ae506A9dc274B5183d;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;
    address constant CATS = 0x7fe58713770D6fa2999bc7bCd9255e7a4556B09B; // the JAZZ wallet that pays Cats for their work
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951; // the pool manager holds both tokens

    JazzPayeeSplit split;
    address anyone = makeAddr("anyone");

    struct Legs {
        uint256 vault;
        uint256 city;
        uint256 cats;
        uint256 split;
    }

    function setUp() public {
        if (block.chainid != 4663) vm.skip(true);
        // Robinhood Chain's own rules: the City wallet carries 7702 delegation code, which only runs from Prague on
        IVmEvm(address(vm)).setEvmVersion("prague");
        split = new JazzPayeeSplit(CITY, CATS, address(SPLITTER));
        SPLITTER.harvest(); // start from a clean splitter: whatever is waiting now goes to the live payee first
    }

    function _bal(address t) internal view returns (Legs memory) {
        IERC20F k = IERC20F(t);
        return Legs(k.balanceOf(VAULT), k.balanceOf(CITY), k.balanceOf(CATS), k.balanceOf(address(split)));
    }

    /// A fee lands at the splitter (it counts income by balance, whoever sent it).
    function _fee(address t, uint256 amount) internal {
        vm.prank(PM);
        IERC20F(t).transfer(address(SPLITTER), amount);
    }

    /// Before the switch. Once KB has signed it, the live payee is the deployed contract and this case no longer applies.
    modifier beforeSwitch() {
        if (SPLITTER.payee() != CITY) {
            emit log("the switch is live: the old 80% route is gone");
            vm.skip(true);
        }
        _;
    }

    /// The one signature. After the live switch the payee is a contract, which the fork still has to re-point for the test.
    function _switch() internal {
        vm.prank(SPLITTER.payee());
        SPLITTER.setPayee(address(split));
        assertEq(SPLITTER.payee(), address(split));
    }

    function _old(address t, uint256 fee) internal {
        Legs memory b = _bal(t);
        _fee(t, fee);
        vm.prank(anyone);
        SPLITTER.harvest();
        Legs memory a = _bal(t);
        uint256 holders = fee * 2_000 / 10_000;
        assertEq(a.vault - b.vault, holders, "before: 20% to stakers");
        assertEq(a.city - b.city, fee - holders, "before: 80% to the City");
        assertEq(a.cats, b.cats, "before: nothing to the Cats");
        console2.log("before: fee, stakers, City", fee, a.vault - b.vault, a.city - b.city);
    }

    function _new(address t, uint256 fee) internal {
        Legs memory b = _bal(t);
        uint256 r0 = SPLITTER.received(t);
        uint256 h0 = SPLITTER.toHolders(t);
        _fee(t, fee);
        vm.prank(anyone);
        SPLITTER.harvest();
        uint256 holders = fee * 2_000 / 10_000;
        assertEq(SPLITTER.received(t) - r0, fee, "the splitter counted exactly this fee");
        assertEq(SPLITTER.toHolders(t) - h0, holders);
        Legs memory m = _bal(t);
        assertEq(m.vault - b.vault, holders, "20% to stakers, unchanged");
        assertEq(m.split - b.split, fee - holders, "80% waits in the split");
        assertEq(m.city, b.city);
        assertEq(m.cats, b.cats);
        vm.prank(anyone);
        split.push(t);
        Legs memory a = _bal(t);
        uint256 cats = (fee - holders) * 875 / 10_000;
        uint256 city = fee - holders - cats;
        assertEq(a.vault, m.vault, "the push does not touch the stakers");
        assertEq(a.city - b.city, city, "73% to the City, to the wei");
        assertEq(a.cats - b.cats, cats, "7% to the Cats, to the wei");
        assertEq(a.split, b.split, "nothing stranded");
        // rounding never moves more than two base units off the exact 73 / 7, and never in the Cats' favour at the City's cost
        assertApproxEqAbs(city, fee * 73 / 100, 2);
        assertApproxEqAbs(cats, fee * 7 / 100, 2);
        console2.log("after: fee, stakers", fee, holders);
        console2.log("after: City, Cats", city, cats);
    }

    function test_live_isWhatThisExpects() public view {
        assertEq(SPLITTER.vault(), VAULT);
        assertEq(SPLITTER.HOLDER_BPS(), 2_000);
        assertEq(SPLITTER.quote(), USDG);
        assertEq(SPLITTER.coin(), JAZZ);
        assertEq(CATS.code.length, 0, "the Cats wallet is a plain wallet");
    }

    function test_fork_usdg_before80_after73and7() public beforeSwitch {
        _old(USDG, 100e6);
        _switch();
        _new(USDG, 100e6);
        _new(USDG, 9_418_673); // the size of a real harvest (tx 0x538a…8217), which does not divide evenly
        _new(USDG, 1);
        _new(USDG, 99);
    }

    function test_fork_jazz_before80_after73and7() public beforeSwitch {
        _old(JAZZ, 12_345.678901234567890123e18);
        _switch();
        _new(JAZZ, 12_345.678901234567890123e18);
    }

    function testFuzz_fork_usdg(uint64 fee) public {
        fee = uint64(bound(fee, 1, 5_000e6));
        _switch();
        _new(USDG, fee);
    }

    /// What was owed to the old payee and not yet paid goes to the new one; nothing is lost across the switch.
    function test_fork_feesWaitingAcrossTheSwitch() public beforeSwitch {
        _fee(USDG, 50e6);
        _switch();
        Legs memory b = _bal(USDG);
        SPLITTER.harvest();
        split.push(USDG);
        Legs memory a = _bal(USDG);
        assertEq(a.vault - b.vault, 10e6);
        assertEq(a.city - b.city, 36.5e6);
        assertEq(a.cats - b.cats, 3.5e6);
        assertEq(SPLITTER.payeeOwed(USDG), 0);
    }

    /// ETH: the live splitter never pays ETH ($JAZZ's pair is USDG), so this is ETH sent straight to the split. The City
    /// wallet is paid through its own live 7702 code.
    function test_fork_eth_toTheLiveCityWallet() public {
        assertEq(bytes3(CITY.code), bytes3(hex"ef0100"), "2906 carries a 7702 delegation");
        uint256 c0 = CITY.balance;
        uint256 k0 = CATS.balance;
        vm.deal(anyone, 1 ether);
        vm.prank(anyone);
        (bool ok,) = address(split).call{value: 1 ether}("");
        assertTrue(ok);
        vm.prank(anyone);
        split.pushETH();
        assertEq(CITY.balance - c0, 0.9125 ether);
        assertEq(CATS.balance - k0, 0.0875 ether);
        assertEq(address(split).balance, 0);
    }

    /// The splitter's own rules hold after the switch: nobody can move the payee directly, and only 2906 can through the split.
    function test_fork_afterTheSwitch_only2906MovesIt() public {
        _switch();
        address[3] memory who = [CITY, CATS, anyone];
        for (uint256 i; i < who.length; i++) {
            vm.prank(who[i]);
            vm.expectRevert("Splitter: payee");
            SPLITTER.setPayee(who[i]);
            if (who[i] == CITY) continue;
            vm.prank(who[i]);
            vm.expectRevert("Split: City only");
            split.movePayee(who[i]);
        }
        assertEq(SPLITTER.payee(), address(split));

        // a fee already in the split stays 73 / 7; a fee after the move goes where 2906 pointed it
        _fee(USDG, 100e6);
        SPLITTER.harvest();
        vm.prank(CITY);
        split.movePayee(CITY);
        assertEq(SPLITTER.payee(), CITY);
        Legs memory b = _bal(USDG);
        split.push(USDG);
        Legs memory a = _bal(USDG);
        assertEq(a.city - b.city, 73e6);
        assertEq(a.cats - b.cats, 7e6);
        _old(USDG, 100e6); // back to 20 / 80
    }

    function test_fork_nothingWaiting_isANoOp() public {
        _switch();
        SPLITTER.harvest();
        split.push(USDG);
        split.push(JAZZ);
        split.pushETH();
        Legs memory b = _bal(USDG);
        SPLITTER.harvest();
        split.push(USDG);
        Legs memory a = _bal(USDG);
        assertEq(a.vault, b.vault);
        assertEq(a.city, b.city);
        assertEq(a.cats, b.cats);
    }
}
