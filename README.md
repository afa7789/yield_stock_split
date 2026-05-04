# yield_stock_split

Solidity library (Foundry/Forge) that adds, to any ERC20, **programmable yield
+ instant stock split / reverse split** operations.

Inspired by things like stETH (rebase via index) and real-world stock
exchange operations (split / reverse split). It solves three problems that
are expensive or impossible in traditional ERC20s:

1. **Continuous yield on token** without iterating holders.
2. **Multiple accumulable yields with start and end dates** — for running
   bonuses/promotions that overlap or succeed each other.
3. **Double or reduce everyone's balance in a single transaction**, on any
   day, in any order — no token migration, no snapshot, no cooldown.

The common thread that makes all this viable: **no operation iterates
holders.** Every write is O(1) or O(programs). It doesn't matter if the
token has 10 or 10 million wallets — the gas limit stops being a problem
because the problem stops existing.

---

## Quick start

```solidity
// Solidity ^0.8.24
import {YieldToken} from "yield_stock_split/YieldToken.sol";

YieldToken token = new YieldToken("Yield", "YLD", manager);

// 1. Mint 1000 tokens to alice (everyone already exists? just mint more)
token.mint(alice, 1_000e18);

// 2. Yield program: 5% APY for 1 year
uint128 r = token.APYBpsToRate(500);
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 365 days), r);

// 3. Extra accumulable yield: +3% APY for the next 30 days only
//    (during overlap balances earn 5% + 3% = 8%)
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 30 days),
                       token.APYBpsToRate(300));

// 4. Stock split 2:1 — everyone's balance doubles, in one tx
token.applySplit(2, 1);

// 5. Reverse split 1:2 — everyone's balance halves, in one tx
//    (can be today, tomorrow, or five minutes after the previous split)
token.applySplit(1, 2);
```

Gas cost of each of these operations: **constant**, regardless of how many
holders the token has.

---

## Structure (OpenZeppelin style)

```
src/
  ERC20YieldSplit.sol     <- abstract library. Base ERC20 + yield + split.
                             No access control. Internal hooks.
  YieldToken.sol          <- concrete example: wires base to a single `manager`.
test/
  ERC20YieldSplit.t.sol   <- tests showing library-style integration
                             (ex: subclass with two roles owner/treasurer)
  YieldToken.t.sol        <- tests for the concrete example, covering all
                             library scenarios via public API
```

The separation follows the OpenZeppelin pattern: `ERC20YieldSplit` is the
**reusable abstraction**; `YieldToken` is one of infinitely many ways to wire
it into access control. You can inherit the base and plug in your favorite
system (Ownable, AccessControl, multisig, DAO, governor, timelock — whatever).

### Internal hooks you expose outward

The abstract base exposes these `internal` hooks:

```solidity
function _mint(address to, uint256 amount) internal virtual;
function _burn(address from, uint256 amount) internal virtual;
function _addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    internal virtual returns (uint256 id);
function _deactivateYieldProgram(uint256 id) internal virtual;
function _applySplit(uint256 numerator, uint256 denominator) internal virtual;
```

You inherit and decide who can call each one. Here's how it looks using two
roles (owner + treasurer):

```solidity
import {ERC20YieldSplit} from "yield_stock_split/ERC20YieldSplit.sol";

contract MyToken is ERC20YieldSplit {
    address public owner;
    address public treasurer;

    constructor(address o, address t) ERC20YieldSplit("My", "MY") {
        owner = o;
        treasurer = t;
    }

    modifier onlyOwner() { require(msg.sender == owner); _; }
    modifier onlyTreasurer() { require(msg.sender == treasurer); _; }

    // Treasury mints and burns tokens
    function mint(address to, uint256 amt) external onlyTreasurer { _mint(to, amt); }
    function burn(address from, uint256 amt) external onlyTreasurer { _burn(from, amt); }

    // Owner controls the ruler: yield and splits
    function applySplit(uint256 n, uint256 d) external onlyOwner { _applySplit(n, d); }
    function addProgram(uint64 s, uint64 e, uint128 r) external onlyOwner
        returns (uint256) { return _addYieldProgram(s, e, r); }
    function cancelProgram(uint256 id) external onlyOwner { _deactivateYieldProgram(id); }
}
```

