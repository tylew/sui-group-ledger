# sui-group-ledger

A small, auditable Sui Move package for group expenses: think Venmo Groups with
Splitwise-style netting, settled in a single coin type (USDC in practice) and
governed by majority vote.

> Status: v2, unaudited, not deployed to any network.

## Model: expense-first netting (not a prepaid pool)

1. Members record **real-world payments** as expenses with splits
   ("I paid $600 for dinner, split between the three of us").
2. The contract keeps a **signed running net** per member:
   - `net > 0`: the group owes them.
   - `net < 0`: they owe the group.
3. Settlement is **asynchronous** and goes through the shared `Group` object.
   - **Deposit:** any member deposits any amount of `Coin<T>`. Their net rises
     by that amount. Paying past zero is allowed, and the excess becomes credit
     (a prepayment toward future expenses).
   - **Withdraw:** a member with credit opens a **withdrawal request**. It pays
     out only after **majority approval**. At execution, the amount is checked
     again against their current credit and the pool balance.
4. **Corrections:** the person who recorded an expense, or its payer, can
   **edit** it. Any member can propose **invalidating** it, which takes effect
   by majority vote. Both use an exact reversal of the recorded effect.
5. **Membership:** there is no admin. The creator is the **organizer**, a
   role with no financial powers. Any member can mint a single-use **Invite**.
   Members can **leave** only when their net is exactly 0.

### Example ($600 dinner, then a $90 taxi)

| Step | Alice | Bob | Carol | Pool |
|---|---|---|---|---|
| Alice pays $600 dinner, split 3 ways | +400 | -200 | -200 | 0 |
| Bob pays $90 taxi, split 3 ways | +370 | -140 | -230 | 0 |
| Bob deposits 140 | +370 | 0 | -230 | 140 |
| Alice requests 140; Bob approves (2/3); Alice executes | +230 | 0 | -230 | 0 |
| Carol deposits 230; Alice requests 230; Carol approves; Alice executes | 0 | 0 | 0 | 0 |

## Invariants

Let `total_credit = Σ max(net_i, 0)` and `total_debt = Σ max(-net_i, 0)`.

**I1 (the main one):** `Σ net_i == pool_balance`, or equivalently
`total_credit - total_debt == pool_balance`.

- An expense is zero-sum: payer `+amount`, participants `-share_i`, and
  `Σ share_i == amount`.
- An **edit** applies the exact reverse of the stored effect, then a new
  zero-sum effect. An **invalidation** applies only the exact reverse. Neither
  changes I1.
- A deposit of `d` raises the depositor's net and the pool by `d`.
- A withdrawal of `w` lowers the withdrawer's net and the pool by `w`.
- Joining (at net 0) and leaving (only at net 0) don't change I1.

I1 is **asserted on-chain after every state change** (abort `EInvariant`,
which should be unreachable). The test-only `check_invariant_for_testing`
recomputes both totals from scratch.

**Consequences**
- `total_credit >= total_debt` always.
- If every debtor settles, `pool == total_credit`, so every creditor can be
  paid in full.
- When all nets are 0, the pool is 0. Nothing gets stranded.

**Other invariants**
- **I2:** No member's net magnitude exceeds `u64::MAX`. Otherwise the call
  aborts with `EOverflow`.
- **I3:** Zero is never stored as negative (canonical `Net`).
- **I4:** Each stored `Expense` holds exactly the payer, amount, participants
  and final shares that are currently applied. Invalidated expenses hold their
  last applied effect, flagged `invalidated`, and are never applied again.

## Governance rules

