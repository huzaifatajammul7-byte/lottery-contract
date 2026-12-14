# Raffle: a decentralized lottery with Chainlink VRF v2.5 (Foundry)

Players pay an entrance fee. After the interval has passed, a **verifiable random number** from Chainlink VRF picks one winner, and the winner takes the whole pot.

- Language: Solidity `0.8.24`
- Tooling: Foundry (`forge`, `anvil`, `cast`)
- Libraries: Chainlink (`chainlink-brownie-contracts@1.1.1`, contains VRF v2.5 and its mock), OpenZeppelin `v5.0.2` (`ReentrancyGuard`), forge-std

```
Raffle/
├── src/
│   └── Raffle.sol          # the lottery contract
├── test/
│   └── Raffle.t.sol        # unit, fuzz, revert and mock-VRF tests
├── script/
│   └── Raffle.s.sol        # HelperConfig, DeployRaffle, AddConsumer
├── lib/                    # dependencies
├── foundry.toml
├── .env.example
└── README.md
```

`forge init` also creates `.gitignore` (keep it; it hides `.env` and build folders).

---

## 1. Setup on Windows (WSL Ubuntu)

Run these inside **Ubuntu (WSL)**, not PowerShell, unless it says PowerShell.

### 1.1 Install WSL (PowerShell as Administrator, once)

```powershell
wsl --install -d Ubuntu
```

Restart Windows if asked. Open "Ubuntu" from the Start menu and create your Linux user.

### 1.2 Install Foundry

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y git curl build-essential unzip   # git: needed by forge install. curl: downloads. unzip: for the zip file.
curl -L https://foundry.paradigm.xyz | bash          # downloads foundryup
source ~/.bashrc                                     # reload the shell so foundryup is found
foundryup                                            # installs forge, cast, anvil, chisel
forge --version
```

Tip: keep the project in your Linux home (`~/Raffle`), not in `/mnt/c/...` (much slower).

### 1.3 Create the project and install dependencies

**Option A: from the zip**

```bash
cd ~
unzip Raffle.zip
cd Raffle
git init
forge install foundry-rs/forge-std
forge install smartcontractkit/chainlink-brownie-contracts@1.1.1
forge install OpenZeppelin/openzeppelin-contracts@v5.0.2
printf "cache/\nout/\nbroadcast/\n.env\n" > .gitignore
```

**Option B: from scratch with `forge init`**

```bash
cd ~
forge init Raffle                      # creates folders, foundry.toml, lib/forge-std and a git repo
cd Raffle
rm src/Counter.sol test/Counter.t.sol script/Counter.s.sol   # delete the example files
rm -rf .github
forge install smartcontractkit/chainlink-brownie-contracts@1.1.1
forge install OpenZeppelin/openzeppelin-contracts@v5.0.2
```

Then copy this project's files over yours (`src/Raffle.sol`, `test/Raffle.t.sol`, `script/Raffle.s.sol`, `foundry.toml`, `.env.example`, `README.md`).

What the commands do:

| Command | Meaning |
| --- | --- |
| `forge init Raffle` | New Foundry project (also runs `git init`). |
| `forge install user/repo@tag` | Downloads a GitHub repo into `lib/` as a git submodule. `@tag` pins the version, so everybody builds the same code. |

If your Foundry asks for `--no-commit` (old versions), add it. If it says `--no-commit` is unknown (new versions), do not use it.

**Why `chainlink-brownie-contracts`?** It is the official Chainlink contracts repo packaged for Foundry. Version `1.1.1` includes `VRFConsumerBaseV2Plus` (VRF v2.5 consumer), `VRFV2PlusClient` and `VRFCoordinatorV2_5Mock` (the fake coordinator for local tests). Pinning the version keeps these files compatible with the contract.

### 1.4 Create `.env`, build and test

```bash
cp .env.example .env     # needed before running forge: foundry.toml reads ${SEPOLIA_RPC_URL} from it
forge build
forge test
```

---

## 2. Foundry configuration (`foundry.toml`)

| Setting | Meaning |
| --- | --- |
| `solc = "0.8.24"` | Exact compiler version (downloaded automatically). |
| `evm_version = "cancun"` | EVM rules to compile for (Sepolia supports them). |
| `optimizer`, `optimizer_runs = 200` | Smaller and cheaper bytecode. |
| `remappings` | Maps `@chainlink/contracts/...`, `@openzeppelin/contracts/...`, `forge-std/...` to folders inside `lib/`. |
| `[fuzz] runs = 256` | Each fuzz test runs with 256 random inputs. |
| `[rpc_endpoints]` | Names for networks: `--rpc-url sepolia`. |
| `[etherscan]` | API key for `--verify`. |
| `[profile.ci.fuzz]` | 1000 runs with `FOUNDRY_PROFILE=ci`. |

---

## 3. Lottery architecture

```
        enter() + ETH                          performUpkeep()                     fulfillRandomWords()
 player ───────────────►  OPEN  ──────────────────────────────►  CALCULATING_WINNER ──────────────────► OPEN (next round)
                          │  players[round] grows                  │ requestRandomWords()               │ winner picked
                          │  prize pool grows                      ▼                                    │ prize credited
                          │                                  VRF Coordinator ── random number ───────┘
                                                                                                         │
                                                                         winner calls claimPrize() ◄─────┘
