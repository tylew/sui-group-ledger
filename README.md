# sui-group-ledger

A small, auditable Sui Move package for group expenses: think Venmo Groups with
Splitwise-style netting, settled in a single coin type (USDC in practice) and
governed by majority vote.

> Status: v4, unaudited, not deployed to any network.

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
4. **Corrections:** no one has unilateral power over a recorded expense, not
   even its payer or recorder. Any member can propose an **edit** (a new
   payer, amount and split) or an **invalidation**. Either takes effect only
   by majority vote. Both use an exact reversal of the recorded effect.
5. **Membership:** there is no admin. The creator is the **organizer**, a
   role with no financial powers. Any member can mint a single-use **Invite**.
   Members can **leave** only when their net is exactly 0. Expenses from a
   member's earlier membership stay **locked** after they leave, even if they
   rejoin.
6. **Votes:** members vote **yes** or **no**, and can change or retract their
   vote. Proposals **expire 30 epochs** after creation.
7. **Archive:** a fully settled group (every net 0, pool empty) can be
   **archived** by majority vote. After that it is frozen: views still work,
   but every state-changing function aborts with `EArchived`.

New expenses need **no pre-approval**. They count immediately, can be
invalidated by majority, and money only leaves the pool through
majority-approved withdrawals.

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
- Joining (at net 0), leaving (only at net 0) and archiving (only when
  everything is 0) don't change I1.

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
- **I5:** An expense's effect can be reversed (by edit or invalidation) only if
  every party is still in the **same membership** as when the effect was
  applied. See "Rejoin lock".
- **I6:** An archived group never changes again.

## Governance rules

| Rule | Implementation |
|---|---|
| Passing | A proposal passes when `yes * 2 > member_count`, using the **current** member count at execution time. The proposer automatically votes yes. |
| Rejecting | A proposal is rejected when `no * 2 >= member_count` (so in an even-sized group a tie is a rejection). Once rejected, **anyone** can call `reject_proposal` to close it. |
| Voting | `vote(id, approve)` casts or changes a vote: one vote per member, either yes or no. Casting the same vote twice aborts with `EAlreadyApproved`. `retract_vote(id)` removes the sender's vote (`ENoVote` if they had none). Only members can vote. |
| Expiry | `expires_epoch = creation epoch + PROPOSAL_TTL_EPOCHS` (30), fixed at creation. Once `epoch >= expires_epoch`, the proposal can't be voted on or executed (`EProposalExpired`). **Anyone** can call `close_expired` to free its slot. Until then it simply counts as dead. |
| Cancel | The proposer can cancel their own open proposal. |
| Invalidation | Any member calls `propose_invalidation(expense_id)`. Once it passes, **anyone** can call `execute_invalidation`, which exactly reverses the stored effect. An expense can be invalidated only once, and an invalidated expense can't be edited. |
| Edit | Any member calls `propose_edit(expense_id, payer, amount, participants, exact_shares, description)`. The new split is **validated at proposal time** with the same rules as `add_expense`, the original parties must still be in the same membership, and the result is stored in the proposal. Voting, expiry and rejection work as for every proposal. Once it passes, **anyone** can call `execute_edit`. It checks again that the group is not archived and that every old **and** new party is still in the same membership (`EPartyLeft`), then reverses the old effect exactly and applies the stored new one. |
| One change at a time | Each expense allows only one open edit **or** invalidation proposal (`EChangePending`). Closing it (executed, cancelled, rejected, expired, proposer left, or archive) unblocks the expense. |
| Withdrawal | **Always** needs a majority; there are no exceptions. `request_withdrawal(amount)` requires `amount ≤ credit`. After it passes, the **requester** calls `execute_withdrawal`, which checks credit and pool again before paying out. |
| Archive | Any member calls `propose_archive()`. Once it passes, **anyone** can call `execute_archive`. At execution it checks that the pool is 0 (`EPoolNotEmpty`) and every net is 0 (`ENonZeroNets`). It then closes all other open proposals, sets `archived = true` and emits `GroupArchived`. The object is **flagged, not deleted**, so history and views stay readable. |
| Frozen group | Once archived, every state-changing function aborts with `EArchived`: expenses, edits, deposits, proposals, votes, execution, invites, `join` (even with an older invite), `leave`, and organizer handoff. |
| Invites | Any member calls `create_invite(expires_epoch: Option<u64>)` and gets back a single-use, transferable `Invite` tied to the group's ID. `join(invite)` uses it up. |
| Leaving | `leave()` requires a net of exactly 0 and at least one other member. The leaver's open proposals are closed, and their yes **and** no votes are removed from everyone else's proposals. |
| Rejoin lock | Each membership gets a sequence number from `join_seq`. Every expense records `member_seq`, the value of `join_seq` when its current effect was applied. A reversal requires every party to be a member with `joined_seq < member_seq`, so anyone who left (and maybe rejoined) since then makes the expense **permanently locked** (`EPartyLeft`). An executed edit refreshes `member_seq`. The edit proposal also snapshots `join_seq`, so a new party who leaves or rejoins before execution makes the edit fail. |
| Organizer | The creator, with no financial powers. `transfer_organizer(to)` hands the role off. If the organizer leaves, the role passes to the earliest-joined remaining member. |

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
| Last member | Cannot leave (`ELastMember`), so a group never has zero members. To wind a group down, archive it. |
| Archive check order | The pool is checked first (`EPoolNotEmpty`), then the nets (`ENonZeroNets`). By I1, a non-empty pool means someone still has credit. |
| Retired vote API | v2's `approve(id)` is replaced by `vote(id, true)`. Abort code 23 is kept, now meaning "same vote cast twice". |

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
- **Member leaves:** the threshold shrinks, the leaver's yes and no votes are
  removed, and their own proposals are closed. A proposal could therefore
  pass or become rejectable without any new votes.