This example is in [`test/ERC20YieldSplit.t.sol`](./test/ERC20YieldSplit.t.sol)
(`contract DualRoleToken`) — fully tested.

If you want the easy path, use `YieldToken.sol` as is: single manager
with a single address.

---

## The core idea, in three lines

```
balanceOf(user) = shares[user] * yieldIndex / 1e27
```

- `shares[user]` only changes on transfer / mint / burn.
- `yieldIndex` changes over time (yield) and on events (split). It's a single
  global storage. Modifying it is one write.
- Any holder's balance is a **read** that performs a multiplication.
  Yield is already applied, even if no one has touched the person's account.

---

## What the library gives you

### 1. Accumulable yield with maturity

```solidity
uint128 r = token.APYBpsToRate(500); // 5% APY linear
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 365 days), r);
```

- `start` and `end` define the window. `end = 0` = perpetual.
- **Multiple programs run simultaneously**: rates **sum** within the overlap
  segment. 5% program + 3% program for 1 year overlapped = 8% effective
  for that 1 year.
- Programs cannot be retroactive (`start >= block.timestamp`).
- `deactivateYieldProgram(id)` cuts an ongoing program (past yield
  is preserved, future is zeroed).

Test-covered cases:

| Scenario | Test |
|---|---|
| Single 10% program for 1 year | `test_singleProgramAccruesOverTime` |
| Program with end date leaves balance frozen | `test_programWithEndDateStops` |
| Cancellation freezes yield | `test_programDeactivationFreezesYield` |
| Two 100% overlapping programs sum rates | `test_overlappingProgramsCompose` |
| Partial overlap: contract segments correctly | `test_partialOverlapPrograms` |
| Sequential programs, different rates | `test_threeSequentialProgramsDifferentRates` |
| Program starts in the future | `test_programScheduledForFuture` |

### 2. Stock split / reverse split — `applySplit`

```solidity
token.applySplit(2, 1); // 2-for-1: everyone doubles
token.applySplit(1, 2); // 1-for-2: everyone halves
token.applySplit(3, 2); // 50% bonus
```

Cost: **O(1)**. Performs a multiplication on `yieldIndex`. Every balance
reflects this on the next read.

**No cooldown.** The manager can double today and halve tomorrow
if they want. Can chain three splits in the same block. All tested:

- `test_splitDoublesAllBalances`
- `test_reverseSplitHalves`
- **`test_doubleTodayHalveTomorrow`** — exactly the case "double one day, halve the next"
- **`test_threeSplitsInOneTransaction`** — three splits in sequence in one block
- `test_splitDoesNotInterruptRunningProgram` — split combines with active yield
- `test_splitAfterTwoYearsCombinesWithYield` — 2 years yield + 2:1 split

### Why this is useful in real life

- **Tokenization of shares/real estate/funds**: NAV changes → `applySplit` reflects it.
  No migration, no snapshot.
- **Stablecoins with embedded yield** (like aDAI, stETH, sUSDe): rate per
  second is literally this.
- **Loyalty programs with seasonal bonuses**: permanent 2% program +
  Black Friday program of +5% for 7 days. They overlap, sum, expire
  on their own.
- **Programmed maturities**: "yield ends on Dec 31" — put `end`
  in the program. No keeper needed to turn it off.
- **Discrete market events**: bonuses, monthly inflation adjustments,
  reduction due to pool loss — anything modeled as
  "multiplier on the index" goes into `applySplit`.
- **Salary/vesting tokens with revisions**: manager adds a new
  program when the rule changes. The past stays intact.

The flexibility to **double one day and halve the next** seems strange
until you remember that this *is* the operation stock exchanges do all the time
(split + reverse split), and that algorithmic stablecoins need it to
defend their peg, and that tokenized funds need it to reflect AUM. In
traditional contracts, each of these operations would require iterating holders or
migrating tokens. Here, it's one transaction.