```

### Participant management

- `enter()` needs **exactly** the entrance fee. A wrong amount reverts with `Raffle__WrongEntranceFee(sent, required)`.
- The same address can enter many times; each entry is one more ticket (`getEntries(round, player)`).
- Players are stored **per round**: `mapping(round => address[])`. When a round ends, the contract just moves to `round + 1`. It never deletes an array, which would cost more and more gas as players grow.
- The timer of a round starts with its **first** player, so everyone has `interval` seconds to join.
- Entering is blocked (`Raffle__NotOpen`) while the contract waits for the random number.

### Winner selection

`winner = players[randomWord % players.length]`

The random word comes only from Chainlink VRF. The contract never uses `block.timestamp`, `blockhash`, `prevrandao`, or similar values for randomness (miners/validators can influence them). `block.timestamp` is used **only** to measure the interval.

### Prize payout (pull payment)

When the winner is picked, the prize is only **credited** (`getPendingPrize`). The winner then calls `claimPrize()`.

Why not send the ETH directly in the VRF callback? The callback must never revert, and it has a gas limit. If the winner were a contract that rejects ETH, a direct payment would fail and the raffle could get stuck. With pull payments a bad winner only hurts himself, and the next round is already open.

`claimPrize()` sets the pending prize to 0 **before** sending (checks-effects-interactions) and uses OpenZeppelin `ReentrancyGuard`.

### Winner history and rounds

- `getWinnerCount()`, `getWinnerRecord(i)`, `getWinnerHistory()`, `getRecentWinner()`.
- Each record has: round, winner, prize, timestamp.
- `getRoundId()` is the current round (starts at 1). Old rounds stay readable with `getPlayers(round)`.

### Access control

The contract uses `ConfirmedOwner` from Chainlink (two-step ownership: `transferOwnership(new)` then `acceptOwnership()` from the new owner). The owner can:

| Function | Purpose | Limits |
| --- | --- | --- |
| `setEntranceFee(fee)` | Change the fee | Only between rounds (OPEN and no players) |
| `setVrfConfig(keyHash, subId, gasLimit, native)` | Change VRF settings | Only between rounds |
| `cancelSubscription(to)` | Cancel a subscription owned by the Raffle and refund it | Only between rounds |
| `withdrawExcessEth(to)` | Take ETH that is not prize money (for example forced in with `selfdestruct`) | Can never touch prize pools or unclaimed prizes |

Everything else (`enter`, `performUpkeep`, `claimPrize`, `recoverStuckRound`, `fundSubscriptionWithNative`) is open to everyone, so the raffle does not depend on the owner to run.

### Function reference

| Function | What it does |
| --- | --- |
| `constructor(...)` | Stores settings. If `subscriptionId` is 0, creates a VRF subscription and adds itself as consumer. |
| `enter()` | Pay the exact fee to join the current round. |
| `checkUpkeep(bytes)` | Returns `true` if: state is OPEN, there is at least one player, and `interval` seconds passed since the first player. |
| `performUpkeep(bytes)` | Re-checks the conditions, sets state to CALCULATING_WINNER, requests a random number, emits `WinnerRequested`. Anyone can call it. |
| `fulfillRandomWords(...)` | Internal VRF callback (only the Coordinator can reach it). Picks the winner, credits the prize, starts the next round. |
| `claimPrize()` | Winner collects the ETH. |
| `recoverStuckRound()` | If no answer arrives within `VRF_REQUEST_TIMEOUT` (1 day), anyone can reopen the raffle. |
| `fundSubscriptionWithNative()` | Add ETH to the VRF subscription (when paying VRF in ETH). |
| `get...()` | Read-only getters. |

### Custom errors and events

Errors: `Raffle__InvalidEntranceFee`, `Raffle__InvalidInterval`, `Raffle__InvalidVrfConfig`, `Raffle__ZeroAddress`, `Raffle__WrongEntranceFee`, `Raffle__NotOpen`, `Raffle__UpkeepNotNeeded`, `Raffle__NothingToClaim`, `Raffle__NothingToWithdraw`, `Raffle__TransferFailed`, `Raffle__NoPendingRequest`, `Raffle__RequestNotTimedOut`, `Raffle__ConfigChangeNotAllowed`.

Events: `RaffleEntered`, `WinnerRequested`, `WinnerPicked`, `PrizeClaimed`, `EntranceFeeUpdated`, `VrfConfigUpdated`, `StuckRequestCancelled`, `StaleRandomnessIgnored`, `SubscriptionFunded`, `SubscriptionCancelled`, `ExcessWithdrawn`.

---

## 4. Chainlink VRF v2.5

### The problem

Blockchains are deterministic. Anything the contract can read (timestamp, block hash...) can be predicted or influenced. A lottery built on those values can be cheated. **VRF (Verifiable Random Function)** creates a random number off-chain **together with a cryptographic proof**. The proof is checked on-chain, so nobody (not even Chainlink nodes, the owner, or validators) can fake or choose the number.

### The VRF Coordinator

The **VRF Coordinator** is a Chainlink contract that:

1. receives randomness requests from consumer contracts (our Raffle),
2. emits an event that Chainlink nodes watch,
3. receives the random number plus its proof from a node, verifies the proof,
4. calls back `rawFulfillRandomWords()` on the consumer. `VRFConsumerBaseV2Plus` only accepts that call from the Coordinator, then forwards it to our `fulfillRandomWords()`.

### Subscriptions and funding

Instead of paying per request, you use a **subscription**: an account inside the Coordinator that holds funds.

- A subscription has an **owner** and a list of **consumers** (contracts allowed to request).
- Each request is paid from the subscription balance, in **LINK** or in **native token (ETH)**, depending on the request flag `nativePayment`.
- You must **fund** it. If the balance runs out, requests fail.
- A consumer must be **added** to the subscription, otherwise the request reverts.

### Randomness request lifecycle

1. `performUpkeep()` builds a `RandomWordsRequest` (key hash, subscription id, confirmations, callback gas limit, number of words, extra args) and calls `requestRandomWords`. The Coordinator returns a `requestId`. The state becomes `CALCULATING_WINNER`.
2. The Coordinator waits for `requestConfirmations` (3) blocks. This protects against chain re-orgs.
3. A Chainlink node generates the random number with a proof (based on the **key hash** or "gas lane": the maximum gas price you accept).
4. The node calls the Coordinator, which verifies the proof and calls our callback.
5. `fulfillRandomWords()` picks the winner and opens the next round.

### Failure handling

| Risk | How it is handled |
| --- | --- |
| Request rejected (not a consumer, bad key hash, unfunded subscription) | The request is made inside `performUpkeep`. If it reverts, the whole call reverts and the raffle stays `OPEN`. |
| Answer never arrives (for example the subscription ran out of funds after the request) | After 1 day anyone calls `recoverStuckRound()`. Players and prize pool stay. A new draw can start immediately. |
| Late answer to a cancelled request | `fulfillRandomWords` compares the request id with the current one and ignores old ones (`StaleRandomnessIgnored`) instead of reverting. |
| Callback runs out of gas | The callback is small: no loops over players, no ETH transfer. `callbackGasLimit` is 500,000 and can be changed with `setVrfConfig`. |
| Winner contract rejects ETH | Prize is pulled with `claimPrize()`; nothing in the raffle depends on the winner. |
| Subscription cancelled | `setVrfConfig` points the raffle to a new subscription. |

### Chainlink Automation (optional)

`checkUpkeep` and `performUpkeep` follow the Chainlink Automation interface. You can register the deployed contract at https://automation.chain.link as a "Custom logic" upkeep (it costs LINK) and a robot will call `performUpkeep` for you. It is **optional**: `performUpkeep` is public, so anyone (or your own script with `cast send`) can trigger the draw once the conditions are met.

---

## 5. Testing

### Commands

```bash
forge build                                   # compile
forge test                                    # run all tests
forge test -vvv                               # traces for failed tests
forge test --match-test test_Fulfill          # only tests whose name contains this text
forge test --match-test testFuzz              # only fuzz tests
forge test --fuzz-runs 1000                   # more random inputs
forge test --gas-report                       # gas used per function
forge coverage                                # which lines are covered
forge snapshot                                # saves gas usage of each test in .gas-snapshot
forge fmt                                     # format the code
```

### Lifecycle

For each test function Foundry runs `setUp()` again on a fresh blockchain state, then the test. `setUp()` here deploys a **mock VRF Coordinator**, creates and funds a subscription, deploys the Raffle and adds it as consumer.

### Two ways to "answer" the VRF in tests

1. `coordinator.fulfillRandomWords(requestId, address(raffle))`: the mock creates its own random numbers and calls the raffle, exactly like production (used in the "mock VRF" tests).
2. `vm.prank(address(coordinator)); raffle.rawFulfillRandomWords(requestId, words)`: we choose the random number ourselves, so the test can check the exact winner (`players[word % n]`).

### What is covered

- **Deployment:** initial state, VRF config, invalid constructor values, self-managed subscription.
- **Entrance fee and players:** exact fee, too little/too much/zero, events, many tickets, order of players, timer, plain ETH rejected.
- **State:** `checkUpkeep` in every situation, `performUpkeep` reverts and success, request id, events.
- **Randomness and winner:** fulfillment, history, only the Coordinator can fulfill, unknown request ids ignored.
- **Prizes:** claim, double claim, non-winner claim, accumulation, **reentrancy attack blocked**, winner that rejects ETH.
- **Rounds:** separate players/prizes per round, timer restarts with the first player.
- **Failure handling:** stuck round recovery, late answers, request when the raffle is not a consumer.
- **Access control:** every owner function, non-owner reverts, two-step ownership.
- **Deploy script:** deploys on the local chain and runs a complete round.
- **Fuzz:** any wrong amount, 1 to 40 players, winner always equals `players[word % n]`, whole pot is paid, timing around the interval, any non-owner, several rounds.

---

## 6. Environment variables and keys

Copy `.env.example` to `.env`. Main variables:

| Variable | Used for |
| --- | --- |
| `SEPOLIA_RPC_URL` | Connect to Sepolia (`--rpc-url sepolia`). |
| `ETHERSCAN_API_KEY` | Contract verification. |
| `ANVIL_RPC_URL`, `ANVIL_PRIVATE_KEY` | Local deployment (the key is a fake key printed by Anvil). |
| `RAFFLE_ENTRANCE_FEE`, `RAFFLE_INTERVAL` | Optional raffle settings. |
| `VRF_SUBSCRIPTION_ID`, `VRF_NATIVE_PAYMENT`, `VRF_ADD_CONSUMER`, `VRF_NATIVE_FUND_AMOUNT` | Optional Sepolia VRF settings (see section 8). |
| `RAFFLE_ADDRESS` | Only for the `AddConsumer` script. |

Load them in your shell:

```bash
set -a; source .env; set +a
```

Rules: never commit `.env`, never put a real private key in code or chat, use a **separate wallet with test ETH only**, and prefer an encrypted keystore:

```bash
cast wallet import sepolia-deployer --interactive   # paste the key once, choose a password
cast wallet list
cast wallet address --account sepolia-deployer
```

Then sign with `--account sepolia-deployer`.

---

## 7. Local deployment with Anvil

**Terminal 1** (leave it running):

```bash
anvil
```

Copy "Private Key (0)" into `ANVIL_PRIVATE_KEY` in `.env`.

**Terminal 2:**

```bash
set -a; source .env; set +a

