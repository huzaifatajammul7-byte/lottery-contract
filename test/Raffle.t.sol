// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {VRFConsumerBaseV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import {VRFCoordinatorV2_5Mock} from "@chainlink/contracts/src/v0.8/vrf/mocks/VRFCoordinatorV2_5Mock.sol";
import {Raffle} from "../src/Raffle.sol";
import {DeployRaffle, HelperConfig} from "../script/Raffle.s.sol";

/// @dev A winner that tries to claim its prize twice while it is receiving ETH.
contract ReentrantWinner {
    Raffle public immutable raffle;
    bytes4 public reentrancyError;
    uint256 public attempts;

    constructor(Raffle raffle_) {
        raffle = raffle_;
    }

    function enterRaffle() external payable {
        raffle.enter{value: msg.value}();
    }

    function claim() external {
        raffle.claimPrize();
    }

    receive() external payable {
        attempts++;
        try raffle.claimPrize() {}
        catch (bytes memory reason) {
            reentrancyError = bytes4(reason);
        }
    }
}

/// @dev A winner that cannot receive ETH (no receive/fallback).
contract RejectingWinner {
    Raffle public immutable raffle;

    constructor(Raffle raffle_) {
        raffle = raffle_;
    }

    function enterRaffle() external payable {
        raffle.enter{value: msg.value}();
    }

    function claim() external {
        raffle.claimPrize();
    }
}