| Rule | Implementation |
|---|---|
| Majority | Strict: `approvals * 2 > member_count`. It is evaluated **at execution time** against the **current** member count. The proposer's approval is added automatically. One vote per member (`EAlreadyApproved`). Only members can vote. |
| Invalidation | Any member calls `propose_invalidation(expense_id)`. Once a majority approves, **anyone** can call `execute_invalidation`, which exactly reverses the stored effect and marks the expense `invalidated`. It can be invalidated only once. Only one invalidation vote can be open per expense. |
| Edit | The expense's `recorded_by` or `payer` calls `edit_expense`. The old effect is exactly reversed, then the new payer, amount and split are applied, with the same validation as `add_expense`. Other members use the invalidation vote. Edits are blocked while an invalidation vote is open (`EInvalidationPending`), so voters always vote on what they saw. |
| Withdrawal | `request_withdrawal(amount)` requires `amount ≤ credit`. After majority approval, the **requester** calls `execute_withdrawal`, which checks the amount again against current credit (`EWithdrawExceedsCredit`) and the pool (`EInsufficientPool`), then returns `Coin<T>`. The requester can cancel. |
| Cancel | The proposer can cancel any of their open proposals. Cancelling an invalidation clears the pending flag, so edits work again. |
| Invites | Any member calls `create_invite(expires_epoch: Option<u64>)`, which returns an owned, transferable `Invite` bound to the group's ID. The holder calls `join(invite)`. The invite is destroyed, so it works once. Expiry is optional and inclusive of the given epoch. |
| Initial members | `create_group(name, initial_members)` adds them at net 0. They must not include the creator. |
| Leaving | `leave()` requires a net of exactly 0 and at least one other member. The leaver's open proposals are closed and their votes are removed from everyone else's proposals. |
| Organizer | The creator is the organizer and has **no financial powers**. `transfer_organizer(to)` hands the role to another member. If the organizer leaves, the role passes automatically to the **earliest-joined remaining member**. |

## Design decisions

| Topic | Decision |
|---|---|
| Net representation | `Net { negative: bool, magnitude: u64 }` with a canonical zero. All updates go through `net_add` / `net_sub`, which check overflow with explicit `u128` comparisons. Group totals are `u128`. |
| Equal-split rounding | `base = amount / n`. The first `amount % n` participants **in the order passed** each pay `base + 1`. This is deterministic, nothing is lost, and the final shares are stored and emitted. |
| Equal split smaller than `n` | Rejected (`EAmountTooSmall`) so that nobody gets a zero share. |
| Exact split | One non-zero share per participant, summing exactly to the amount. |
| Overpay | **Allowed.** It is a prepayment, so net becomes positive. Withdrawing it back needs a majority vote like any other withdrawal. |
| Reversal and departed members | Editing or invalidating an expense aborts with `EPartyLeft` if its original payer or any participant has since left. Otherwise the reversal would change a non-member's balance. |
| Order of updates | Decreases are applied before increases. This avoids false intermediate overflows when one member is both payer and participant. |
| Bounds | 256 participants per expense, 256 members, 64 open proposals. These bound the loops in `leave` and in split validation. |
| Who executes | Invalidations: anyone, because the result is deterministic once approved. Withdrawals: only the requester, because the function returns the `Coin<T>` to the caller. |
| Last member | Cannot leave (`ELastMember`), so a group never has zero members. |

## Edge cases

- **Partial settlement:** deposit any positive amount, any number of times.
- **Prepay:** a deposit past zero becomes credit. Later expenses draw it down,
  or the member can request it back.
- **Sequential expenses:** nets accumulate and can cross zero in either
  direction.
- **Changes after approval:** a withdrawal approved earlier still fails if the
  requester's credit or the pool has since dropped below the amount. Example:
  an expense is edited after the vote.
- **Member joins:** a new member starts at 0 and isn't part of earlier
  expenses. The majority threshold grows, so pending proposals may need more
  votes.
- **Member leaves:** the threshold shrinks, and the leaver's votes are
  removed. Their own proposals are closed.
- **Rounding dust:** `Σ shares == amount` exactly, so the pool never
  accumulates dust.

## Function reference (`sui_group_ledger::group_ledger`)