---

## Streaming payments vs. rebase index — when to use which

There's another common way to "provide yield on tokens": **streaming payments**
(like Sablier / Superfluid). Each holder has a continuous stream receiving
`rate × balance × dt`, claim-on-pull or push-lazy.

The design boundary between streaming and rebase becomes clear like this:

| Operation | Streaming payments | Rebase index (this library) |
|---|---|---|
| Continuous yield, fixed rate | ✅ | ✅ |
| Accumulable yields with different windows | ✅ trivial (sum streams) | ✅ (`addYieldProgram`, rates sum) |
| **Stock split (1 becomes 2)** | ✅ via proportional mint | ✅ via `applySplit(2,1)` O(1) |
| **Reverse split (2 becomes 1)** | ❌ requires migrating to new token | ✅ via `applySplit(1,2)` O(1) |
| Compatibility with naive wallets | ✅ "real" balance always correct | ⚠️ it's rebase — some explorers calculate wrong |
| Gas on N holders | O(1) global write; claim O(1) per holder | O(1) total, no claim |
| Yield in another asset (ex: dividend in USDC) | ✅ natural | needs extra layer |

**Practical summary**: streaming can't *reverse-split* without swapping the token,
because holders hold real tokens and the contract has no authority to
force-burn them. Rebase solves this for free because the holder never
holds "loose" tokens — they hold shares, and the ruler that converts share→balance is
what changes. It's *exactly* the mechanics of stock splits on a real
stock exchange.

The cost of rebase is compatibility: some old dApps/wallets don't
know that balance varies without a `Transfer` event. Serious wallets (Etherscan,
MetaMask, Rabby) already understand the stETH/aTokens pattern, so in practice
this only hurts if you need to list on some old AMM.

---

## About snapshots

Classic question: *need snapshot? how to handle snapshot with many
holders and gas limits?*

**For providing yield itself: no need.** Yield is a function of time and index.
No one needs to freeze anything. OpenZeppelin's `ERC20Snapshot` is expensive
exactly because it stores history **per holder**, and that's what this
design avoids.

**If you want historical balance (governance, dividend in another asset):**
the base already stores `_indexHistory[]` — checkpoints `(timestamp, index)` every
time the index changes. For complete `balanceOfAt(user, t)` you'd still need
**per-user share checkpoints**, updated on transfer/mint/burn
(like `ERC20Votes` from OZ). I didn't include it to keep the library lightweight, but
it's a direct extension. Cost: O(log n) per read, never iterating holders.

| You want… | Need snapshot? | What to do |
|---|---|---|
| Continuous yield | No | Yield program. |
| Programs with maturity and accumulable | No | `addYieldProgram` with `start`/`end`. |
| "Double tokens" / "Halve" | No | `applySplit`. |
| User balance at past block | Yes | Checkpoint **per user** over shares + `_indexHistory` (already has). Search O(log n). |
| Know `totalSupply` at past block | Yes, lightweight | Checkpoint `_totalShares` on mint/burn. |

---

## How accrual works when programs overlap

Imagine two programs:

- A: 10% APY from t=0 until t=2 years
- B: 10% APY from t=1 year until t=3 years

If you go 3 years without calling `accrue` and request `balanceOf` at the end, the
contract needs to know:

- year 1: only A applies → +10%
- year 2: A and B apply → +20% (summing rates)
- year 3: only B applies → +10%

To do this correctly, `_currentIndex()` does three things:

1. Collects **breakpoints** — all `start`/`end` of programs that fall
   within the window `[lastAccrual, now]`.
2. Sorts the breakpoints (insertion sort; programs are few and
   controlled by the manager).
3. For each sub-segment between consecutive breakpoints, **sums** the rates
   of active programs in that sub-segment and applies
   `idx *= (1 + sum * dt)`.

Result: 1000 → 1100 → 1320 → 1452 (tested in
`test_partialOverlapPrograms`).