contract RaffleTest is Test {
    // Events are re-declared so vm.expectEmit can compare them.
    event RaffleEntered(uint256 indexed round, address indexed player, uint256 amount);
    event WinnerRequested(uint256 indexed round, uint256 indexed requestId);
    event WinnerPicked(uint256 indexed round, address indexed winner, uint256 prize);
    event PrizeClaimed(address indexed winner, uint256 amount);
    event EntranceFeeUpdated(uint256 oldFee, uint256 newFee);
    event VrfConfigUpdated(bytes32 keyHash, uint256 subscriptionId, uint32 callbackGasLimit, bool nativePayment);
    event StuckRequestCancelled(uint256 indexed round, uint256 indexed requestId);
    event StaleRandomnessIgnored(uint256 indexed requestId);
    event SubscriptionFunded(uint256 indexed subscriptionId, uint256 amount);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    // Mock VRF settings
    uint96 internal constant BASE_FEE = 0.25 ether;
    uint96 internal constant GAS_PRICE_LINK = 1e9;
    int256 internal constant WEI_PER_UNIT_LINK = 4e15;
    uint96 internal constant FUND_AMOUNT = 100 ether;

    // Raffle settings
    uint256 internal constant ENTRANCE_FEE = 0.01 ether;
    uint256 internal constant INTERVAL = 30;
    bytes32 internal constant KEY_HASH = keccak256("test key hash");
    uint32 internal constant CALLBACK_GAS_LIMIT = 500_000;

    VRFCoordinatorV2_5Mock internal coordinator;
    Raffle internal raffle;
    uint256 internal subId;

    address internal alice;
    address internal bob;
    address internal carol;

    // The test contract deploys the raffle, so it is the owner.

    function setUp() public {
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");
        vm.deal(alice, 10 ether);
        vm.deal(bob, 10 ether);
        vm.deal(carol, 10 ether);

        coordinator = new VRFCoordinatorV2_5Mock(BASE_FEE, GAS_PRICE_LINK, WEI_PER_UNIT_LINK);
        subId = coordinator.createSubscription();
        coordinator.fundSubscription(subId, FUND_AMOUNT);

        raffle = new Raffle(ENTRANCE_FEE, INTERVAL, address(coordinator), KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
        coordinator.addConsumer(subId, address(raffle));
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _enter(address player) internal {
        vm.prank(player);
        raffle.enter{value: ENTRANCE_FEE}();
    }

    function _enterMany(uint256 count) internal returns (address[] memory players) {
        players = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            address player = address(uint160(0x1000 + i));
            vm.deal(player, 1 ether);
            _enter(player);
            players[i] = player;
        }
    }

    function _skipInterval() internal {
        vm.warp(block.timestamp + INTERVAL + 1);
    }

    function _startDraw() internal returns (uint256 requestId) {
        _skipInterval();
        raffle.performUpkeep("");
        requestId = raffle.getLastRequestId();
    }

    /// Answer the request like the real Coordinator would, but with a random number we choose.
    function _fulfillWith(uint256 requestId, uint256 randomWord) internal {
        uint256[] memory words = new uint256[](1);
        words[0] = randomWord;
        vm.prank(address(coordinator));
        raffle.rawFulfillRandomWords(requestId, words);
    }

    /*//////////////////////////////////////////////////////////////
                               DEPLOYMENT
    //////////////////////////////////////////////////////////////*/

    function test_Deployment_InitialState() public {
        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
        assertEq(raffle.getEntranceFee(), ENTRANCE_FEE);
        assertEq(raffle.getInterval(), INTERVAL);
        assertEq(raffle.getRoundId(), 1);
        assertEq(raffle.getNumberOfPlayers(), 0);
        assertEq(raffle.getRoundPrizePool(), 0);
        assertEq(raffle.getWinnerCount(), 0);
        assertEq(raffle.getRecentWinner(), address(0));
        assertEq(raffle.owner(), address(this));
    }

    function test_Deployment_StoresVrfConfig() public {
        (bytes32 keyHash, uint256 sub, uint32 gasLimit, bool nativePayment) = raffle.getVrfConfig();
        assertEq(keyHash, KEY_HASH);
        assertEq(sub, subId);
        assertEq(gasLimit, CALLBACK_GAS_LIMIT);
        assertFalse(nativePayment);
        assertEq(address(raffle.s_vrfCoordinator()), address(coordinator));
    }

    function test_Deployment_RevertsOnZeroEntranceFee() public {
        vm.expectRevert(Raffle.Raffle__InvalidEntranceFee.selector);
        new Raffle(0, INTERVAL, address(coordinator), KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
    }

    function test_Deployment_RevertsOnZeroInterval() public {
        vm.expectRevert(Raffle.Raffle__InvalidInterval.selector);
        new Raffle(ENTRANCE_FEE, 0, address(coordinator), KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
    }

    function test_Deployment_RevertsOnZeroCallbackGas() public {
        vm.expectRevert(Raffle.Raffle__InvalidVrfConfig.selector);
        new Raffle(ENTRANCE_FEE, INTERVAL, address(coordinator), KEY_HASH, subId, 0, false);
    }

    function test_Deployment_RevertsOnZeroCoordinator() public {
        vm.expectRevert(VRFConsumerBaseV2Plus.ZeroAddress.selector);
        new Raffle(ENTRANCE_FEE, INTERVAL, address(0), KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
    }

    function test_Deployment_SelfManagedSubscriptionIsCreatedWhenIdIsZero() public {
        Raffle selfManaged =
            new Raffle(ENTRANCE_FEE, INTERVAL, address(coordinator), KEY_HASH, 0, CALLBACK_GAS_LIMIT, false);
        uint256 ownSubId = selfManaged.getSubscriptionId();
        assertTrue(ownSubId != 0);
        assertTrue(ownSubId != subId);

        // Fund the new subscription and run a full round with it.
        coordinator.fundSubscription(ownSubId, FUND_AMOUNT);
        raffle = selfManaged;

        _enter(alice);
        uint256 requestId = _startDraw();
        coordinator.fulfillRandomWords(requestId, address(raffle));

        assertEq(raffle.getRecentWinner(), alice);
    }

    /*//////////////////////////////////////////////////////////////
                         ENTRANCE FEE AND PLAYERS
    //////////////////////////////////////////////////////////////*/

    function test_Enter_RegistersPlayer() public {
        _enter(alice);

        assertEq(raffle.getNumberOfPlayers(), 1);
        assertEq(raffle.getPlayer(0), alice);
        assertEq(raffle.getEntries(1, alice), 1);
        assertEq(raffle.getRoundPrizePool(), ENTRANCE_FEE);
        assertEq(address(raffle).balance, ENTRANCE_FEE);
    }

    function test_Enter_EmitsEvent() public {
        vm.expectEmit(true, true, false, true, address(raffle));
        emit RaffleEntered(1, alice, ENTRANCE_FEE);
        _enter(alice);
    }

    function test_Enter_RevertsWhenPayingTooLittle() public {
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__WrongEntranceFee.selector, ENTRANCE_FEE - 1, ENTRANCE_FEE));
        vm.prank(alice);
        raffle.enter{value: ENTRANCE_FEE - 1}();
    }

    function test_Enter_RevertsWhenPayingTooMuch() public {
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__WrongEntranceFee.selector, ENTRANCE_FEE + 1, ENTRANCE_FEE));
        vm.prank(alice);
        raffle.enter{value: ENTRANCE_FEE + 1}();
    }

    function test_Enter_RevertsWhenPayingZero() public {
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__WrongEntranceFee.selector, 0, ENTRANCE_FEE));
        vm.prank(alice);
        raffle.enter();
    }

    function test_Enter_RevertsWhileCalculatingWinner() public {
        _enter(alice);
        _startDraw();

        vm.expectRevert(Raffle.Raffle__NotOpen.selector);
        _enter(bob);
    }

    function test_Enter_SamePlayerCanBuyManyTickets() public {
        _enter(alice);
        _enter(alice);
        _enter(alice);

        assertEq(raffle.getNumberOfPlayers(), 3);
        assertEq(raffle.getEntries(1, alice), 3);
        assertEq(raffle.getRoundPrizePool(), ENTRANCE_FEE * 3);
    }

    function test_Enter_MultiplePlayersAreStoredInOrder() public {
        _enter(alice);
        _enter(bob);
        _enter(carol);

        address[] memory players = raffle.getPlayers(1);
        assertEq(players.length, 3);
        assertEq(players[0], alice);
        assertEq(players[1], bob);
        assertEq(players[2], carol);
    }

    function test_Enter_TimerStartsWithFirstPlayerOnly() public {
        vm.warp(1000);
        _enter(alice);
        assertEq(raffle.getRoundStartTime(), 1000);

        vm.warp(1010);
        _enter(bob);
        assertEq(raffle.getRoundStartTime(), 1000);
    }

    function test_Raffle_RejectsPlainEthTransfers() public {
        vm.prank(alice);
        (bool success,) = address(raffle).call{value: 1 ether}("");
        assertFalse(success);
    }

    /*//////////////////////////////////////////////////////////////
                            CHECK / PERFORM UPKEEP
    //////////////////////////////////////////////////////////////*/

    function test_CheckUpkeep_FalseWithoutPlayers() public {
        _skipInterval();
        (bool needed,) = raffle.checkUpkeep("");
        assertFalse(needed);
    }

    function test_CheckUpkeep_FalseBeforeIntervalPassed() public {
        _enter(alice);
        vm.warp(block.timestamp + INTERVAL - 1);
        (bool needed,) = raffle.checkUpkeep("");
        assertFalse(needed);
    }

    function test_CheckUpkeep_TrueWhenIntervalPassedExactly() public {
        _enter(alice);
        vm.warp(block.timestamp + INTERVAL);
        (bool needed,) = raffle.checkUpkeep("");
        assertTrue(needed);
    }

    function test_CheckUpkeep_FalseWhileCalculatingWinner() public {
        _enter(alice);
        _startDraw();
        (bool needed,) = raffle.checkUpkeep("");
        assertFalse(needed);
    }

    function test_PerformUpkeep_RevertsWithoutPlayers() public {
        _skipInterval();
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__UpkeepNotNeeded.selector, 0, 0, 0));
        raffle.performUpkeep("");
    }

    function test_PerformUpkeep_RevertsBeforeInterval() public {
        _enter(alice);
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__UpkeepNotNeeded.selector, ENTRANCE_FEE, 1, 0));
        raffle.performUpkeep("");
    }

    function test_PerformUpkeep_ChangesStateAndStoresRequest() public {
        _enter(alice);
        uint256 requestId = _startDraw();

        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.CALCULATING_WINNER));
        assertTrue(requestId != 0);
        assertEq(raffle.getRequestedAt(), block.timestamp);
    }

    function test_PerformUpkeep_EmitsWinnerRequested() public {
        _enter(alice);
        _skipInterval();

        // Only the round (topic 1) is checked, because the request id is not known in advance.
        vm.expectEmit(true, false, false, false, address(raffle));
        emit WinnerRequested(1, 0);
        raffle.performUpkeep("");
    }

    function test_PerformUpkeep_AnyoneCanCall() public {
        _enter(alice);
        _skipInterval();

        vm.prank(carol);
        raffle.performUpkeep("");

        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.CALCULATING_WINNER));
    }

    function test_PerformUpkeep_CannotBeCalledTwice() public {
        _enter(alice);
        _startDraw();

        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__UpkeepNotNeeded.selector, ENTRANCE_FEE, 1, 1));
        raffle.performUpkeep("");
    }

    /*//////////////////////////////////////////////////////////////
                  VRF FULFILLMENT, WINNER SELECTION, PRIZES
    //////////////////////////////////////////////////////////////*/

    function test_Fulfill_PicksWinnerWithRandomWord() public {
        _enter(alice);
        _enter(bob);
        _enter(carol);
        uint256 requestId = _startDraw();

        _fulfillWith(requestId, 7); // 7 % 3 = 1 -> bob

        assertEq(raffle.getRecentWinner(), bob);
        assertEq(raffle.getPendingPrize(bob), ENTRANCE_FEE * 3);
    }

    function test_Fulfill_ResetsRoundAndOpensRaffle() public {
        _enterMany(3);
        uint256 requestId = _startDraw();

        _fulfillWith(requestId, 1);

        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
        assertEq(raffle.getRoundId(), 2);
        assertEq(raffle.getNumberOfPlayers(), 0);
        assertEq(raffle.getRoundPrizePool(), 0);
        assertEq(raffle.getLastRequestId(), 0);
        // The old round is still readable.
        assertEq(raffle.getPlayers(1).length, 3);
    }

    function test_Fulfill_EmitsWinnerPicked() public {
        _enter(alice);
        uint256 requestId = _startDraw();

        vm.expectEmit(true, true, false, true, address(raffle));
        emit WinnerPicked(1, alice, ENTRANCE_FEE);
        _fulfillWith(requestId, 12345);
    }

    function test_Fulfill_RecordsWinnerHistory() public {
        _enter(alice);
        _enter(bob);
        uint256 requestId = _startDraw();
        uint256 drawTime = block.timestamp;

        _fulfillWith(requestId, 1); // 1 % 2 = 1 -> bob

        assertEq(raffle.getWinnerCount(), 1);
        Raffle.WinnerRecord memory record = raffle.getWinnerRecord(0);
        assertEq(record.round, 1);
        assertEq(record.winner, bob);
        assertEq(record.prize, ENTRANCE_FEE * 2);
        assertEq(record.timestamp, drawTime);
    }

    function test_Fulfill_OnlyCoordinatorCanFulfill() public {
        _enter(alice);
        uint256 requestId = _startDraw();

        uint256[] memory words = new uint256[](1);
        words[0] = 1;

        vm.expectRevert();
        vm.prank(alice);
        raffle.rawFulfillRandomWords(requestId, words);
    }

    function test_Fulfill_IgnoresUnknownRequestId() public {
        _enter(alice);
        uint256 requestId = _startDraw();

        vm.expectEmit(true, false, false, false, address(raffle));
        emit StaleRandomnessIgnored(requestId + 1);
        _fulfillWith(requestId + 1, 1);

        // Nothing changed: still waiting for the real answer.
        assertEq(raffle.getWinnerCount(), 0);
        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.CALCULATING_WINNER));
    }

    function test_Fulfill_IgnoresAnswerWhenNoDrawIsRunning() public {
        _enter(alice);
        _fulfillWith(1, 1);

        assertEq(raffle.getWinnerCount(), 0);
        assertEq(raffle.getNumberOfPlayers(), 1);
    }

    function test_Prize_WinnerCanClaim() public {
        _enter(alice);
        _enter(bob);
        uint256 requestId = _startDraw();
        _fulfillWith(requestId, 0); // 0 % 2 = 0 -> alice

        uint256 balanceBefore = alice.balance;
        vm.expectEmit(true, false, false, true, address(raffle));
        emit PrizeClaimed(alice, ENTRANCE_FEE * 2);
        vm.prank(alice);
        raffle.claimPrize();

        assertEq(alice.balance, balanceBefore + ENTRANCE_FEE * 2);
        assertEq(address(raffle).balance, 0);
        assertEq(raffle.getPendingPrize(alice), 0);
        assertEq(raffle.getTotalPendingPrizes(), 0);
    }

    function test_Prize_CannotBeClaimedTwice() public {
        _enter(alice);
        uint256 requestId = _startDraw();
        _fulfillWith(requestId, 0);

        vm.prank(alice);
        raffle.claimPrize();

        vm.expectRevert(Raffle.Raffle__NothingToClaim.selector);
        vm.prank(alice);
        raffle.claimPrize();
    }

    function test_Prize_NonWinnerCannotClaim() public {
        _enter(alice);
        uint256 requestId = _startDraw();
        _fulfillWith(requestId, 0);

        vm.expectRevert(Raffle.Raffle__NothingToClaim.selector);
        vm.prank(bob);
        raffle.claimPrize();
    }

    function test_Prize_UnclaimedPrizesAccumulateAcrossRounds() public {
        // Round 1: alice wins and does not claim.
        _enter(alice);
        _fulfillWith(_startDraw(), 0);

        // Round 2: alice wins again.
        _enter(alice);
        _fulfillWith(_startDraw(), 0);

        assertEq(raffle.getPendingPrize(alice), ENTRANCE_FEE * 2);
        assertEq(raffle.getTotalPendingPrizes(), ENTRANCE_FEE * 2);

        vm.prank(alice);
        raffle.claimPrize();
        assertEq(address(raffle).balance, 0);
    }

    function test_Prize_ReentrancyIsBlocked() public {
        ReentrantWinner attacker = new ReentrantWinner(raffle);
        attacker.enterRaffle{value: ENTRANCE_FEE}();

        _fulfillWith(_startDraw(), 0); // the attacker is the only player
        attacker.claim();

        assertEq(attacker.attempts(), 1);
        assertEq(attacker.reentrancyError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(address(attacker).balance, ENTRANCE_FEE);
        assertEq(address(raffle).balance, 0);
    }

    function test_Prize_WinnerThatRejectsEthCannotBlockTheRaffle() public {
        RejectingWinner rejecting = new RejectingWinner(raffle);
        rejecting.enterRaffle{value: ENTRANCE_FEE}();

        _fulfillWith(_startDraw(), 0);
        assertEq(raffle.getRecentWinner(), address(rejecting));

        // The claim fails, but the prize stays safe and the raffle is already open for the next round.
        vm.expectRevert(Raffle.Raffle__TransferFailed.selector);
        rejecting.claim();
        assertEq(raffle.getPendingPrize(address(rejecting)), ENTRANCE_FEE);
        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));

        _enter(alice);
        _fulfillWith(_startDraw(), 0);
        assertEq(raffle.getRecentWinner(), alice);
    }

    /*//////////////////////////////////////////////////////////////
                           ROUND MANAGEMENT
    //////////////////////////////////////////////////////////////*/

    function test_Rounds_EachRoundHasItsOwnPlayersAndPrize() public {
        // Round 1: alice + bob
        _enter(alice);
        _enter(bob);
        _fulfillWith(_startDraw(), 0); // alice

        // Round 2: carol only
        _enter(carol);
        _fulfillWith(_startDraw(), 0); // carol

        assertEq(raffle.getRoundId(), 3);
        assertEq(raffle.getWinnerCount(), 2);

        Raffle.WinnerRecord[] memory history = raffle.getWinnerHistory();
        assertEq(history[0].round, 1);
        assertEq(history[0].winner, alice);
        assertEq(history[0].prize, ENTRANCE_FEE * 2);
        assertEq(history[1].round, 2);
        assertEq(history[1].winner, carol);
        assertEq(history[1].prize, ENTRANCE_FEE);

        assertEq(raffle.getPlayers(1).length, 2);
        assertEq(raffle.getPlayers(2).length, 1);
        assertEq(raffle.getEntries(1, bob), 1);
        assertEq(raffle.getEntries(2, bob), 0);
    }

    function test_Rounds_NewRoundTimerStartsWithItsFirstPlayer() public {
        _enter(alice);
        _fulfillWith(_startDraw(), 0);

        // A lot of time passes with nobody playing. No draw is possible without players.
        vm.warp(block.timestamp + 10 days);
        (bool needed,) = raffle.checkUpkeep("");
        assertFalse(needed);

        // The first player starts the clock of round 2.
        _enter(bob);
        (needed,) = raffle.checkUpkeep("");
        assertFalse(needed);
        _skipInterval();
        (needed,) = raffle.checkUpkeep("");
        assertTrue(needed);
    }

    /*//////////////////////////////////////////////////////////////
                        FAILURE HANDLING (STUCK VRF)
    //////////////////////////////////////////////////////////////*/

    function test_Recover_RevertsWhenNoRequestIsPending() public {
        vm.expectRevert(Raffle.Raffle__NoPendingRequest.selector);
        raffle.recoverStuckRound();
    }

    function test_Recover_RevertsBeforeTimeout() public {
        _enter(alice);
        _startDraw();
        uint256 availableAt = raffle.getRequestedAt() + raffle.VRF_REQUEST_TIMEOUT();

        vm.warp(availableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__RequestNotTimedOut.selector, availableAt));
        raffle.recoverStuckRound();
    }

    function test_Recover_ReopensRaffleAndKeepsPlayers() public {
        _enter(alice);
        uint256 oldRequestId = _startDraw();

        vm.warp(block.timestamp + raffle.VRF_REQUEST_TIMEOUT());
        vm.expectEmit(true, true, false, false, address(raffle));
        emit StuckRequestCancelled(1, oldRequestId);
        vm.prank(bob); // anyone can recover
        raffle.recoverStuckRound();

        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
        assertEq(raffle.getNumberOfPlayers(), 1);
        assertEq(raffle.getRoundPrizePool(), ENTRANCE_FEE);
        assertEq(raffle.getRoundId(), 1);

        // A new draw can start right away and finishes normally.
        raffle.performUpkeep("");
        uint256 newRequestId = raffle.getLastRequestId();
        assertTrue(newRequestId != oldRequestId);
        coordinator.fulfillRandomWords(newRequestId, address(raffle));
        assertEq(raffle.getRecentWinner(), alice);
    }

    function test_Recover_LateAnswerToCancelledRequestIsIgnored() public {
        _enter(alice);
        uint256 oldRequestId = _startDraw();

        vm.warp(block.timestamp + raffle.VRF_REQUEST_TIMEOUT());
        raffle.recoverStuckRound();

        // The old request is answered late: nothing must happen.
        vm.expectEmit(true, false, false, false, address(raffle));
        emit StaleRandomnessIgnored(oldRequestId);
        coordinator.fulfillRandomWords(oldRequestId, address(raffle));

        assertEq(raffle.getWinnerCount(), 0);
        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
        assertEq(raffle.getNumberOfPlayers(), 1);
    }

    function test_Request_RevertsAndRaffleStaysOpenWhenRaffleIsNotAConsumer() public {
        Raffle notConsumer =
            new Raffle(ENTRANCE_FEE, INTERVAL, address(coordinator), KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
        vm.prank(alice);
        notConsumer.enter{value: ENTRANCE_FEE}();
        _skipInterval();

        vm.expectRevert();
        notConsumer.performUpkeep("");

        // The failed request changed nothing: still OPEN with the player inside.
        assertEq(uint256(notConsumer.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
        assertEq(notConsumer.getNumberOfPlayers(), 1);
    }

    /*//////////////////////////////////////////////////////////////
                          MOCK CHAINLINK VRF FLOW
    //////////////////////////////////////////////////////////////*/

    function test_MockVrf_FullFlowWithCoordinatorMock() public {
        address[] memory players = _enterMany(5);
        uint256 requestId = _startDraw();

        // The mock coordinator creates its own random numbers and calls back the raffle.
        coordinator.fulfillRandomWords(requestId, address(raffle));

        address winner = raffle.getRecentWinner();
        bool isPlayer;
        for (uint256 i = 0; i < players.length; i++) {
            if (players[i] == winner) isPlayer = true;
        }
        assertTrue(isPlayer);
        assertEq(raffle.getPendingPrize(winner), ENTRANCE_FEE * 5);
        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.OPEN));
    }

    function test_MockVrf_FulfillingUnknownRequestReverts() public {
        vm.expectRevert();
        coordinator.fulfillRandomWords(999, address(raffle));
    }

    function test_MockVrf_RequestCannotBeFulfilledTwice() public {
        _enter(alice);
        uint256 requestId = _startDraw();
        coordinator.fulfillRandomWords(requestId, address(raffle));

        vm.expectRevert();
        coordinator.fulfillRandomWords(requestId, address(raffle));
    }

    /*//////////////////////////////////////////////////////////////
                     OWNER FUNCTIONS (ACCESS CONTROL)
    //////////////////////////////////////////////////////////////*/

    function test_SetEntranceFee_OwnerCanChangeItBetweenRounds() public {
        vm.expectEmit(false, false, false, true, address(raffle));
        emit EntranceFeeUpdated(ENTRANCE_FEE, 0.5 ether);
        raffle.setEntranceFee(0.5 ether);
        assertEq(raffle.getEntranceFee(), 0.5 ether);

        // The new fee is enforced.
        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__WrongEntranceFee.selector, ENTRANCE_FEE, 0.5 ether));
        _enter(alice);

        vm.prank(alice);
        raffle.enter{value: 0.5 ether}();
        assertEq(raffle.getRoundPrizePool(), 0.5 ether);
    }

    function test_SetEntranceFee_RevertsForNonOwner() public {
        vm.expectRevert();
        vm.prank(alice);
        raffle.setEntranceFee(1 ether);
    }

    function test_SetEntranceFee_RevertsOnZero() public {
        vm.expectRevert(Raffle.Raffle__InvalidEntranceFee.selector);
        raffle.setEntranceFee(0);
    }

    function test_SetEntranceFee_RevertsWhenPlayersAreInTheRound() public {
        _enter(alice);
        vm.expectRevert(Raffle.Raffle__ConfigChangeNotAllowed.selector);
        raffle.setEntranceFee(1 ether);
    }

    function test_SetEntranceFee_RevertsWhileCalculatingWinner() public {
        _enter(alice);
        _startDraw();
        vm.expectRevert(Raffle.Raffle__ConfigChangeNotAllowed.selector);
        raffle.setEntranceFee(1 ether);
    }

    function test_SetVrfConfig_OwnerCanChangeIt() public {
        bytes32 newKeyHash = keccak256("another key hash");

        vm.expectEmit(false, false, false, true, address(raffle));
        emit VrfConfigUpdated(newKeyHash, 123, 300_000, true);
        raffle.setVrfConfig(newKeyHash, 123, 300_000, true);

        (bytes32 keyHash, uint256 sub, uint32 gasLimit, bool nativePayment) = raffle.getVrfConfig();
        assertEq(keyHash, newKeyHash);
        assertEq(sub, 123);
        assertEq(gasLimit, 300_000);
        assertTrue(nativePayment);
    }

    function test_SetVrfConfig_RevertsForNonOwner() public {
        vm.expectRevert();
        vm.prank(alice);
        raffle.setVrfConfig(KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
    }

    function test_SetVrfConfig_RevertsOnInvalidValues() public {
        vm.expectRevert(Raffle.Raffle__InvalidVrfConfig.selector);
        raffle.setVrfConfig(KEY_HASH, 0, CALLBACK_GAS_LIMIT, false);

        vm.expectRevert(Raffle.Raffle__InvalidVrfConfig.selector);
        raffle.setVrfConfig(KEY_HASH, subId, 0, false);
    }

    function test_SetVrfConfig_RevertsWhenPlayersAreInTheRound() public {
        _enter(alice);
        vm.expectRevert(Raffle.Raffle__ConfigChangeNotAllowed.selector);
        raffle.setVrfConfig(KEY_HASH, subId, CALLBACK_GAS_LIMIT, false);
    }

    function test_CancelSubscription_RevertsForNonOwner() public {
        vm.expectRevert();
        vm.prank(alice);
        raffle.cancelSubscription(alice);
    }

    function test_CancelSubscription_RevertsOnZeroAddress() public {
        vm.expectRevert(Raffle.Raffle__ZeroAddress.selector);
        raffle.cancelSubscription(address(0));
    }

    function test_CancelSubscription_RevertsWhenPlayersAreInTheRound() public {
        _enter(alice);
        vm.expectRevert(Raffle.Raffle__ConfigChangeNotAllowed.selector);
        raffle.cancelSubscription(address(this));
    }

    function test_FundSubscriptionWithNative_SendsEthToCoordinator() public {
        uint256 coordinatorBefore = address(coordinator).balance;

        vm.expectEmit(true, false, false, true, address(raffle));
        emit SubscriptionFunded(subId, 1 ether);
        vm.prank(alice);
        raffle.fundSubscriptionWithNative{value: 1 ether}();

        assertEq(address(coordinator).balance, coordinatorBefore + 1 ether);
        assertEq(address(raffle).balance, 0);
    }

    function test_WithdrawExcessEth_OnlyTakesEthThatIsNotPrizeMoney() public {
        _enter(alice);
        // Force 1 ETH into the contract (like selfdestruct would).
        vm.deal(address(raffle), address(raffle).balance + 1 ether);

        address payable receiver = payable(makeAddr("receiver"));
        vm.expectEmit(true, false, false, true, address(raffle));
        emit ExcessWithdrawn(receiver, 1 ether);
        raffle.withdrawExcessEth(receiver);

        assertEq(receiver.balance, 1 ether);
        assertEq(address(raffle).balance, ENTRANCE_FEE); // the prize pool is untouched
    }

    function test_WithdrawExcessEth_RevertsWhenThereIsNoExcess() public {
        _enter(alice);
        vm.expectRevert(Raffle.Raffle__NothingToWithdraw.selector);
        raffle.withdrawExcessEth(payable(makeAddr("receiver")));
    }

    function test_WithdrawExcessEth_CannotTouchUnclaimedPrizes() public {
        _enter(alice);
        _fulfillWith(_startDraw(), 0);

        vm.expectRevert(Raffle.Raffle__NothingToWithdraw.selector);
        raffle.withdrawExcessEth(payable(makeAddr("receiver")));
    }

    function test_WithdrawExcessEth_RevertsForNonOwner() public {
        vm.deal(address(raffle), 1 ether);
        vm.expectRevert();
        vm.prank(alice);
        raffle.withdrawExcessEth(payable(alice));
    }

    function test_WithdrawExcessEth_RevertsOnZeroAddress() public {
        vm.expectRevert(Raffle.Raffle__ZeroAddress.selector);
        raffle.withdrawExcessEth(payable(address(0)));
    }

    function test_Ownership_TwoStepTransfer() public {
        raffle.transferOwnership(alice);
        assertEq(raffle.owner(), address(this)); // not changed until alice accepts

        vm.prank(alice);
        raffle.acceptOwnership();
        assertEq(raffle.owner(), alice);

        vm.expectRevert();
        raffle.setEntranceFee(1 ether); // the old owner lost the rights

        vm.prank(alice);
        raffle.setEntranceFee(1 ether);
        assertEq(raffle.getEntranceFee(), 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                              DEPLOY SCRIPT
    //////////////////////////////////////////////////////////////*/

    function test_DeployScript_DeploysWorkingRaffleOnAnvil() public {
        DeployRaffle deployer = new DeployRaffle();
        (Raffle deployed, HelperConfig helperConfig) = deployer.run();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();

        assertEq(deployed.getEntranceFee(), config.entranceFee);
        assertEq(deployed.getInterval(), config.interval);
        assertTrue(deployed.owner() != address(0));
        assertTrue(deployed.getSubscriptionId() != 0);

        // Full round with the mock VRF that the script configured and funded.
        raffle = deployed;
        coordinator = VRFCoordinatorV2_5Mock(config.vrfCoordinator);

        vm.prank(alice);
        deployed.enter{value: config.entranceFee}();
        vm.warp(block.timestamp + config.interval + 1);
        deployed.performUpkeep("");
        coordinator.fulfillRandomWords(deployed.getLastRequestId(), address(deployed));

        assertEq(deployed.getRecentWinner(), alice);
        assertEq(deployed.getPendingPrize(alice), config.entranceFee);
    }

    /*//////////////////////////////////////////////////////////////
                                   FUZZ
    //////////////////////////////////////////////////////////////*/

    function testFuzz_Enter_RevertsOnAnyWrongAmount(uint256 value) public {
        vm.assume(value != ENTRANCE_FEE);
        vm.deal(alice, value);

        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__WrongEntranceFee.selector, value, ENTRANCE_FEE));
        vm.prank(alice);
        raffle.enter{value: value}();
    }

    function testFuzz_Enter_ManyPlayersFillThePrizePool(uint256 countSeed) public {
        uint256 count = bound(countSeed, 1, 40);
        address[] memory players = _enterMany(count);

        assertEq(raffle.getNumberOfPlayers(), count);
        assertEq(raffle.getRoundPrizePool(), ENTRANCE_FEE * count);
        assertEq(address(raffle).balance, ENTRANCE_FEE * count);
        for (uint256 i = 0; i < count; i++) {
            assertEq(raffle.getPlayer(i), players[i]);
        }
    }

    function testFuzz_Winner_IsAlwaysSelectedByRandomWordModuloPlayers(uint256 countSeed, uint256 randomWord) public {
        uint256 count = bound(countSeed, 1, 40);
        address[] memory players = _enterMany(count);
        uint256 requestId = _startDraw();

        _fulfillWith(requestId, randomWord);

        address expectedWinner = players[randomWord % count];
        assertEq(raffle.getRecentWinner(), expectedWinner);
        assertEq(raffle.getPendingPrize(expectedWinner), ENTRANCE_FEE * count);
    }

    function testFuzz_Prize_WinnerReceivesTheWholePot(uint256 countSeed, uint256 randomWord) public {
        uint256 count = bound(countSeed, 1, 40);
        _enterMany(count);
        _fulfillWith(_startDraw(), randomWord);

        address winner = raffle.getRecentWinner();
        uint256 balanceBefore = winner.balance;

        vm.prank(winner);
        raffle.claimPrize();

        assertEq(winner.balance, balanceBefore + ENTRANCE_FEE * count);
        assertEq(address(raffle).balance, 0);
    }

    function testFuzz_PerformUpkeep_RevertsAnyTimeBeforeInterval(uint256 elapsedSeed) public {
        uint256 elapsed = bound(elapsedSeed, 0, INTERVAL - 1);
        _enter(alice);
        vm.warp(block.timestamp + elapsed);

        vm.expectRevert(abi.encodeWithSelector(Raffle.Raffle__UpkeepNotNeeded.selector, ENTRANCE_FEE, 1, 0));
        raffle.performUpkeep("");
    }

    function testFuzz_PerformUpkeep_WorksAnyTimeAfterInterval(uint256 elapsedSeed) public {
        uint256 elapsed = bound(elapsedSeed, INTERVAL, 365 days);
        _enter(alice);
        vm.warp(block.timestamp + elapsed);

        raffle.performUpkeep("");

        assertEq(uint256(raffle.getRaffleState()), uint256(Raffle.RaffleState.CALCULATING_WINNER));
    }

    function testFuzz_SetEntranceFee_NewFeeIsEnforced(uint256 feeSeed) public {
        uint256 newFee = bound(feeSeed, 1, 100 ether);
        raffle.setEntranceFee(newFee);

        vm.deal(alice, newFee);
        vm.prank(alice);
        raffle.enter{value: newFee}();

        assertEq(raffle.getRoundPrizePool(), newFee);
    }

    function testFuzz_SetEntranceFee_RevertsForAnyNonOwner(address caller) public {
        vm.assume(caller != address(this));

        vm.expectRevert();
        vm.prank(caller);
        raffle.setEntranceFee(1 ether);
    }

    function testFuzz_Rounds_RoundIdAndHistoryGrowTogether(uint256 roundsSeed, uint256 randomWord) public {
        uint256 rounds = bound(roundsSeed, 1, 6);
        for (uint256 i = 0; i < rounds; i++) {
            _enter(alice);
            _enter(bob);
            _fulfillWith(_startDraw(), uint256(keccak256(abi.encode(randomWord, i))));
        }

        assertEq(raffle.getRoundId(), rounds + 1);
        assertEq(raffle.getWinnerCount(), rounds);
        assertEq(raffle.getTotalPendingPrizes(), ENTRANCE_FEE * 2 * rounds);
        assertEq(address(raffle).balance, ENTRANCE_FEE * 2 * rounds);
    }
}
