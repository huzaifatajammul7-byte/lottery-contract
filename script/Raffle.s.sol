// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {VRFCoordinatorV2_5Mock} from "@chainlink/contracts/src/v0.8/vrf/mocks/VRFCoordinatorV2_5Mock.sol";
import {Raffle} from "../src/Raffle.sol";

/// @dev Minimal interfaces. They only contain the functions the scripts call.
interface IVrfConsumerAdmin {
    function addConsumer(uint256 subId, address consumer) external;
}

interface IMockSubscriptionFunding {
    function fundSubscription(uint256 subId, uint256 amount) external;
}

/// @notice Helper used ONLY on Anvil. It funds the mock subscription of a Raffle.
/// @dev Why a helper contract? A self-managed subscription id is computed on-chain (it depends on the block hash).
///      If the script read the id and used it in a later transaction, the value seen during the simulation could
///      differ from the real one. This helper reads the id INSIDE its own transaction, so it is always correct.
contract LocalSubscriptionFunder {
    function fund(address coordinator, address raffle, uint96 amount) external {
        IMockSubscriptionFunding(coordinator).fundSubscription(Raffle(raffle).getSubscriptionId(), amount);
    }
}

/// @notice Chooses the settings for the chain we run on (Anvil or Sepolia).
/// @dev Anvil (31337): deploys a mock VRF Coordinator. Sepolia (11155111): uses the real Chainlink VRF v2.5.
///
///      Optional environment variables (all have defaults):
///        RAFFLE_ENTRANCE_FEE      entrance fee in wei           (default 0.01 ether)
///        RAFFLE_INTERVAL          seconds between entry and draw (default 30 on Anvil, 60 on Sepolia)
///        VRF_SUBSCRIPTION_ID      Sepolia only. Existing subscription from vrf.chain.link (default 0 = the
///                                 Raffle creates and manages its own subscription)
///        VRF_NATIVE_PAYMENT       Sepolia only. true = pay VRF with ETH, false = pay with LINK
///                                 (default: true when the Raffle manages its own subscription, else false)
///        VRF_NATIVE_FUND_AMOUNT   Sepolia only. ETH (wei) sent to a self-managed subscription (default 0.05 ether)
///        VRF_ADD_CONSUMER         Sepolia only. true = the script adds the Raffle as consumer of your subscription
///                                 (default true)
contract HelperConfig is Script {
    error HelperConfig__UnsupportedChain(uint256 chainId);

    struct NetworkConfig {
        uint256 entranceFee;
        uint256 interval;
        address vrfCoordinator;
        bytes32 keyHash;
        uint256 subscriptionId;
        uint32 callbackGasLimit;
        bool nativePayment;
        bool isLocal;
        uint256 nativeFundAmount;
        bool addConsumer;
    }

    uint256 public constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 public constant ANVIL_CHAIN_ID = 31337;

    // Mock settings (same values Chainlink uses in its own examples)
    uint96 public constant MOCK_BASE_FEE = 0.25 ether;
    uint96 public constant MOCK_GAS_PRICE_LINK = 1e9;
    int256 public constant MOCK_WEI_PER_UNIT_LINK = 4e15;

    /// @dev Sepolia 500 gwei gas lane.
    bytes32 public constant SEPOLIA_KEY_HASH = 0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae;

    NetworkConfig private s_activeConfig;

    constructor() {
        if (block.chainid == SEPOLIA_CHAIN_ID) {
            s_activeConfig = _getSepoliaConfig();
        } else if (block.chainid == ANVIL_CHAIN_ID) {
            s_activeConfig = _getAnvilConfig();
        } else {
            revert HelperConfig__UnsupportedChain(block.chainid);
        }
    }

    function getConfig() external view returns (NetworkConfig memory) {
        return s_activeConfig;
    }

    function _getSepoliaConfig() private view returns (NetworkConfig memory) {
        uint256 subscriptionId = vm.envOr("VRF_SUBSCRIPTION_ID", uint256(0));
        bool selfManaged = subscriptionId == 0;

        return NetworkConfig({
            entranceFee: vm.envOr("RAFFLE_ENTRANCE_FEE", uint256(0.01 ether)),
            interval: vm.envOr("RAFFLE_INTERVAL", uint256(60)),
            vrfCoordinator: _sepoliaVrfCoordinator(),
            keyHash: SEPOLIA_KEY_HASH,
            subscriptionId: subscriptionId,
            callbackGasLimit: 500_000,
            nativePayment: vm.envOr("VRF_NATIVE_PAYMENT", selfManaged),
            isLocal: false,
            nativeFundAmount: vm.envOr("VRF_NATIVE_FUND_AMOUNT", uint256(0.05 ether)),
            addConsumer: vm.envOr("VRF_ADD_CONSUMER", true)
        });
    }

    function _getAnvilConfig() private returns (NetworkConfig memory) {
        // Deploy the fake VRF Coordinator.
        vm.startBroadcast();
        VRFCoordinatorV2_5Mock mock =
            new VRFCoordinatorV2_5Mock(MOCK_BASE_FEE, MOCK_GAS_PRICE_LINK, MOCK_WEI_PER_UNIT_LINK);
        vm.stopBroadcast();

        return NetworkConfig({
            entranceFee: vm.envOr("RAFFLE_ENTRANCE_FEE", uint256(0.01 ether)),
            interval: vm.envOr("RAFFLE_INTERVAL", uint256(30)),
            vrfCoordinator: address(mock),
            keyHash: bytes32(0), // the mock ignores the key hash
            subscriptionId: 0, // the Raffle creates its own subscription
            callbackGasLimit: 500_000,
            nativePayment: false,
            isLocal: true,
            nativeFundAmount: 0,
            addConsumer: false
        });
    }

    /// @dev Official Chainlink VRF v2.5 Coordinator on Sepolia (written as bytes so it needs no checksum).
    function _sepoliaVrfCoordinator() private pure returns (address) {
        return address(bytes20(hex"9ddfaca8183c41ad55329bdeed9f6a8d53168b1b"));
    }
}

