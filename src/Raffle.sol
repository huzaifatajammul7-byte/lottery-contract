// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VRFConsumerBaseV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Raffle
/// @notice A decentralized lottery. Players pay an entrance fee, and after the interval has passed
///         a winner is picked with Chainlink VRF v2.5 (verifiable randomness). The winner takes the whole pot.
/// @dev Lifecycle of one round:
///      1. OPEN: players call enter(). The timer starts with the first player of the round.
///      2. Once `interval` seconds have passed, anyone (or Chainlink Automation) calls performUpkeep().
///         The state becomes CALCULATING_WINNER and a random number is requested from the VRF Coordinator.
///      3. The Coordinator calls back fulfillRandomWords() with the random number. The winner is picked,
///         the prize is credited to the winner, and the next round opens.
///      4. The winner calls claimPrize() to receive the ETH (pull payment, so a bad winner can never block the raffle).
///      Randomness NEVER comes from block.timestamp, blockhash, or similar values. Timestamps are only used for timing.
contract Raffle is VRFConsumerBaseV2Plus, ReentrancyGuard {
    /*//////////////////////////////////////////////////////////////
                             TYPES AND ERRORS
    //////////////////////////////////////////////////////////////*/

    enum RaffleState {
        OPEN,
        CALCULATING_WINNER
    }

    /// @notice One entry of the winner history.
    struct WinnerRecord {
        uint256 round;
        address winner;
        uint256 prize;
        uint256 timestamp;
    }

    error Raffle__InvalidEntranceFee();
    error Raffle__InvalidInterval();
    error Raffle__InvalidVrfConfig();
    error Raffle__ZeroAddress();
    error Raffle__WrongEntranceFee(uint256 sent, uint256 required);
    error Raffle__NotOpen();
    error Raffle__UpkeepNotNeeded(uint256 prizePool, uint256 numPlayers, uint256 raffleState);
    error Raffle__NothingToClaim();
    error Raffle__NothingToWithdraw();
    error Raffle__TransferFailed();
    error Raffle__NoPendingRequest();
    error Raffle__RequestNotTimedOut(uint256 availableAt);
    error Raffle__ConfigChangeNotAllowed();

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event RaffleEntered(uint256 indexed round, address indexed player, uint256 amount);
    event WinnerRequested(uint256 indexed round, uint256 indexed requestId);
    event WinnerPicked(uint256 indexed round, address indexed winner, uint256 prize);
    event PrizeClaimed(address indexed winner, uint256 amount);
    event EntranceFeeUpdated(uint256 oldFee, uint256 newFee);
    event VrfConfigUpdated(bytes32 keyHash, uint256 subscriptionId, uint32 callbackGasLimit, bool nativePayment);
    event StuckRequestCancelled(uint256 indexed round, uint256 indexed requestId);
    event StaleRandomnessIgnored(uint256 indexed requestId);
    event SubscriptionFunded(uint256 indexed subscriptionId, uint256 amount);
    event SubscriptionCancelled(uint256 indexed subscriptionId, address indexed refundTo);
    event ExcessWithdrawn(address indexed to, uint256 amount);

    /*//////////////////////////////////////////////////////////////
                         CONSTANTS AND IMMUTABLES
    //////////////////////////////////////////////////////////////*/

    /// @notice Blocks the VRF Coordinator waits before answering (more = safer against chain re-orgs).
    uint16 private constant REQUEST_CONFIRMATIONS = 3;
    /// @notice We only need one random number.
    uint32 private constant NUM_WORDS = 1;
    /// @notice If the VRF answer does not arrive within this time, anyone can unlock the raffle.
    uint256 public constant VRF_REQUEST_TIMEOUT = 1 days;

    /// @notice Seconds between the first player of a round and the moment a winner can be requested.
    uint256 private immutable i_interval;

    /*//////////////////////////////////////////////////////////////
                                 STORAGE
    //////////////////////////////////////////////////////////////*/

    // Raffle settings
    uint256 private s_entranceFee;

    // VRF settings
    bytes32 private s_keyHash;
    uint256 private s_subscriptionId;
    uint32 private s_callbackGasLimit;
    bool private s_nativePayment;

    // Round state
    RaffleState private s_raffleState;
    uint256 private s_roundId;
    uint256 private s_roundStartTime;
    uint256 private s_roundPrizePool;
    uint256 private s_lastRequestId;
    uint256 private s_requestedAt;

    // Participants. Rounds are stored separately, so a new round never needs an expensive "delete array".
    mapping(uint256 round => address[] players) private s_playersByRound;
    mapping(uint256 round => mapping(address player => uint256 entries)) private s_entriesByRound;

    // Prizes and history
    mapping(address winner => uint256 amount) private s_pendingPrizes;
    uint256 private s_totalPendingPrizes;
    WinnerRecord[] private s_winnerHistory;

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @param entranceFee Exact ETH amount (wei) needed to enter.
    /// @param interval Seconds between the first entry of a round and the draw.
    /// @param vrfCoordinator Address of the Chainlink VRF v2.5 Coordinator.
    /// @param keyHash The "gas lane" key hash (maximum gas price you accept for the VRF response).
    /// @param subscriptionId Existing VRF subscription id. Use 0 to let this contract create its own subscription
    ///        and add itself as consumer (it then must be funded with fundSubscriptionWithNative or by LINK).
    /// @param callbackGasLimit Gas given to fulfillRandomWords().
    /// @param nativePayment true = pay VRF in ETH from the subscription, false = pay in LINK.
    constructor(
        uint256 entranceFee,
        uint256 interval,
        address vrfCoordinator,
        bytes32 keyHash,
        uint256 subscriptionId,
        uint32 callbackGasLimit,
        bool nativePayment
    ) VRFConsumerBaseV2Plus(vrfCoordinator) {
        if (vrfCoordinator == address(0)) revert Raffle__ZeroAddress();
        if (entranceFee == 0) revert Raffle__InvalidEntranceFee();
        if (interval == 0) revert Raffle__InvalidInterval();
        if (callbackGasLimit == 0) revert Raffle__InvalidVrfConfig();

        uint256 subId = subscriptionId;
        if (subId == 0) {
            // Self-managed subscription: this contract is the owner and the only consumer.
            subId = s_vrfCoordinator.createSubscription();
            s_vrfCoordinator.addConsumer(subId, address(this));
        }

        i_interval = interval;
        s_entranceFee = entranceFee;
        s_keyHash = keyHash;
        s_subscriptionId = subId;
        s_callbackGasLimit = callbackGasLimit;
        s_nativePayment = nativePayment;
        s_raffleState = RaffleState.OPEN;
        s_roundId = 1;
    }

    /*//////////////////////////////////////////////////////////////
                               PLAYER ACTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Enter the current round by paying exactly the entrance fee.
    /// @dev The same address may enter several times. Each entry is one more ticket.
    function enter() external payable {
        if (s_raffleState != RaffleState.OPEN) revert Raffle__NotOpen();

        uint256 fee = s_entranceFee;
        if (msg.value != fee) revert Raffle__WrongEntranceFee(msg.value, fee);

        uint256 round = s_roundId;
        address[] storage players = s_playersByRound[round];
        if (players.length == 0) {
            // The timer of a round starts with its first player, so everybody has `interval` seconds to join.
            s_roundStartTime = block.timestamp;
        }
        players.push(msg.sender);
        s_entriesByRound[round][msg.sender] += 1;
        s_roundPrizePool += msg.value;

        emit RaffleEntered(round, msg.sender, msg.value);
    }

    /// @notice Withdraw the prize you won. Pull payment: the winner collects the ETH himself.
    function claimPrize() external nonReentrant {
        uint256 amount = s_pendingPrizes[msg.sender];
        if (amount == 0) revert Raffle__NothingToClaim();

        // Effects first, interaction last.
        s_pendingPrizes[msg.sender] = 0;
        s_totalPendingPrizes -= amount;
        emit PrizeClaimed(msg.sender, amount);

        (bool success,) = payable(msg.sender).call{value: amount}("");
        if (!success) revert Raffle__TransferFailed();
    }

    /*//////////////////////////////////////////////////////////////
                         DRAW (CHAINLINK AUTOMATION READY)
    //////////////////////////////////////////////////////////////*/

    /// @notice Tells a keeper (Chainlink Automation or anyone) if a winner can be requested now.
    /// @dev Upkeep is needed when: the raffle is OPEN, there is at least one player, and the interval has passed.
    function checkUpkeep(bytes memory /* checkData */ ) public view returns (bool upkeepNeeded, bytes memory) {
        bool isOpen = s_raffleState == RaffleState.OPEN;
        bool hasPlayers = s_playersByRound[s_roundId].length > 0;
        bool timePassed = hasPlayers && (block.timestamp - s_roundStartTime >= i_interval);

        upkeepNeeded = isOpen && hasPlayers && timePassed;
        return (upkeepNeeded, "");
    }

    /// @notice Starts the draw: asks the VRF Coordinator for a random number. Anyone can call it.
    /// @dev The conditions are checked again here, so nobody can trigger a draw too early.
    ///      If the request is rejected (for example an unfunded subscription) the whole call reverts and the
    ///      raffle simply stays OPEN.
    function performUpkeep(bytes calldata /* performData */ ) external {
        (bool upkeepNeeded,) = checkUpkeep("");
        if (!upkeepNeeded) {
            revert Raffle__UpkeepNotNeeded(s_roundPrizePool, s_playersByRound[s_roundId].length, uint256(s_raffleState));
        }

        s_raffleState = RaffleState.CALCULATING_WINNER;

        uint256 requestId = _requestRandomWinner();
        s_lastRequestId = requestId;
        s_requestedAt = block.timestamp;

        emit WinnerRequested(s_roundId, requestId);
    }

    /// @notice Unlocks a raffle whose VRF answer never arrived (for example the subscription ran out of funds).
    /// @dev Players and prize pool stay in the same round, so a new draw can be requested right away.
    ///      A late answer to the cancelled request is ignored in fulfillRandomWords().
    function recoverStuckRound() external {
        if (s_raffleState != RaffleState.CALCULATING_WINNER) revert Raffle__NoPendingRequest();

        uint256 availableAt = s_requestedAt + VRF_REQUEST_TIMEOUT;
        if (block.timestamp < availableAt) revert Raffle__RequestNotTimedOut(availableAt);

        uint256 oldRequestId = s_lastRequestId;
        s_lastRequestId = 0;
        s_raffleState = RaffleState.OPEN;

        emit StuckRequestCancelled(s_roundId, oldRequestId);
    }

    /*//////////////////////////////////////////////////////////////
                          OWNER (ACCESS CONTROL)
    //////////////////////////////////////////////////////////////*/

    /// @notice Change the entrance fee. Only possible between rounds (OPEN and no players yet).
    function setEntranceFee(uint256 newFee) external onlyOwner {
        _requireConfigurable();
        if (newFee == 0) revert Raffle__InvalidEntranceFee();

        uint256 oldFee = s_entranceFee;
        s_entranceFee = newFee;
        emit EntranceFeeUpdated(oldFee, newFee);
    }

    /// @notice Change the VRF settings. Only possible between rounds.
    function setVrfConfig(bytes32 keyHash, uint256 subscriptionId, uint32 callbackGasLimit, bool nativePayment)
        external
        onlyOwner
    {
        _requireConfigurable();
        if (subscriptionId == 0 || callbackGasLimit == 0) revert Raffle__InvalidVrfConfig();

        s_keyHash = keyHash;
        s_subscriptionId = subscriptionId;
        s_callbackGasLimit = callbackGasLimit;
        s_nativePayment = nativePayment;
        emit VrfConfigUpdated(keyHash, subscriptionId, callbackGasLimit, nativePayment);
    }

    /// @notice Cancel the subscription (only works if this contract owns it) and refund its balance to `to`.
    /// @dev Only possible between rounds. Afterwards call setVrfConfig() with a new subscription.
    function cancelSubscription(address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert Raffle__ZeroAddress();
        _requireConfigurable();

        uint256 subId = s_subscriptionId;
        emit SubscriptionCancelled(subId, to);
        s_vrfCoordinator.cancelSubscription(subId, to);
    }

    /// @notice Withdraw ETH that is not part of any prize (for example ETH forced in with selfdestruct).
    /// @dev Prize pools and unclaimed prizes can never be withdrawn by the owner.
    function withdrawExcessEth(address payable to) external onlyOwner nonReentrant {
        if (to == address(0)) revert Raffle__ZeroAddress();

        uint256 liabilities = s_roundPrizePool + s_totalPendingPrizes;
        uint256 balance = address(this).balance;
        if (balance <= liabilities) revert Raffle__NothingToWithdraw();

        uint256 excess = balance - liabilities;
        emit ExcessWithdrawn(to, excess);

        (bool success,) = to.call{value: excess}("");
        if (!success) revert Raffle__TransferFailed();
    }

    /// @notice Add ETH to the VRF subscription (used when nativePayment is true). Anyone may fund it.
    function fundSubscriptionWithNative() external payable {
        uint256 subId = s_subscriptionId;
        s_vrfCoordinator.fundSubscriptionWithNative{value: msg.value}(subId);
        emit SubscriptionFunded(subId, msg.value);
    }

    /*//////////////////////////////////////////////////////////////
                              VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function getEntranceFee() external view returns (uint256) {
        return s_entranceFee;
    }

    function getInterval() external view returns (uint256) {
        return i_interval;
    }

    function getRaffleState() external view returns (RaffleState) {
        return s_raffleState;
    }

    function getRoundId() external view returns (uint256) {
        return s_roundId;
    }

    function getRoundStartTime() external view returns (uint256) {
        return s_roundStartTime;
    }

    function getRoundPrizePool() external view returns (uint256) {
        return s_roundPrizePool;
    }

    function getNumberOfPlayers() external view returns (uint256) {
        return s_playersByRound[s_roundId].length;
    }

    function getPlayer(uint256 index) external view returns (address) {
        return s_playersByRound[s_roundId][index];
    }

    function getPlayers(uint256 round) external view returns (address[] memory) {
        return s_playersByRound[round];
    }

    function getEntries(uint256 round, address player) external view returns (uint256) {
        return s_entriesByRound[round][player];
    }

    function getPendingPrize(address winner) external view returns (uint256) {
        return s_pendingPrizes[winner];
    }

    function getTotalPendingPrizes() external view returns (uint256) {
        return s_totalPendingPrizes;
    }

    function getLastRequestId() external view returns (uint256) {
        return s_lastRequestId;
    }

    function getRequestedAt() external view returns (uint256) {
        return s_requestedAt;
    }

    function getSubscriptionId() external view returns (uint256) {
        return s_subscriptionId;
    }

    function getVrfConfig()
        external
        view
        returns (bytes32 keyHash, uint256 subscriptionId, uint32 callbackGasLimit, bool nativePayment)
    {
        return (s_keyHash, s_subscriptionId, s_callbackGasLimit, s_nativePayment);
    }

    function getWinnerCount() external view returns (uint256) {
        return s_winnerHistory.length;
    }

    function getWinnerRecord(uint256 index) external view returns (WinnerRecord memory) {
        return s_winnerHistory[index];
    }

    function getWinnerHistory() external view returns (WinnerRecord[] memory) {
        return s_winnerHistory;
    }

    /// @notice The winner of the latest finished round (address(0) if there is none yet).
    function getRecentWinner() external view returns (address) {
        uint256 count = s_winnerHistory.length;
        if (count == 0) return address(0);
        return s_winnerHistory[count - 1].winner;
    }

    /*//////////////////////////////////////////////////////////////
                         INTERNAL / VRF CALLBACK
    //////////////////////////////////////////////////////////////*/

    /// @dev Called by VRFConsumerBaseV2Plus.rawFulfillRandomWords(), which only accepts the VRF Coordinator.
    ///      This function must never revert, otherwise the Coordinator marks the fulfillment as failed.
    ///      That is why it does NOT send ETH (the winner claims it) and why it ignores outdated requests.
    function fulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) internal override {
        if (s_raffleState != RaffleState.CALCULATING_WINNER || requestId != s_lastRequestId) {
            emit StaleRandomnessIgnored(requestId);
            return;
        }

        uint256 round = s_roundId;
        address[] storage players = s_playersByRound[round];

        // The random number from Chainlink picks the winner.
        address winner = players[randomWords[0] % players.length];
        uint256 prize = s_roundPrizePool;

        s_winnerHistory.push(WinnerRecord({round: round, winner: winner, prize: prize, timestamp: block.timestamp}));
        s_pendingPrizes[winner] += prize;
        s_totalPendingPrizes += prize;

        // Close this round and open the next one.
        s_roundPrizePool = 0;
        s_lastRequestId = 0;
        s_roundId = round + 1;
        s_raffleState = RaffleState.OPEN;

        emit WinnerPicked(round, winner, prize);
    }

    function _requestRandomWinner() private returns (uint256) {
        VRFV2PlusClient.RandomWordsRequest memory request = VRFV2PlusClient.RandomWordsRequest({
            keyHash: s_keyHash,
            subId: s_subscriptionId,
            requestConfirmations: REQUEST_CONFIRMATIONS,
            callbackGasLimit: s_callbackGasLimit,
            numWords: NUM_WORDS,
            extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: s_nativePayment}))
        });
        return s_vrfCoordinator.requestRandomWords(request);
    }

    function _requireConfigurable() private view {
        if (s_raffleState != RaffleState.OPEN || s_playersByRound[s_roundId].length != 0) {
            revert Raffle__ConfigChangeNotAllowed();
        }
    }
}