forge script script/Raffle.s.sol:DeployRaffle \
  --rpc-url $ANVIL_RPC_URL \
  --private-key $ANVIL_PRIVATE_KEY \
  --broadcast -vvvv
```

- `script/Raffle.s.sol:DeployRaffle` is the file and the contract (the file contains several).
- `--broadcast` sends the transactions. Without it, it is only a dry run.

What the script does on Anvil (chain id 31337):

1. `HelperConfig` deploys a **mock VRF Coordinator**.
2. The Raffle is deployed with subscription id `0`, so it creates its own subscription and adds itself as consumer.
3. A small helper contract funds that subscription with fake LINK (`100 ether` of mock balance).

Read the output for `Raffle deployed at` and `VRF Coordinator`. Then play a full round (replace `<RAFFLE>` and `<COORDINATOR>`):

```bash
# 1. Enter (0.01 ETH)
cast send <RAFFLE> "enter()" --value 0.01ether --private-key $ANVIL_PRIVATE_KEY --rpc-url $ANVIL_RPC_URL

# 2. Wait for the interval (30 s) or jump forward in time on Anvil
cast rpc evm_increaseTime 31 --rpc-url $ANVIL_RPC_URL
cast rpc evm_mine --rpc-url $ANVIL_RPC_URL

# 3. Check and start the draw
cast call <RAFFLE> "checkUpkeep(bytes)(bool,bytes)" 0x --rpc-url $ANVIL_RPC_URL
cast send <RAFFLE> "performUpkeep(bytes)" 0x --private-key $ANVIL_PRIVATE_KEY --rpc-url $ANVIL_RPC_URL