- **Leave then rejoin:** the member starts fresh at 0. Expenses that involved
  their earlier membership stay locked forever.
- **Approved but expired:** an approved proposal can't be executed once it
  expires; it has to be proposed again.
- **Archive after approval:** if a new expense or deposit lands after the
  archive vote passes, execution fails until the group is settled again.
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
| `propose_edit<T>(g, expense_id, payer, amount, participants, exact_shares, description, ctx): u64` | member | Validates the new split and opens an edit vote. |

### Votes and settlement
| Function | Who | Effect |
|---|---|---|
| `propose_invalidation<T>(g, expense_id, ctx): u64` | member | Opens an invalidation vote. |
| `request_withdrawal<T>(g, amount, ctx): u64` | member with credit | Opens a withdrawal request. |
| `propose_archive<T>(g, ctx): u64` | member | Opens an archive vote. |
| `execute_edit<T>(g, proposal_id, ctx)` | anyone | Requires a pass, not expired, and all parties present; reverses and re-applies. |
| `vote<T>(g, proposal_id, approve: bool, ctx)` | member | Casts or changes a yes or no vote. |
| `retract_vote<T>(g, proposal_id, ctx)` | voter | Removes their vote. |
| `cancel_proposal<T>(g, proposal_id, ctx)` | proposer | Closes the proposal. |
| `reject_proposal<T>(g, proposal_id)` | anyone | Closes it once `no * 2 >= member_count`. |
| `close_expired<T>(g, proposal_id, ctx)` | anyone | Closes it once expired. |
| `execute_invalidation<T>(g, proposal_id, ctx)` | anyone | Requires a pass, not expired; reverses the expense. |
| `execute_withdrawal<T>(g, proposal_id, ctx): Coin<T>` | requester | Requires a pass, not expired, and passing re-checks; pays out. |
| `execute_archive<T>(g, proposal_id, ctx)` | anyone | Requires a pass, not expired, and everything at 0; freezes the group. |
| `deposit<T>(g, Coin<T>, ctx)` | member | Raises net; overpaying gives credit. |

### Views and helpers
- **Group:** `name`, `organizer`, `members`, `member_count`, `is_member`,
  `is_archived`.
- **Balances:** `net_of -> Net`, `credit_of`, `debt_of`, `withdrawable`,
  `pool_balance`, `total_credit`, `total_debt`, `total_deposited`,
  `total_withdrawn`.
- **Expenses:** `expense_count`, `expense_info`, `expense_split`,
  `equal_shares`.