### Membership
| Function | Who | Effect |
|---|---|---|
| `create_group<T>(name, initial_members, ctx)` | anyone | Shares `Group<T>`. The sender becomes organizer and first member. |
| `create_invite<T>(g, expires_epoch: Option<u64>, ctx): Invite` | member | Mints a single-use invite. |
| `join<T>(g, invite, ctx)` | invite holder | Joins at net 0 and consumes the invite. |
| `leave<T>(g, ctx)` | member with net 0 | Leaves, cleaning up proposals and votes. |
| `transfer_organizer<T>(g, to, ctx)` | organizer | Hands off the organizer role. |

### Expenses
| Function | Who | Effect |
|---|---|---|
| `add_expense<T>(g, payer, amount, participants, exact_shares, description, ctx): u64` | member | Records an expense and returns its ID. An empty `exact_shares` means an equal split. |
| `edit_expense<T>(g, id, payer, amount, participants, exact_shares, description, ctx)` | recorder or payer | Exact reversal, then re-apply. |

### Votes and settlement
| Function | Who | Effect |
|---|---|---|
| `propose_invalidation<T>(g, expense_id, ctx): u64` | member | Opens an invalidation vote. |
| `request_withdrawal<T>(g, amount, ctx): u64` | member with credit | Opens a withdrawal request. |
| `approve<T>(g, proposal_id, ctx)` | member | Casts one vote. |
| `cancel_proposal<T>(g, proposal_id, ctx)` | proposer | Closes the proposal. |
| `execute_invalidation<T>(g, proposal_id)` | anyone | Requires a majority, then reverses the expense. |
| `execute_withdrawal<T>(g, proposal_id, ctx): Coin<T>` | requester | Requires a majority and passing re-checks, then pays out. |
| `deposit<T>(g, Coin<T>, ctx)` | member | Raises net; overpaying gives credit. |

### Views and helpers
- **Group:** `name`, `organizer`, `members`, `member_count`, `is_member`.
- **Balances:** `net_of -> Net`, `credit_of`, `debt_of`, `withdrawable`,
  `pool_balance`, `total_credit`, `total_debt`, `total_deposited`,
  `total_withdrawn`.
- **Expenses:** `expense_count`, `expense_info`, `expense_split`,
  `equal_shares`.
- **Proposals:** `open_proposals`, `proposal_info`, `has_majority`.
- **Invites:** `invite_group_id`.
- **Net helpers:** `net_new`, `net_add`, `net_sub`, `net_is_negative`,
  `net_magnitude`.

## Events
| Event | Fields |
|---|---|
| `GroupCreated` | `group_id, organizer, name` |
| `MemberJoined` | `group_id, member, invited_by` (initial members: the creator) |
| `MemberLeft` | `group_id, member` |
| `InviteCreated` | `group_id, invite_id, created_by` |
| `OrganizerChanged` | `group_id, from, to` |
| `ExpenseRecorded` | `group_id, expense_id, recorded_by, payer, amount, participants, shares, description` |
| `ExpenseEdited` | `group_id, expense_id, edited_by, old_payer, old_amount, payer, amount, participants, shares, description` |
| `ExpenseInvalidated` | `group_id, expense_id, proposal_id` |
| `ProposalCreated` | `group_id, proposal_id, kind (0 = invalidate, 1 = withdraw), proposer, expense_id, amount` |
| `ProposalApproved` | `group_id, proposal_id, voter, approvals, member_count` |
| `ProposalClosed` | `group_id, proposal_id, executed` (false = cancelled, or closed when the proposer left) |
| `Deposited` | `group_id, member, amount, net_after, pool_balance` |
| `Withdrawn` | `group_id, member, proposal_id, amount, net_after, pool_balance` |