# 4. Act as the Chainlink node: answer the request with the mock coordinator
REQUEST_ID=$(cast call <RAFFLE> "getLastRequestId()(uint256)" --rpc-url $ANVIL_RPC_URL)
cast send <COORDINATOR> "fulfillRandomWords(uint256,address)" $REQUEST_ID <RAFFLE> \
  --private-key $ANVIL_PRIVATE_KEY --rpc-url $ANVIL_RPC_URL

# 5. See the winner and claim
cast call <RAFFLE> "getRecentWinner()(address)" --rpc-url $ANVIL_RPC_URL
cast send <RAFFLE> "claimPrize()" --private-key $ANVIL_PRIVATE_KEY --rpc-url $ANVIL_RPC_URL
```

`cast call` only reads (free). `cast send` creates a transaction. On Anvil nobody answers the VRF request automatically, so step 4 plays the role of the Chainlink node.

---

## 8. Sepolia deployment

### 8.1 Preparation

1. Create a **new wallet only for testing**, and get Sepolia ETH from a faucet (search "Sepolia faucet").
2. Put your Sepolia RPC URL (Alchemy/Infura/QuickNode) in `SEPOLIA_RPC_URL`, and an Etherscan API key in `ETHERSCAN_API_KEY`.
3. Save your key in an encrypted keystore: `cast wallet import sepolia-deployer --interactive`.
4. Check the balance:

```bash
cast balance $(cast wallet address --account sepolia-deployer) --rpc-url sepolia --ether
```

### 8.2 Choose how to pay for VRF

**Option B: the Raffle manages its own subscription (default, easiest).** Leave `VRF_SUBSCRIPTION_ID` empty. The Raffle creates its subscription and the script sends it `0.05` ETH (`VRF_NATIVE_FUND_AMOUNT`). VRF requests are paid in ETH (`nativePayment = true`). You only need Sepolia ETH, no LINK.

**Option A: your own subscription on the Chainlink website.**

1. Get test LINK at https://faucets.chain.link/sepolia.
2. Open https://vrf.chain.link, connect your wallet, switch to **Sepolia**.
3. Click **Create subscription**, confirm the transaction.
4. Click **Fund subscription** and send some LINK (for example 5 LINK). (ETH funding is also possible; then set `VRF_NATIVE_PAYMENT=true`.)
5. Copy the **Subscription ID** into `VRF_SUBSCRIPTION_ID` in `.env`.
6. Deploy (below). The script adds the Raffle as **consumer**. This only works if the deploying wallet owns the subscription. Otherwise set `VRF_ADD_CONSUMER=false` and add the consumer yourself on the website ("Add consumer", paste the Raffle address), or later run the `AddConsumer` script.

Subscription ids are very long numbers. Copy them exactly.

### 8.3 Deploy

Dry run first (nothing is sent):

```bash
forge script script/Raffle.s.sol:DeployRaffle --rpc-url sepolia --account sepolia-deployer -vvvv
```

Deploy and verify:

```bash
forge script script/Raffle.s.sol:DeployRaffle \
  --rpc-url sepolia \
  --account sepolia-deployer \
  --broadcast \
  --verify \
  -vvvv