/// @notice Deploys the Raffle and configures its VRF subscription.
/// @dev The signer is NOT in this file. Pass it with --account <keystore> or --private-key.
///      Anvil:   deploys the Raffle (it creates its own subscription) and funds it with fake LINK.
///      Sepolia: either
///        A) VRF_SUBSCRIPTION_ID set    -> uses your subscription from vrf.chain.link and adds the Raffle as consumer
///        B) VRF_SUBSCRIPTION_ID unset  -> the Raffle creates its own subscription, and the script funds it with ETH
contract DeployRaffle is Script {
    uint96 public constant MOCK_FUND_AMOUNT = 100 ether;

    function run() external returns (Raffle raffle, HelperConfig helperConfig) {
        helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();

        vm.startBroadcast();

        raffle = _deployRaffle(config);

        if (config.isLocal) {
            new LocalSubscriptionFunder().fund(config.vrfCoordinator, address(raffle), MOCK_FUND_AMOUNT);
        } else if (config.subscriptionId == 0) {
            raffle.fundSubscriptionWithNative{value: config.nativeFundAmount}();
        } else if (config.addConsumer) {
            IVrfConsumerAdmin(config.vrfCoordinator).addConsumer(config.subscriptionId, address(raffle));
        }

        vm.stopBroadcast();

        console2.log("Chain id:", block.chainid);
        console2.log("Raffle deployed at:", address(raffle));
        console2.log("VRF Coordinator:", config.vrfCoordinator);
        console2.log("Entrance fee (wei):", config.entranceFee);
        console2.log("Interval (seconds):", config.interval);
        if (config.subscriptionId == 0) {
            console2.log("Subscription: created by the Raffle. Read its id with: cast call <RAFFLE> 'getSubscriptionId()(uint256)'");
        } else {
            console2.log("Subscription id:", config.subscriptionId);
        }
    }

    function _deployRaffle(HelperConfig.NetworkConfig memory config) private returns (Raffle) {
        return new Raffle(
            config.entranceFee,
            config.interval,
            config.vrfCoordinator,
            config.keyHash,
            config.subscriptionId,
            config.callbackGasLimit,
            config.nativePayment
        );
    }
}

/// @notice Adds an already deployed Raffle as consumer of a subscription you own.
/// @dev Needs RAFFLE_ADDRESS and VRF_SUBSCRIPTION_ID in the environment.
///      forge script script/Raffle.s.sol:AddConsumer --rpc-url sepolia --account sepolia-deployer --broadcast
contract AddConsumer is Script {
    function run() external {
        address raffle = vm.envAddress("RAFFLE_ADDRESS");
        uint256 subscriptionId = vm.envUint("VRF_SUBSCRIPTION_ID");

        HelperConfig helperConfig = new HelperConfig();
        HelperConfig.NetworkConfig memory config = helperConfig.getConfig();

        vm.startBroadcast();
        IVrfConsumerAdmin(config.vrfCoordinator).addConsumer(subscriptionId, raffle);
        vm.stopBroadcast();

        console2.log("Added consumer:", raffle);
        console2.log("To subscription:", subscriptionId);
    }
}
