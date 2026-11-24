// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TimedSplitterV2} from "../src/TimedSplitterV2.sol";
import {TimedStakeVault} from "../src/TimedStakeVault.sol";
import {QStakeModule} from "../src/vendor/qhooks/QStakeModule.sol";
import {MockToken} from "./StakeKit.t.sol";
import {MockPonsEscrowV2} from "./StakeKitV2.t.sol";
import {IERC20Like, IPonsEscrowLike} from "./PonsFork.t.sol";

/// Pons's factory as the splitter sees it: the current recipient moves its own fee stream.
contract MockPonsFactoryMove {
    mapping(address => address) public recipient;
    function set(address coin, address r) external { recipient[coin] = r; }
    function transferCreatorFeeRecipient(address coin, address to) external {
        require(msg.sender == recipient[coin], "NotRecipient");
        recipient[coin] = to;
    }
}

contract TimedSplitterV2Test is Test {
    MockToken coin;
    MockToken usdg;
    TimedStakeVault vault;
    MockPonsEscrowV2 pons;
    MockPonsFactoryMove factory;
    TimedSplitterV2 s;
    address city = makeAddr("city");
    address next = makeAddr("next");

    function setUp() public {
        vm.warp(1_000 days + 3 hours);
        coin = new MockToken("JAZZ", 18);
        usdg = new MockToken("USDG", 6);
        vault = new TimedStakeVault(address(new QStakeModule(address(coin), address(usdg), makeAddr("builder"), 1_000)));
        pons = new MockPonsEscrowV2();
        factory = new MockPonsFactoryMove();
        s = new TimedSplitterV2(address(vault), address(pons), address(factory), city, 2_000, city);
        factory.set(address(coin), address(s));
    }

    function _fee(uint256 q) internal {
        usdg.mint(address(pons), q);
        pons.creditToken(address(s), address(usdg), q);
    }

    function test_splitsLikeV1() public {
        _fee(1_000e6);
        s.harvest();
        assertEq(usdg.balanceOf(city), 800e6);
        assertEq(vault.queued(1), 200e6);
    }

    function test_exitWaitsForTheNoticeThenHarvestsAndMovesTheRoute() public {
        vm.prank(city);
        s.proposeExit(next);
        _fee(1_000e6);
        vm.warp(vm.getBlockTimestamp() + 7 days - 1);
        vm.expectRevert("Splitter: notice");
        s.exit();
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(makeAddr("anyone"));
        s.exit();
        assertEq(factory.recipient(address(coin)), next, "the fee route moved on Pons");
        assertEq(usdg.balanceOf(city), 800e6, "everything here was split under the rules first");
        assertEq(vault.queued(1), 200e6);
        assertEq(s.exitTo(), address(0));
    }

    function test_onlyTheExitAdminProposesOrCancels() public {
        vm.expectRevert("Splitter: exit");
        s.proposeExit(next);
        vm.prank(city);
        s.proposeExit(next);
        vm.expectRevert("Splitter: exit");
        s.cancelExit();
        vm.prank(city);
        s.cancelExit();
        vm.warp(vm.getBlockTimestamp() + 8 days);
        vm.expectRevert("Splitter: notice");
        s.exit();
    }

    function test_noExitToItselfOrNobody() public {
        vm.startPrank(city);
        vm.expectRevert("Splitter: exit");
        s.proposeExit(address(0));
        vm.expectRevert("Splitter: exit");
        s.proposeExit(address(s));
        vm.stopPrank();
    }

    function test_aNewProposalRestartsTheNotice() public {
        vm.prank(city);
        s.proposeExit(next);
        vm.warp(vm.getBlockTimestamp() + 6 days);
        vm.prank(city);
        s.proposeExit(makeAddr("other"));
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert("Splitter: notice");
        s.exit();
    }
}

interface IPonsAdmin2 {
    function setCreatorFeeRecipient(address token, address recipient) external;
    function executeCreatorFeeRecipientChange(address token) external;
    function getLaunchedToken(address token) external view returns (address, address, address, address, address, uint256, uint256, uint256,
        uint256, uint256, uint256, uint256, uint256, uint256, uint256);
}

/// On the real Pons factory: once $JAZZ's fees point at a TimedSplitterV2, the City can still move them on, after notice.
/// Run: forge test --match-contract TimedSplitterV2Fork --fork-url https://rpc.mainnet.chain.robinhood.com
contract TimedSplitterV2ForkTest is Test {
    address constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;
    address constant PONS_OWNER = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd;
    address constant ESCROW = 0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e;
    address constant JAZZ = 0x1f243c6638a6BEcd787f326b240227687A3835Bc;
    address constant TIMED = 0x280Eef094c68f6d6c33100f7890a25BFFd89f0fB;
    address constant CITY = 0x0C0B48Beba6c89CE591b0092B1F5EA83481D2906;

    function _recipient() internal view returns (address r) {
        (,,, r,,,,,,,,,,,) = IPonsAdmin2(FACTORY).getLaunchedToken(JAZZ);
    }

    function test_theCityCanMoveTheJazzRouteOnAfterNotice() public {
        TimedSplitterV2 s = new TimedSplitterV2(TIMED, ESCROW, FACTORY, CITY, 2_000, CITY);
        vm.prank(PONS_OWNER);
        IPonsAdmin2(FACTORY).setCreatorFeeRecipient(JAZZ, address(s));
        vm.warp(vm.getBlockTimestamp() + 3 days + 1);
        IPonsAdmin2(FACTORY).executeCreatorFeeRecipientChange(JAZZ);
        assertEq(_recipient(), address(s));

        address next = makeAddr("next splitter");
        vm.prank(CITY);
        s.proposeExit(next);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        s.exit();
        assertEq(_recipient(), next, "Pons now pays $JAZZ's fees to the next recipient, no Pons request needed");
    }
}