- **Proposals:** `open_proposals`, `proposal_edit` (the stored new payer,
  amount, participants, shares and description), `proposal_info` (returns kind, proposer,
  expense_id, amount, yes, no, expires_epoch), `has_majority`, `is_rejected`,
  `is_expired`, `proposal_ttl_epochs`.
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
| `ExpenseEdited` | `group_id, expense_id, proposal_id, proposed_by, old_payer, old_amount, payer, amount, participants, shares, description` |
| `ExpenseInvalidated` | `group_id, expense_id, proposal_id` |
| `ProposalCreated` | `group_id, proposal_id, kind (0 = invalidate, 1 = withdraw, 2 = archive, 3 = edit), proposer, expense_id, amount, expires_epoch` |
| `VoteCast` | `group_id, proposal_id, voter, vote (0 = retracted, 1 = yes, 2 = no), yes, no, member_count` |
| `ProposalClosed` | `group_id, proposal_id, status` (0 = cancelled, 1 = executed, 2 = rejected, 3 = expired, 4 = proposer left, 5 = closed by archive) |
| `GroupArchived` | `group_id, proposal_id` |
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
| 18 | `ENotExpenseOwner` | Retired in v4 (direct edits were removed); the number stays reserved |
| 19 | `EExpenseInvalidated` | Expense already invalidated |
| 20 | `EChangePending` | An edit or invalidation proposal is already open for this expense (renamed from `EInvalidationPending`) |
| 21 | `EPartyLeft` | An expense party has left since the effect was applied (even if they rejoined), so the expense is locked |
| 22 | `ENoSuchProposal` | Unknown or closed proposal |
| 23 | `EAlreadyApproved` | Same vote cast twice |
| 24 | `ENoMajority` | Not enough yes votes |
| 25 | `EWrongProposalKind` | Wrong execute function for this proposal |
| 26 | `ENotProposer` | Only the proposer can cancel or execute this |
| 27 | `ETooManyProposals` | 64 open proposals reached |
| 28 | `EWrongGroup` | Invite belongs to another group |
| 29 | `EInviteExpired` | Invite is past its expiry epoch |
| 30 | `ENonZeroNet` | Cannot leave unless net is exactly 0 |
| 31 | `ELastMember` | The last member cannot leave |
| 32 | `EArchived` | The group is archived (frozen) |
| 33 | `EProposalExpired` | Proposal has expired |
| 34 | `ENotExpired` | `close_expired` was called on a live proposal |
| 35 | `ENotRejected` | Not enough no votes to reject |
| 36 | `ENoVote` | Retract called by someone with no vote |
| 37 | `EPoolNotEmpty` | Archive attempted with funds still in the pool |
| 38 | `ENonZeroNets` | Archive attempted while someone's net is not 0 |

## Assumptions
- One coin type per group (`Group<T>`). Amounts are in base units (USDC: 6
  decimals, so `1_000_000` = $1).
- Recording an expense needs no vote; members trust each other, as in
  Splitwise. After that, nobody, including the payer and the recorder, can
  change or reverse it alone: edits and invalidations both need a majority.
  The majority vote is the remedy for a bad expense, and it also gates every
  payout. A fake expense can therefore inflate someone's credit,
  but cannot move money without a majority.
- Epochs on Sui mainnet are about 24 hours, so 30 epochs is about a month.

## Open questions
1. **Expiry length:** is 30 epochs (about a month on mainnet) right for
   withdrawals, which may be time-sensitive? The value is one constant.
2. **Leftover funds after a lock:** if a locked expense was wrong, the only
   fix is a new correcting expense. Is that acceptable?

## Future expansion / monetization
Nothing here is implemented; these are documented options only.
- **Protocol yield vault (not planned):** idle group USDC could be lent to a
  Sui lender such as Suilend, with the protocol keeping the yield while
  members' balances stay exact. The full design, risks, sources and legal
  questions are in [docs/yield-vault-expansion.md](docs/yield-vault-expansion.md).
  It is not planned for deployment: at about $26k a year per $1M of idle
  funds, revenue would not cover audit and risk costs at realistic scale.
- **Simpler alternative:** a small flat fee on deposits or withdrawals. It
  needs no third-party integration, carries no lending risk, and is easy to
  disclose and audit.

## Build and test

```bash
# Sui CLI (prebuilt): https://github.com/MystenLabs/sui/releases
sui move build
sui move test
```

Tested with `sui 1.84.2`. 115 unit tests cover:
- split math and rounding dust
- the $600 dinner, plus a follow-up taxi from a different payer
- prepaying (overpaying), then withdrawing it back
- the withdrawal request flow: approval, missing majority, and the
  execution-time checks on credit and pool
- invalidation with and without a majority, once only, and with a vote
  already open
- edits by majority vote: execution, no majority, rejection, a non-member
  proposer, an invalid split rejected at proposal time, a party leaving or
  rejoining before execution, expiry, and conflicts with an open edit or
  invalidation
- invites: joining, single use, expiry, and the wrong group
- leaving at zero versus non-zero, plus vote and proposal cleanup
- organizer handoff
- yes and no votes: changing, retracting, rejecting, and ties
- proposal expiry: just before expiry, execution, voting and cleanup
- the rejoin lock, and edits refreshing the membership snapshot
- archiving: success; failure with a non-zero net, a non-zero pool, or no
  majority; the execution-time re-check; and every state change being
  refused afterwards
- access control and overflow guards

## License
MIT