Trade-off: the application is **linear within each sub-segment, compounded
between sub-segments**. It's not pure continuous compound interest (which would give
~1.21 per year at 20%, vs. our 1.20). The error is a fraction of a basis point in
short windows and reasonable rates. To switch to true continuous compounding,
you need `rpow` (like MakerDAO) — it's more expensive in gas. I
didn't do it because in practice no one notices the difference.

---

## How to run

Prerequisites: [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone --recurse-submodules https://github.com/afa7789/yield_stock_split
cd yield_stock_split
forge build
forge test
forge test -vvv
forge test --match-test test_doubleTodayHalveTomorrow -vvv
```

If you forgot the `--recurse-submodules`:

```bash
git submodule update --init --recursive
```

### Using as a dependency

Inside your Foundry project:

```bash
forge install afa7789/yield_stock_split
```

And in your contract:

```solidity
import {ERC20YieldSplit} from "yield_stock_split/ERC20YieldSplit.sol";
```

### Deploy the concrete example

```bash
forge create src/YieldToken.sol:YieldToken \
  --rpc-url $RPC_URL \
  --private-key $PRIVATE_KEY \
  --constructor-args "Yield" "YLD" 0xYourManagerAddress
```

---

## Summary API

### `ERC20YieldSplit` (abstract)

```solidity
// Public ERC20
function totalSupply() public view virtual returns (uint256);
function balanceOf(address) public view virtual returns (uint256);
function transfer(address to, uint256 amount) external returns (bool);
function transferFrom(address from, address to, uint256 amount) external returns (bool);
function approve(address spender, uint256 amount) external returns (bool);

// Specific
function sharesOf(address) external view returns (uint256);
function currentIndex() external view returns (uint256);
function programsLength() external view returns (uint256);
function programs(uint256 id) external view returns (YieldProgram memory);
function indexHistoryLength() external view returns (uint256);
function indexHistory(uint256 i) external view returns (IndexPoint memory);
function APYBpsToRate(uint256 apyBps) public pure returns (uint128);
function accrue() external;

// Internal hooks for subclass to expose with own access control
function _mint(address to, uint256 amount) internal virtual;
function _burn(address from, uint256 amount) internal virtual;
function _addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    internal virtual returns (uint256 id);
function _deactivateYieldProgram(uint256 id) internal virtual;
function _applySplit(uint256 numerator, uint256 denominator) internal virtual;
```

### `YieldToken` (concrete, access control example)

Same surface as the base, plus:

```solidity
function manager() external view returns (address);
function setManager(address newManager) external; // onlyManager
function mint(address to, uint256 amount) external; // onlyManager
function burn(address from, uint256 amount) external; // onlyManager
function addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    external returns (uint256); // onlyManager
function deactivateYieldProgram(uint256 id) external; // onlyManager
function applySplit(uint256 numerator, uint256 denominator) external; // onlyManager
```

---

## Trade-offs and what was left out

| Thing | Status | Why |
| --- | --- | --- |
| Linear interest per sub-segment | Implemented | Error <1 bp at typical rates, cheap gas. |
| Continuous compound interest (`rpow`) | Not present | Swapping is one function; only worth it with very high rates. |
| `balanceOfAt(user, t)` | Has `_indexHistory`, missing per-user share checkpoints | Direct extension in `ERC20Votes` style. |
| `Transfer` events on accrue/split | Does not emit | In rebase, emitting a Transfer per holder doesn't scale — it's exactly what we're avoiding. Rebase indexers read the index. |
| Multisig / DAO managers | Not present (in concrete example) | Base is agnostic. The `YieldToken` example uses a single address; inherit and swap to Ownable/AccessControl/Safe at will. |
| Permit (EIP-2612) | Not present | Standard addition if you need gasless approve. |
| Pausability | Not present | Standard addition if you need it. |
| Limit on number of programs | Not present | Manager controls it. In production, I recommend a cap (~50) to keep `accrue` cheap (it's O(programs²) in worst case). |

---

## License

MIT.
