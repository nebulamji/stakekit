// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {JazzPayeeSplit} from "../src/JazzPayeeSplit.sol";
import {StakeSplitterV2} from "../src/StakeSplitterV2.sol";

contract TokenP {
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public frozen; // a payee the token refuses, like a frozen USDG address
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function freeze(address who, bool f) external { frozen[who] = f; }
    function transfer(address to, uint256 a) public virtual returns (bool) {
        require(!frozen[to], "frozen");
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// Returns false instead of reverting, and moves nothing.
contract FalseTokenP is TokenP {
    function transfer(address to, uint256 a) public override returns (bool) {
        if (frozen[to]) return false;
        return super.transfer(to, a);
    }
}

/// Returns nothing at all (USDT's shape), so it can't inherit a returning transfer.
contract SilentTokenP {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function transfer(address to, uint256 a) external {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
    }
}

/// Answers transfer with a short or nonsense word after moving nothing.
contract OddTokenP is TokenP {
    bytes answer;
    function setAnswer(bytes calldata a) external { answer = a; }
    function transfer(address, uint256) public view override returns (bool) {
        bytes memory a = answer;
        assembly { return(add(a, 32), mload(a)) }
    }
}

/// Calls back into push while it is being pushed.
contract ReenterTokenP is TokenP {
    JazzPayeeSplit s;
    bool public blocked;
    function arm(JazzPayeeSplit s_) external { s = s_; }
    function transfer(address to, uint256 a) public override returns (bool) {
        try s.push(address(this)) {} catch { blocked = true; }
        return super.transfer(to, a);
    }
}

contract WalletP {
    bool public open = true;
    function set(bool o) external { open = o; }
    receive() external payable { require(open, "closed"); }
}

/// A wallet that tries to push again when it is paid ETH.
contract ReenterWalletP {
    bool public blocked;
    receive() external payable {
        try JazzPayeeSplit(payable(msg.sender)).pushETH() {} catch { blocked = true; }
    }
}

contract WethP is TokenP {
    function deposit() external payable { balanceOf[msg.sender] += msg.value; }
}

contract VaultP { function sync() external {} }

/// The splitter's payee rule, alone: only the payee can move it.
contract SplitterP {
    address public payee;
    constructor(address p) { payee = p; }
    function adopt(address p) external { payee = p; }
    function setPayee(address to) external {
        require(msg.sender == payee && to != address(0), "Splitter: payee");
        payee = to;
    }
}

contract JazzPayeeSplitTest is Test {
    address city = makeAddr("city");
    address cats = makeAddr("cats");
    address anyone = makeAddr("anyone");
    JazzPayeeSplit s;
    TokenP t;
    SplitterP fees;

    event Pushed(address indexed asset, uint256 amount, uint256 city, uint256 cats);
    event Paid(address indexed to, address indexed asset, uint256 amount);
    event Unpaid(address indexed to, address indexed asset, uint256 amount);

    function setUp() public {
        fees = new SplitterP(city);
        s = new JazzPayeeSplit(city, cats, address(fees));
        t = new TokenP();
    }

    function test_legsAreFixedAndAddUp() public view {
        assertEq(s.CITY(), city);
        assertEq(s.CATS(), cats);
        assertEq(s.CITY_BPS(), 9_125);
        assertEq(s.CATS_BPS(), 875);
        assertEq(s.CITY_BPS() + s.CATS_BPS(), 10_000);
        // of the splitter's 80%: 73% and 7% of the whole fee
        assertEq(8_000 * s.CITY_BPS() / 10_000, 7_300);
        assertEq(8_000 * s.CATS_BPS() / 10_000, 700);
    }

    function test_constructorRefusesBadWallets() public {
        vm.expectRevert("Split: wallets");
        new JazzPayeeSplit(address(0), cats, address(fees));
        vm.expectRevert("Split: wallets");
        new JazzPayeeSplit(city, address(0), address(fees));
        vm.expectRevert("Split: wallets");
        new JazzPayeeSplit(city, city, address(fees));
        vm.expectRevert("Split: splitter");
        new JazzPayeeSplit(city, cats, address(0));
        vm.expectRevert("Split: splitter");
        new JazzPayeeSplit(city, cats, anyone);
    }

    function test_push_byAnyone_splitsAndLeavesNothing() public {
        t.mint(address(s), 80e6); // the 80% of a 100 USDG fee
        vm.expectEmit(true, false, false, true, address(s));
        emit Pushed(address(t), 80e6, 73e6, 7e6);
        vm.expectEmit(true, true, false, true, address(s));
        emit Paid(city, address(t), 73e6);
        vm.expectEmit(true, true, false, true, address(s));
        emit Paid(cats, address(t), 7e6);
        vm.prank(anyone);
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6);
        assertEq(t.balanceOf(cats), 7e6);
        assertEq(t.balanceOf(address(s)), 0);
        assertEq(t.balanceOf(anyone), 0);
    }

    function test_roundingGoesToTheCity() public {
        t.mint(address(s), 11); // 11 * 875 / 10000 = 0.96
        s.push(address(t));
        assertEq(t.balanceOf(city), 11);
        assertEq(t.balanceOf(cats), 0);
        t.mint(address(s), 12); // 1.05
        s.push(address(t));
        assertEq(t.balanceOf(city), 11 + 11);
        assertEq(t.balanceOf(cats), 1);
        assertEq(t.balanceOf(address(s)), 0);
    }

    function testFuzz_push_exactToTheWei(uint128 a) public {
        t.mint(address(s), a);
        s.push(address(t));
        assertEq(t.balanceOf(cats), uint256(a) * 875 / 10_000);
        assertEq(t.balanceOf(city), uint256(a) - uint256(a) * 875 / 10_000);
        assertEq(t.balanceOf(address(s)), 0, "nothing stranded");
    }

    function test_nothingHeld_isANoOp() public {
        vm.recordLogs();
        s.push(address(t));
        s.pushETH();
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_push_needsAToken() public {
        vm.deal(address(s), 1 ether);
        vm.expectRevert();
        s.push(address(0)); // ETH goes only through pushETH
        vm.expectRevert();
        s.push(anyone); // no code
        assertEq(address(s).balance, 1 ether);
    }

    function test_eth_byAnyone() public {
        vm.deal(anyone, 2 ether);
        vm.prank(anyone);
        (bool ok,) = address(s).call{value: 1 ether + 1}("");
        assertTrue(ok, "accepts a plain ETH call, as the splitter sends it");
        vm.prank(anyone);
        s.pushETH();
        assertEq(cats.balance, 0.0875 ether);
        assertEq(city.balance, 0.9125 ether + 1);
        assertEq(address(s).balance, 0);
    }

    function test_frozenCats_cityStillPaid_thenCatsGetExactlyTheirs() public {
        t.freeze(cats, true);
        t.mint(address(s), 80e6);
        vm.expectEmit(true, true, false, true, address(s));
        emit Unpaid(cats, address(t), 7e6);
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6, "the City is paid all the same");
        assertEq(s.catsOwed(address(t)), 7e6);
        assertEq(s.cityOwed(address(t)), 0);

        s.push(address(t)); // nothing new: what the Cats are owed is never split again
        assertEq(t.balanceOf(city), 73e6);
        assertEq(s.catsOwed(address(t)), 7e6);

        t.mint(address(s), 160e6); // more arrives while they are still frozen
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6 + 146e6);
        assertEq(s.catsOwed(address(t)), 21e6);

        t.freeze(cats, false);
        s.push(address(t));
        assertEq(t.balanceOf(cats), 21e6);
        assertEq(s.catsOwed(address(t)), 0);
        assertEq(t.balanceOf(address(s)), 0);
    }

    function test_frozenCity_catsStillPaid() public {
        t.freeze(city, true);
        t.mint(address(s), 80e6);
        s.push(address(t));
        assertEq(t.balanceOf(cats), 7e6);
        assertEq(s.cityOwed(address(t)), 73e6);
        t.freeze(city, false);
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6);
        assertEq(t.balanceOf(cats), 7e6, "not paid twice");
    }

    function test_tokenThatReturnsFalse_staysOwed() public {
        FalseTokenP f = new FalseTokenP();
        f.freeze(cats, true);
        f.mint(address(s), 80e6);
        s.push(address(f));
        assertEq(f.balanceOf(city), 73e6);
        assertEq(s.catsOwed(address(f)), 7e6);
    }

    function test_tokenThatReturnsNothing_isPaid() public {
        SilentTokenP q = new SilentTokenP();
        q.mint(address(s), 80e6);
        s.push(address(q));
        assertEq(q.balanceOf(city), 73e6);
        assertEq(q.balanceOf(cats), 7e6);
    }

    function test_tokenWithAnOddAnswer_neverReadsAsPaid() public {
        OddTokenP o = new OddTokenP();
        o.mint(address(s), 80e6);
        bytes[4] memory answers = [bytes(hex"01"), abi.encode(uint256(2)), abi.encode(uint256(0)), abi.encode(type(uint256).max)];
        for (uint256 i; i < answers.length; i++) {
            o.setAnswer(answers[i]);
            s.push(address(o));
            assertEq(s.cityOwed(address(o)), 73e6);
            assertEq(s.catsOwed(address(o)), 7e6);
        }
    }

    function test_ethWalletThatRefuses_staysOwed_otherPaid() public {
        WalletP w = new WalletP();
        JazzPayeeSplit s2 = new JazzPayeeSplit(city, address(w), address(fees));
        w.set(false);
        vm.deal(address(s2), 1 ether);
        s2.pushETH();
        assertEq(city.balance, 0.9125 ether);
        assertEq(s2.catsOwed(address(0)), 0.0875 ether);
        w.set(true);
        s2.pushETH();
        assertEq(address(w).balance, 0.0875 ether);
        assertEq(address(s2).balance, 0);
    }

    /// Too little gas for a payment can only leave it owed, never lose it or pay it to the other wallet.
    function testFuzz_lowGas_losesNothing(uint32 gasLimit) public {
        uint256 g = bound(uint256(gasLimit), 30_000, 400_000);
        t.mint(address(s), 80e6);
        (bool ok,) = address(s).call{gas: g}(abi.encodeCall(s.push, (address(t))));
        ok; // either way
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6);
        assertEq(t.balanceOf(cats), 7e6);
        assertEq(t.balanceOf(address(s)), 0);
    }

    function test_reentrantTokenAndWallet_areRefused() public {
        ReenterTokenP r = new ReenterTokenP();
        r.arm(s);
        r.mint(address(s), 80e6);
        s.push(address(r));
        assertTrue(r.blocked());
        assertEq(r.balanceOf(city), 73e6);
        assertEq(r.balanceOf(cats), 7e6);

        ReenterWalletP w = new ReenterWalletP();
        JazzPayeeSplit s2 = new JazzPayeeSplit(address(w), cats, address(fees));
        vm.deal(address(s2), 1 ether);
        s2.pushETH();
        assertTrue(w.blocked());
        assertEq(address(w).balance, 0.9125 ether);
        assertEq(cats.balance, 0.0875 ether);
    }

    function test_oneAssetNeverTouchesAnother() public {
        TokenP u = new TokenP();
        t.freeze(cats, true);
        t.mint(address(s), 80e6);
        u.mint(address(s), 160e6);
        vm.deal(address(s), 1 ether);
        s.push(address(t));
        assertEq(u.balanceOf(address(s)), 160e6);
        assertEq(address(s).balance, 1 ether);
        s.push(address(u));
        assertEq(u.balanceOf(cats), 14e6);
        assertEq(s.catsOwed(address(u)), 0);
        assertEq(s.catsOwed(address(t)), 7e6);
    }

    /// Any order of arrivals, pushes and freezes: each wallet ends with exactly its share of each arrival it was split in.
    function testFuzz_anyOrder_conserves(uint256 seed) public {
        uint256 wantCats;
        uint256 total;
        uint256 waiting; // arrived since the last push
        for (uint256 i; i < 24; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 op = seed % 5;
            if (op < 2) {
                uint256 a = (seed >> 8) % 1e12;
                t.mint(address(s), a);
                waiting += a;
                total += a;
            } else if (op == 2) {
                t.freeze(city, (seed >> 8) % 2 == 0);
            } else if (op == 3) {
                t.freeze(cats, (seed >> 8) % 2 == 0);
            } else {
                s.push(address(t));
                wantCats += waiting * 875 / 10_000;
                waiting = 0;
            }
            assertEq(t.balanceOf(city) + t.balanceOf(cats) + t.balanceOf(address(s)), total, "nothing appears or vanishes");
            assertEq(t.balanceOf(cats) + s.catsOwed(address(t)), wantCats, "the Cats' part, paid or owed");
        }
        t.freeze(city, false);
        t.freeze(cats, false);
        s.push(address(t));
        wantCats += waiting * 875 / 10_000;
        assertEq(t.balanceOf(cats), wantCats);
        assertEq(t.balanceOf(city), total - wantCats);
        assertEq(t.balanceOf(address(s)), 0);
        assertEq(s.cityOwed(address(t)) + s.catsOwed(address(t)), 0);
    }

    /// The one power, and who has it: the City wallet, through this contract, over the splitter's later payments only.
    function test_movePayee_onlyTheCity_onlyTheSplittersLaterFees() public {
        vm.prank(city);
        fees.setPayee(address(s)); // the switch
        t.mint(address(s), 80e6);
        address[4] memory who = [cats, anyone, address(this), address(fees)];
        for (uint256 i; i < who.length; i++) {
            vm.prank(who[i]);
            vm.expectRevert("Split: City only");
            s.movePayee(who[i]);
        }
        vm.prank(city);
        vm.expectRevert("Splitter: payee"); // the splitter's own rule: never to nobody
        s.movePayee(address(0));
        assertEq(fees.payee(), address(s));

        vm.prank(city);
        s.movePayee(anyone);
        assertEq(fees.payee(), anyone);
        assertEq(t.balanceOf(address(s)), 80e6, "what had arrived is still here");
        s.push(address(t));
        assertEq(t.balanceOf(city), 73e6, "and is split as before");
        assertEq(t.balanceOf(cats), 7e6);
        assertEq(t.balanceOf(anyone), 0);

        vm.prank(city);
        vm.expectRevert("Splitter: payee"); // no longer the payee: the power is gone with it
        s.movePayee(city);
    }

    /// Moving the payee works while a payment is failing, and takes nothing that is owed.
    function test_movePayee_whileCatsAreFrozen_keepsWhatTheyAreOwed() public {
        fees.adopt(address(s));
        t.freeze(cats, true);
        t.mint(address(s), 80e6);
        s.push(address(t));
        vm.prank(city);
        s.movePayee(city);
        assertEq(s.catsOwed(address(t)), 7e6);
        assertEq(t.balanceOf(address(s)), 7e6);
        t.freeze(cats, false);
        s.push(address(t));
        assertEq(t.balanceOf(cats), 7e6);
    }

    function test_noOwnerNoWayOut() public {
        string[7] memory sigs = ["owner()", "setPayee(address)", "withdraw(address)", "setLegs(address,address)",
            "transferOwnership(address)", "upgradeTo(address)", "execute(address,uint256,bytes)"];
        for (uint256 i; i < sigs.length; i++) {
            vm.prank(city);
            (bool ok,) = address(s).call(abi.encodeWithSignature(sigs[i], anyone, anyone));
            assertFalse(ok, sigs[i]);
        }
    }

    /// The whole route for an ETH-paired coin, with the real StakeSplitterV2: ETH reaches this contract by the splitter's
    /// plain call. ($JAZZ is paired with USDG, so its splitter pays tokens; see the fork test.)
    function test_behindTheRealSplitter_eth() public {
        WethP weth = new WethP();
        VaultP vault = new VaultP();
        StakeSplitterV2 sp = new StakeSplitterV2(address(t), address(0), address(vault), address(weth), StakeSplitterV2.Adapter.PUSH, address(0), 0, 0, 2_000, address(s));
        vm.deal(address(sp), 1 ether);
        sp.harvest();
        assertEq(weth.balanceOf(address(vault)), 0.2 ether, "stakers 20%");
        assertEq(address(s).balance, 0.8 ether);
        assertEq(sp.payeeOwed(address(0)), 0);
        s.pushETH();
        assertEq(city.balance, 0.73 ether, "City 73%");
        assertEq(cats.balance, 0.07 ether, "Cats 7%");
    }

    /// The same route in the coin's own two tokens, from one harvest.
    function testFuzz_behindTheRealSplitter_tokens(uint96 q, uint96 c) public {
        TokenP coin = new TokenP();
        VaultP vault = new VaultP();
        StakeSplitterV2 sp = new StakeSplitterV2(address(coin), address(t), address(vault), address(0), StakeSplitterV2.Adapter.PUSH, address(0), 0, 0, 2_000, address(s));
        t.mint(address(sp), q);
        coin.mint(address(sp), c);
        sp.harvest();
        s.push(address(t));
        s.push(address(coin));
        _check(t, q, address(vault));
        _check(coin, c, address(vault));
    }

    function _check(TokenP token, uint256 gross, address vault) internal view {
        uint256 holders = gross * 2_000 / 10_000;
        uint256 rest = gross - holders;
        uint256 toCats = rest * 875 / 10_000;
        assertEq(token.balanceOf(vault), holders);
        assertEq(token.balanceOf(cats), toCats);
        assertEq(token.balanceOf(city), rest - toCats);
        // never more than one unit from the exact 7%, always in the City's favour on rounding
        assertLe(toCats * 10_000, gross * 700 + 10_000);
        assertGe(toCats * 10_000 + 10_000, gross * 700);
    }
}
