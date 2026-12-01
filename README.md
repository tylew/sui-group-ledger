# sui-group-ledger

A small, auditable Sui Move package for group expenses: think Venmo Groups with
Splitwise-style netting, settled in a single coin type (USDC in practice).

> Status: v1, unaudited, not deployed to any network.

## Model: expense-first netting (not a prepaid pool)

1. Members record **real-world payments** as expenses with splits
   ("I paid $600 for dinner, split between the three of us").
2. The contract keeps a **signed running net** per member:
   - `net > 0`: the group owes them, so they can **withdraw**.
   - `net < 0`: they owe the group, so they should **deposit**.
3. Settlement is **asynchronous**. Debtors deposit `Coin<T>` into the shared
   `Group` object, which moves their net up toward 0. Creditors withdraw, which
   moves their net down toward 0. A withdrawal is limited to
   `min(positive net, pool balance)`.

Nobody pays anyone directly. Every debtor pays the pool and every creditor draws
from it, so the order of settlement does not matter.

### Example ($600 dinner, then a $90 taxi)

| Step | Admin | Bob | Carol | Pool |
|---|---|---|---|---|
| Admin pays $600 dinner, split 3 ways | +400 | -200 | -200 | 0 |
| Bob pays $90 taxi, split 3 ways | +370 | -140 | -230 | 0 |
| Bob deposits 40 | +370 | -100 | -230 | 40 |
| Admin withdraws 40 (all that's available) | +330 | -100 | -230 | 0 |
| Bob deposits 100, Carol deposits 230 | +330 | 0 | 0 | 330 |
| Admin withdraws 330 | 0 | 0 | 0 | 0 |

## Invariants

Let `total_credit = Σ max(net_i, 0)` and `total_debt = Σ max(-net_i, 0)`.

**I1 (the main one):** `Σ net_i == pool_balance`, or equivalently
`total_credit - total_debt == pool_balance`.

- An expense is zero-sum: payer `+amount`, participants `-share_i`,
  `Σ share_i == amount`. Neither side of I1 changes.
- A deposit of `d` raises the depositor's net by `d` and the pool by `d`.
- A withdrawal of `w` lowers the withdrawer's net by `w` and the pool by `w`.
- Before any settlement the pool is 0, so `Σ net == 0`.

I1 is **asserted on-chain after every state change** (abort `EInvariant`,
which should be unreachable). The test-only `check_invariant_for_testing`
recomputes both totals from scratch by iterating over members.

**Consequences**
- `total_credit >= total_debt` always. The pool can never owe more than the
  creditors are owed.
- If every debtor settles in full, `pool == total_credit`, so every creditor
  can withdraw in full. The pool never holds stranded funds: once all nets are
  0, the pool is 0.
- **I2:** No member's net magnitude exceeds `u64::MAX`. Otherwise the call
  aborts with `EOverflow`.
- **I3:** Zero is never stored as negative (canonical `Net`).

## Design decisions

| Topic | Decision |
|---|---|
| Net representation | `Net { negative: bool, magnitude: u64 }`, canonical zero. All updates go through `net_add` / `net_sub`, which check overflow with explicit `u128` comparisons. Group totals are kept in `u128`. |
| Equal-split rounding | `base = amount / n`. The first `amount % n` participants **in the order passed** each pay `base + 1`. This is deterministic, nothing is lost, and the client chooses who absorbs the dust. The final shares are emitted in `ExpenseRecorded`. |
| Equal split smaller than `n` | Rejected (`EAmountTooSmall`) so that nobody gets a zero share. |
| Exact split | Pass `exact_shares`. It needs one non-zero entry per participant, summing exactly to `amount`. |
| Mixed equal + exact | Not supported in one call. Compute the shares client-side and use an exact split. |
| Overpay on deposit | **Rejected** (`EDepositExceedsDebt`). Split the coin in the PTB (`splitCoins`) to pay exactly. This keeps the rule "net ≤ 0 after a deposit" simple. |
| Deposit with no debt | Rejected (`ENoDebt`). Pre-funding a credit is not supported in v1. |
| Withdrawal limit | `amount ≤ credit` (`EWithdrawExceedsCredit`) and `amount ≤ pool` (`EInsufficientPool`). `withdraw_max` takes `min(credit, pool)`. |
| Who can record | Any member can record an expense for any member payer (Splitwise semantics). See open questions. |
| Membership | Admin only (`add_member`). There is no self-join or removal in v1. The creator is admin and the first member. |
| Bounds | `MAX_PARTICIPANTS = 256` per expense (duplicate check is O(n²)). `MAX_MEMBERS = 1000`. |
| Order of updates | Participants are debited first, then the payer is credited. A payer who is also a participant therefore never hits a spurious intermediate overflow. |

## Edge cases

- **Partial settlement:** a debtor can deposit any amount from 1 up to their
  debt, any number of times. A creditor can withdraw whatever is currently
  available and come back later.
- **Sequential expenses:** nets simply accumulate, and can cross zero in either
  direction (a debtor can become a creditor).
- **Expenses after settlement:** fine. I1 holds because deposits and
  withdrawals change the net and the pool by the same amount.
- **Member joins:** a new member starts at net 0. Earlier expenses never
  include them, because shares are fixed when an expense is recorded. They take
  part in later expenses normally.
- **Rounding dust:** with equal splits, dust is assigned to specific
  participants, so `Σ shares == amount` exactly. No dust ever builds up in the
  pool.
- **Payer outside the split:** allowed. The payer is credited the full amount.
- **Withdrawable < credit:** expected while debtors haven't paid yet. The
  `withdrawable(addr)` view shows the current limit.

## Function reference (`sui_group_ledger::group_ledger`)

### State-changing
| Function | Who | Effect |
|---|---|---|
| `create_group<T>(name: String, ctx)` | anyone | Creates and shares `Group<T>`. The sender becomes admin and member. |
| `add_member<T>(g, member: address, ctx)` | admin | Adds a member at net 0. |
| `add_expense<T>(g, payer, amount, participants: vector<address>, exact_shares: vector<u64>, description: String, ctx)` | member | Records an expense. An empty `exact_shares` means an equal split. |
| `deposit<T>(g, payment: Coin<T>, ctx)` | debtor | Pays down debt. The coin value must be ≤ debt. |
| `withdraw<T>(g, amount, ctx): Coin<T>` | creditor | Withdraws ≤ `min(credit, pool)`. |
| `withdraw_max<T>(g, ctx): Coin<T>` | creditor | Withdraws `min(credit, pool)`. |

### Views and helpers
`name`, `admin`, `members`, `member_count`, `is_member`, `net_of -> Net`,
`credit_of`, `debt_of`, `withdrawable`, `pool_balance`, `total_credit`,
`total_debt`, `total_deposited`, `total_withdrawn`, `expense_count`,
`equal_shares(amount, n)`, and the net helpers `net_new`, `net_add`, `net_sub`,
`net_is_negative`, `net_magnitude`.

## Events
| Event | Fields |
|---|---|
| `GroupCreated` | `group_id, admin, name` |
| `MemberAdded` | `group_id, member, added_by` (emitted for the creator too) |
| `ExpenseRecorded` | `group_id, expense_id, recorded_by, payer, amount, participants, shares (final), description` |
| `Deposited` | `group_id, member, amount, debt_after, pool_balance` |
| `Withdrawn` | `group_id, member, amount, credit_after, pool_balance` |

## Abort codes
| Code | Name | Meaning |
|---|---|---|
| 1 | `ENotMember` | Sender (or queried address) is not a member |
| 2 | `ENotAdmin` | Sender is not the admin |
| 3 | `EAlreadyMember` | Member already exists |
| 4 | `EZeroAmount` | Zero expense, share, deposit, or withdrawal |
| 5 | `EPayerNotMember` | Payer is not a member |
| 6 | `EParticipantNotMember` | A participant is not a member |
| 7 | `EBadParticipantCount` | 0 or more than 256 participants |
| 8 | `EDuplicateParticipant` | Duplicate address in a split |
| 9 | `EShareLengthMismatch` | `exact_shares` length ≠ participants length |
| 10 | `EShareSumMismatch` | Exact shares don't sum to the amount |
| 11 | `EAmountTooSmall` | Equal-split amount < participant count |
| 12 | `EOverflow` | A net magnitude would exceed `u64::MAX` |
| 13 | `ENoDebt` | Deposit by a member whose net ≥ 0 |
| 14 | `EDepositExceedsDebt` | Overpayment |
| 15 | `EWithdrawExceedsCredit` | Withdrawal > positive net |
| 16 | `EInsufficientPool` | Withdrawal > pool balance |
| 17 | `EInvariant` | Internal invariant violated (unreachable) |
| 18 | `EGroupFull` | `MAX_MEMBERS` reached |

## Assumptions
- One coin type per group (`Group<T>`). Amounts are in the coin's base units
  (USDC: 6 decimals, so `1_000_000` = $1).
- Members trust each other's expense entries, as in Splitwise. The contract
  enforces arithmetic and membership, not whether a payment really happened.
- The admin is a single address and cannot be transferred in v1.

## Open questions
1. **Expense trust:** should only the payer be allowed to record their own
   expense, or should expenses require participant approval or admin approval?
   As written, any member could record a fake expense and drain the pool.
2. **Self-join:** should there be an invite code or allowlist `join`, or is
   admin-only `add_member` enough?
3. **Member removal and leaving:** should this be allowed only at net 0?
4. **Overpay:** should deposits be capped with change returned instead of
   rejected?
5. **Expense edits or reversals:** should there be a `reverse_expense` that
   records the exact negative of an earlier expense?
6. **Admin transfer and multisig:** should these be supported?

## Build and test

```bash
# Sui CLI (prebuilt): https://github.com/MystenLabs/sui/releases
sui move build
sui move test
```

Tested with `sui 1.84.2` (mainnet release). 43 unit tests cover:
- split math and rounding dust
- the $600 dinner, plus a follow-up expense from a different payer
- partial and full settlement, and expenses between settlements
- members joining partway through
- access control and validation failures
- overflow guards
- withdrawals limited by the pool versus by credit

## License
MIT