```

The script uses the real Sepolia VRF v2.5 Coordinator `0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B` and the 500 gwei key hash `0x787d74ca...677ae`. Check both against the table at https://docs.chain.link/vrf/v2-5/supported-networks before deploying. Details are saved in `broadcast/Raffle.s.sol/11155111/run-latest.json`.

If the Raffle was deployed but not added as consumer (Option A):

```bash
set -a; source .env; set +a   # with RAFFLE_ADDRESS and VRF_SUBSCRIPTION_ID set
forge script script/Raffle.s.sol:AddConsumer --rpc-url sepolia --account sepolia-deployer --broadcast
```

### 8.4 Find your subscription (Option B)

```bash
cast call <RAFFLE> "getSubscriptionId()(uint256)" --rpc-url sepolia
```

Open `https://vrf.chain.link/sepolia/<that id>` to see its balance and requests.

### 8.5 Play on Sepolia

```bash
cast send <RAFFLE> "enter()" --value 0.01ether --account sepolia-deployer --rpc-url sepolia
# wait for the interval (60 s by default), then:
cast call <RAFFLE> "checkUpkeep(bytes)(bool,bytes)" 0x --rpc-url sepolia
cast send <RAFFLE> "performUpkeep(bytes)" 0x --account sepolia-deployer --rpc-url sepolia
# the Chainlink node answers after a few blocks (usually 1 to 3 minutes). Then:
cast call <RAFFLE> "getRecentWinner()(address)" --rpc-url sepolia
cast send <RAFFLE> "claimPrize()" --account sepolia-deployer --rpc-url sepolia   # only the winner can claim
```