## Abort codes
| Code | Name | Meaning |
|---|---|---|
| 1 | `ENotMember` | Sender or target is not a member |
| 2 | `ENotOrganizer` | Sender is not the organizer |
| 3 | `EAlreadyMember` | Already a member |
| 4 | `EZeroAmount` | Zero amount or share |
| 5 | `EPayerNotMember` | Payer is not a member |
| 6 | `EParticipantNotMember` | A participant is not a member |
| 7 | `EBadParticipantCount` | 0 or more than 256 participants |
| 8 | `EDuplicateParticipant` | Duplicate address in a split |
| 9 | `EShareLengthMismatch` | `exact_shares` length ≠ participants length |
| 10 | `EShareSumMismatch` | Shares don't sum to the amount |
| 11 | `EAmountTooSmall` | Equal-split amount < participant count |
| 12 | `EOverflow` | A net magnitude would exceed `u64::MAX` |
| 13 | `EWithdrawExceedsCredit` | Withdrawal amount > current credit |
| 14 | `EInsufficientPool` | Withdrawal amount > pool balance |
| 15 | `EInvariant` | Internal invariant violated (unreachable) |
| 16 | `EGroupFull` | 256 members reached |
| 17 | `ENoSuchExpense` | Unknown expense ID |
| 18 | `ENotExpenseOwner` | Edit attempted by someone who is neither recorder nor payer |
| 19 | `EExpenseInvalidated` | Expense already invalidated |
| 20 | `EInvalidationPending` | An invalidation vote is already open |
| 21 | `EPartyLeft` | An expense party has left, so reversal is impossible |
| 22 | `ENoSuchProposal` | Unknown or closed proposal |
| 23 | `EAlreadyApproved` | Duplicate vote |
| 24 | `ENoMajority` | Not enough approvals |
| 25 | `EWrongProposalKind` | Wrong execute function for this proposal |
| 26 | `ENotProposer` | Only the proposer can cancel or execute this |
| 27 | `ETooManyProposals` | 64 open proposals reached |
| 28 | `EWrongGroup` | Invite belongs to another group |
| 29 | `EInviteExpired` | Invite is past its expiry epoch |
| 30 | `ENonZeroNet` | Cannot leave unless net is exactly 0 |
| 31 | `ELastMember` | The last member cannot leave |

## Assumptions
- One coin type per group (`Group<T>`). Amounts are in base units (USDC: 6
  decimals, so `1_000_000` = $1).
- Recording an expense needs no vote; members trust each other, as in
  Splitwise. The majority vote is the remedy for a bad expense, and it also
  gates every payout. A fake expense can therefore inflate someone's credit,
  but cannot move money without a majority.
- An address that leaves and later rejoins through an invite starts fresh at
  net 0. Its old expenses count as having their parties present again, so they
  become editable and invalidatable.

## Open questions
1. **Voting window:** should votes expire after a number of epochs? Today a
   proposal stays open until it is executed or cancelled.
2. **Disapproval votes:** should there be "no" votes, or a way to revoke an
   approval? Today a member can only approve.
3. **Withdrawal approvals:** should small withdrawals, or withdrawals of
   prepaid credit, skip the vote?
4. **Rejoining:** should an address that leaves and rejoins start in a new
   "generation", so its old expenses stay locked?
5. **Recording expenses:** should new expenses also need majority approval
   before they count, rather than only being reversible afterwards?

## Build and test

```bash
# Sui CLI (prebuilt): https://github.com/MystenLabs/sui/releases
sui move build
sui move test
```

Tested with `sui 1.84.2`. 73 unit tests cover:
- split math and rounding dust
- the $600 dinner, plus a follow-up taxi from a different payer
- prepaying (overpaying), then withdrawing it back
- the withdrawal request flow: approval, missing majority, and the
  execution-time checks on credit and pool
- invalidation with and without a majority, once only, and with a vote
  already open
- edits by the recorder, by the payer, and by an unauthorized member
- invites: joining, single use, expiry, and the wrong group
- leaving at zero versus non-zero, plus vote and proposal cleanup
- organizer handoff
- access control and overflow guards

## License
MIT