Watch the state: `cast call <RAFFLE> "getRaffleState()(uint8)" --rpc-url sepolia` (`0` = OPEN, `1` = CALCULATING_WINNER).

### 8.6 Verify manually (if `--verify` failed)

Run `foundryup` first (Etherscan changed its API; old Foundry versions can fail). Then use the **same constructor arguments as in the deployment**. Example for Option B (subscription id `0`, native payment `true`):

```bash
forge verify-contract <RAFFLE> src/Raffle.sol:Raffle \
  --chain sepolia \
  --constructor-args $(cast abi-encode "constructor(uint256,uint256,address,bytes32,uint256,uint32,bool)" \
      10000000000000000 60 0x9ddfaca8183c41ad55329bdeed9f6a8d53168b1b \
      0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae 0 500000 true) \
  --etherscan-api-key $ETHERSCAN_API_KEY \
  --watch
```

Notice that the subscription argument is the value passed to the constructor (`0`), not the id that the Raffle created. For Option A use your subscription id and `false` (or `true` if you pay in ETH).

---

## 9. Security best practices used and recommended

- Randomness comes only from Chainlink VRF (never `block.timestamp`, `blockhash`, `prevrandao`).
- The VRF callback never reverts on purpose, has no unbounded loops, and sends no ETH.
- Pull payments, checks-effects-interactions, and `ReentrancyGuard` on every function that sends ETH.
- Accounting: prize pools and pending prizes are tracked in variables, so forced ETH cannot change who gets what.
- Two-step ownership and owner functions that cannot touch players' money.
- Configuration can only change between rounds, so rules never change under players' feet.
- Custom errors, events for every important change, pinned Solidity and library versions.
- Keep the subscription funded. Watch it on vrf.chain.link.
- Never commit `.env`. Use keystores. Test on Sepolia first, and get an independent audit before real money.

Known limits (by design, for a learning project): one pot per round with one winner; a single player can win his own money back; the raffle needs someone (you, a bot, or Chainlink Automation) to call `performUpkeep`.

---

## 10. Troubleshooting

| Problem | Fix |
| --- | --- |
| `forge: command not found` | `source ~/.bashrc`, then `foundryup`. |
| `Source "@chainlink/..." not found` | Run the `forge install` commands and check `remappings`. |
| `lib/` is empty after cloning | `git submodule update --init --recursive` |
| Error about an environment variable | Create `.env` (`cp .env.example .env`). |
| `HelperConfig__UnsupportedChain` | You are on a chain that is not Anvil (31337) or Sepolia (11155111). |
| `performUpkeep` reverts with `Raffle__UpkeepNotNeeded` | You need at least one player and the interval must have passed. Read the three numbers in the error: prize pool, players, state. |
| `performUpkeep` reverts with an unclear error | The Raffle is not a consumer of the subscription, the subscription id or key hash is wrong, or the subscription has no funds. |
| Winner not picked after several minutes on Sepolia | Check the subscription balance on vrf.chain.link. After 1 day call `recoverStuckRound()`. |
| `Raffle__NothingToClaim` | Only the winner has a prize. Check `getPendingPrize(<address>)`. |
| Slow builds | Keep the project in `~/`, not `/mnt/c/`. |
