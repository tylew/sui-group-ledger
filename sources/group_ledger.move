/// Group expense ledger v2: expense-first netting (Splitwise-style) with
/// asynchronous on-chain settlement in one coin type `T` (USDC in practice),
/// governed by majority vote. There is no admin, only an `organizer` with
/// no financial powers.
///
/// Model
/// - Members record real-world payments as expenses with splits.
/// - Each member has a signed running net: positive = the group owes them,
///   negative = they owe the group.
/// - Anyone deposits `Coin<T>` to raise their net. Overpaying is allowed and
///   becomes credit (a prepayment).
/// - Withdrawals are requests that need majority approval. At execution the
///   amount is re-checked against current credit and the pool balance.
/// - Expenses can be edited by their recorder or payer (exact reversal +
///   re-apply), or invalidated by majority vote (exact reversal).
/// - Members join with single-use `Invite` objects that any member can mint,
///   and can leave only at net exactly 0.
///
/// Core invariant (asserted after every state change):
///     sum(net_i) == pool_balance
/// i.e. total_credit - total_debt == pool_balance. Expenses, edits and
/// invalidations are zero-sum; a deposit of d raises sum(net) and the pool by
/// d; a withdrawal of w lowers both by w.
module sui_group_ledger::group_ledger;

use std::string::String;
use sui::balance::{Self, Balance};
use sui::coin::{Self, Coin};
use sui::event;
use sui::table::{Self, Table};

// === Abort codes ===

const ENotMember: u64 = 1;
const ENotOrganizer: u64 = 2;
const EAlreadyMember: u64 = 3;
const EZeroAmount: u64 = 4;
const EPayerNotMember: u64 = 5;
const EParticipantNotMember: u64 = 6;
const EBadParticipantCount: u64 = 7;
const EDuplicateParticipant: u64 = 8;
const EShareLengthMismatch: u64 = 9;
const EShareSumMismatch: u64 = 10;
const EAmountTooSmall: u64 = 11;
const EOverflow: u64 = 12;
const EWithdrawExceedsCredit: u64 = 13;
const EInsufficientPool: u64 = 14;
const EInvariant: u64 = 15;
const EGroupFull: u64 = 16;
const ENoSuchExpense: u64 = 17;
const ENotExpenseOwner: u64 = 18;
const EExpenseInvalidated: u64 = 19;
const EInvalidationPending: u64 = 20;
const EPartyLeft: u64 = 21;
const ENoSuchProposal: u64 = 22;
const EAlreadyApproved: u64 = 23;
const ENoMajority: u64 = 24;
const EWrongProposalKind: u64 = 25;
const ENotProposer: u64 = 26;
const ETooManyProposals: u64 = 27;
const EWrongGroup: u64 = 28;
const EInviteExpired: u64 = 29;
const ENonZeroNet: u64 = 30;
const ELastMember: u64 = 31;

const MAX_U64: u128 = 18_446_744_073_709_551_615;
/// Max participants per expense (the duplicate check is O(n^2)).
const MAX_PARTICIPANTS: u64 = 256;
/// Max members per group. Bounds `leave` and the vote loops.
const MAX_MEMBERS: u64 = 256;
/// Max simultaneously open proposals. Bounds the cleanup loop in `leave`.
const MAX_OPEN_PROPOSALS: u64 = 64;

const KIND_INVALIDATE: u8 = 0;
const KIND_WITHDRAW: u8 = 1;

// === Objects ===

/// Signed net as sign + magnitude. Canonical: zero is never negative.
public struct Net has copy, drop, store {
    negative: bool,
    magnitude: u64,
}

/// The exact recorded effect of an expense, kept so that a reversal is exact.
public struct Expense has drop, store {
    recorded_by: address,
    payer: address,
    amount: u64,
    participants: vector<address>,
    shares: vector<u64>,
    description: String,
    invalidated: bool,
    /// True while an invalidation proposal is open (edits are blocked).
    invalidation_pending: bool,
}

/// A majority-vote proposal: invalidate an expense, or a withdrawal request.
public struct Proposal has drop, store {
    kind: u8,
    proposer: address,
    /// KIND_INVALIDATE only.
    expense_id: u64,
    /// KIND_WITHDRAW only.
    amount: u64,
    /// Members who approved (the proposer is included automatically).
    approvals: vector<address>,
}

/// Shared group ledger, generic over the settlement coin type.
public struct Group<phantom T> has key {
    id: UID,
    name: String,
    organizer: address,
    members: vector<address>,
    nets: Table<address, Net>,
    pool: Balance<T>,
    total_credit: u128,
    total_debt: u128,
    expenses: Table<u64, Expense>,
    expense_count: u64,
    proposals: Table<u64, Proposal>,
    open_proposals: vector<u64>,
    proposal_count: u64,
    total_deposited: u128,
    total_withdrawn: u128,
}

/// Single-use, transferable invite bound to one group.
public struct Invite has key, store {
    id: UID,
    group_id: ID,
    created_by: address,
    /// Optional last epoch (inclusive) in which the invite can be used.
    expires_epoch: Option<u64>,
}

// === Events ===

public struct GroupCreated has copy, drop { group_id: ID, organizer: address, name: String }
public struct MemberJoined has copy, drop { group_id: ID, member: address, invited_by: address }
public struct MemberLeft has copy, drop { group_id: ID, member: address }
public struct InviteCreated has copy, drop { group_id: ID, invite_id: ID, created_by: address }
public struct OrganizerChanged has copy, drop { group_id: ID, from: address, to: address }
public struct ExpenseRecorded has copy, drop {
    group_id: ID,
    expense_id: u64,
    recorded_by: address,
    payer: address,
    amount: u64,
    participants: vector<address>,
    shares: vector<u64>,
    description: String,
}
public struct ExpenseEdited has copy, drop {
    group_id: ID,
    expense_id: u64,
    edited_by: address,
    old_payer: address,
    old_amount: u64,
    payer: address,
    amount: u64,
    participants: vector<address>,
    shares: vector<u64>,
    description: String,
}
public struct ExpenseInvalidated has copy, drop { group_id: ID, expense_id: u64, proposal_id: u64 }
public struct ProposalCreated has copy, drop {
    group_id: ID,
    proposal_id: u64,
    kind: u8,
    proposer: address,
    expense_id: u64,
    amount: u64,
}
public struct ProposalApproved has copy, drop {
    group_id: ID,
    proposal_id: u64,
    voter: address,
    approvals: u64,
    member_count: u64,
}
public struct ProposalClosed has copy, drop { group_id: ID, proposal_id: u64, executed: bool }
public struct Deposited has copy, drop {
    group_id: ID,
    member: address,
    amount: u64,
    net_after: Net,
    pool_balance: u64,
}
public struct Withdrawn has copy, drop {
    group_id: ID,
    member: address,
    proposal_id: u64,
    amount: u64,
    net_after: Net,
    pool_balance: u64,
}

// === Group lifecycle ===

/// Create and share a group. The sender is the organizer and first member;
/// `initial_members` (which must not include the sender) join at net 0.
public fun create_group<T>(name: String, initial_members: vector<address>, ctx: &mut TxContext) {
    let organizer = ctx.sender();
    let mut group = Group<T> {
        id: object::new(ctx),
        name,
        organizer,
        members: vector[],
        nets: table::new(ctx),
        pool: balance::zero(),
        total_credit: 0,
        total_debt: 0,
        expenses: table::new(ctx),
        expense_count: 0,
        proposals: table::new(ctx),
        open_proposals: vector[],
        proposal_count: 0,
        total_deposited: 0,
        total_withdrawn: 0,
    };
    event::emit(GroupCreated { group_id: object::id(&group), organizer, name });
    insert_member(&mut group, organizer, organizer);
    initial_members.do!(|m| insert_member(&mut group, m, organizer));
    transfer::share_object(group);
}

/// Any member mints a single-use invite. Transfer it to the invitee in the PTB.
public fun create_invite<T>(group: &Group<T>, expires_epoch: Option<u64>, ctx: &mut TxContext): Invite {
    assert_member(group, ctx.sender());
    let invite = Invite { id: object::new(ctx), group_id: object::id(group), created_by: ctx.sender(), expires_epoch };
    event::emit(InviteCreated { group_id: object::id(group), invite_id: object::id(&invite), created_by: ctx.sender() });
    invite
}

/// Invite holder joins at net 0. The invite is consumed (single use).
public fun join<T>(group: &mut Group<T>, invite: Invite, ctx: &TxContext) {
    let Invite { id, group_id, created_by, expires_epoch } = invite;
    assert!(group_id == object::id(group), EWrongGroup);
    if (expires_epoch.is_some()) assert!(ctx.epoch() <= *expires_epoch.borrow(), EInviteExpired);
    id.delete();
    insert_member(group, ctx.sender(), created_by);
}

/// Leave the group. Requires net exactly 0 and at least one other member.
/// The leaver's open proposals are closed and their votes are dropped. If the
/// leaver is the organizer, the role passes to the earliest-joined remaining
/// member.
public fun leave<T>(group: &mut Group<T>, ctx: &TxContext) {
    let who = ctx.sender();
    assert_member(group, who);
    assert!(group.nets[who].magnitude == 0, ENonZeroNet);
    assert!(group.members.length() > 1, ELastMember);
    group.nets.remove(who);
    let (_, idx) = group.members.index_of(&who);
    group.members.remove(idx);

    let ids = group.open_proposals;
    ids.do!(|pid| {
        if (group.proposals[pid].proposer == who) {
            close_proposal(group, pid, false);
        } else {
            let approvals = &mut group.proposals[pid].approvals;
            let (found, i) = approvals.index_of(&who);
            if (found) { approvals.remove(i); };
        }
    });

    if (group.organizer == who) {
        let next = group.members[0];
        group.organizer = next;
        event::emit(OrganizerChanged { group_id: object::id(group), from: who, to: next });
    };
    event::emit(MemberLeft { group_id: object::id(group), member: who });
    assert_invariant(group);
}

/// The organizer hands the role to another member.
public fun transfer_organizer<T>(group: &mut Group<T>, to: address, ctx: &TxContext) {
    assert!(ctx.sender() == group.organizer, ENotOrganizer);
    assert_member(group, to);
    group.organizer = to;
    event::emit(OrganizerChanged { group_id: object::id(group), from: ctx.sender(), to });
}

fun insert_member<T>(group: &mut Group<T>, member: address, invited_by: address) {
    assert!(!group.nets.contains(member), EAlreadyMember);
    assert!(group.members.length() < MAX_MEMBERS, EGroupFull);
    group.nets.add(member, Net { negative: false, magnitude: 0 });
    group.members.push_back(member);
    event::emit(MemberJoined { group_id: object::id(group), member, invited_by });
}

// === Expenses ===

/// Record an expense of `amount` paid by `payer`, split across `participants`.
/// An empty `exact_shares` means an equal split: each pays `amount / n`, and
/// the first `amount % n` participants (in the order given) pay +1. Otherwise
/// `exact_shares` holds one non-zero share per participant summing to
/// `amount`. Returns the expense id.
public fun add_expense<T>(
    group: &mut Group<T>,
    payer: address,
    amount: u64,
    participants: vector<address>,
    exact_shares: vector<u64>,
    description: String,
    ctx: &TxContext,
): u64 {
    let sender = ctx.sender();
    assert_member(group, sender);
    let shares = validate_split(group, payer, amount, &participants, exact_shares);
    apply_expense(group, payer, amount, &participants, &shares, false);
    let expense_id = group.expense_count;
    group.expense_count = expense_id + 1;
    group.expenses.add(expense_id, Expense {
        recorded_by: sender,
        payer,
        amount,
        participants,
        shares,
        description,
        invalidated: false,
        invalidation_pending: false,
    });
    assert_invariant(group);
    event::emit(ExpenseRecorded {
        group_id: object::id(group),
        expense_id,
        recorded_by: sender,
        payer,
        amount,
        participants,
        shares,
        description,
    });
    expense_id
}

/// The recorder or payer of an expense edits it: the exact old effect is
/// reversed, then the new one is applied (same validation as add_expense).
/// Blocked if the expense is invalidated, has an open invalidation vote, or
/// any original party has left.
public fun edit_expense<T>(
    group: &mut Group<T>,
    expense_id: u64,
    payer: address,
    amount: u64,
    participants: vector<address>,
    exact_shares: vector<u64>,
    description: String,
    ctx: &TxContext,
) {
    let sender = ctx.sender();
    assert_member(group, sender);
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    assert!(sender == e.recorded_by || sender == e.payer, ENotExpenseOwner);
    assert!(!e.invalidated, EExpenseInvalidated);
    assert!(!e.invalidation_pending, EInvalidationPending);
    let (old_payer, old_amount, old_parts, old_shares) = (e.payer, e.amount, e.participants, e.shares);
    assert_parties_present(group, old_payer, &old_parts);

    let shares = validate_split(group, payer, amount, &participants, exact_shares);
    apply_expense(group, old_payer, old_amount, &old_parts, &old_shares, true);
    apply_expense(group, payer, amount, &participants, &shares, false);

    let e = &mut group.expenses[expense_id];
    e.payer = payer;
    e.amount = amount;
    e.participants = participants;
    e.shares = shares;
    e.description = description;
    assert_invariant(group);
    event::emit(ExpenseEdited {
        group_id: object::id(group),
        expense_id,
        edited_by: sender,
        old_payer,
        old_amount,
        payer,
        amount,
        participants,
        shares,
        description,
    });
}

/// Equal split shares: base = amount / n; the first (amount % n) get +1.
public fun equal_shares(amount: u64, n: u64): vector<u64> {
    assert!(n > 0, EBadParticipantCount);
    assert!(amount >= n, EAmountTooSmall);
    let (base, rem) = (amount / n, amount % n);
    vector::tabulate!(n, |i| if (i < rem) base + 1 else base)
}

fun validate_split<T>(
    group: &Group<T>,
    payer: address,
    amount: u64,
    participants: &vector<address>,
    exact_shares: vector<u64>,
): vector<u64> {
    assert!(group.nets.contains(payer), EPayerNotMember);
    assert!(amount > 0, EZeroAmount);
    let n = participants.length();
    assert!(n > 0 && n <= MAX_PARTICIPANTS, EBadParticipantCount);
    let mut i = 0;
    while (i < n) {
        let p = participants[i];
        assert!(group.nets.contains(p), EParticipantNotMember);
        let mut j = i + 1;
        while (j < n) {
            assert!(participants[j] != p, EDuplicateParticipant);
            j = j + 1;
        };
        i = i + 1;
    };
    if (exact_shares.is_empty()) return equal_shares(amount, n);
    assert!(exact_shares.length() == n, EShareLengthMismatch);
    let mut sum: u128 = 0;
    exact_shares.do_ref!(|s| {
        assert!(*s > 0, EZeroAmount);
        sum = sum + (*s as u128); // n <= 256: cannot overflow u128
    });
    assert!(sum == (amount as u128), EShareSumMismatch);
    exact_shares
}

/// Apply (or exactly reverse) an expense effect. Decreases happen before
/// increases, so a member who is both payer and participant never hits a
/// spurious intermediate overflow.
fun apply_expense<T>(
    group: &mut Group<T>,
    payer: address,
    amount: u64,
    participants: &vector<address>,
    shares: &vector<u64>,
    reverse: bool,
) {
    if (reverse) apply_delta(group, payer, amount, true);
    let mut i = 0;
    while (i < participants.length()) {
        apply_delta(group, participants[i], shares[i], !reverse);
        i = i + 1;
    };
    if (!reverse) apply_delta(group, payer, amount, false);
}

fun assert_parties_present<T>(group: &Group<T>, payer: address, participants: &vector<address>) {
    assert!(group.nets.contains(payer), EPartyLeft);
    participants.do_ref!(|p| assert!(group.nets.contains(*p), EPartyLeft));
}

// === Proposals (majority vote) ===

/// Propose invalidating an expense. The proposer's approval counts.
public fun propose_invalidation<T>(group: &mut Group<T>, expense_id: u64, ctx: &TxContext): u64 {
    assert_member(group, ctx.sender());
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &mut group.expenses[expense_id];
    assert!(!e.invalidated, EExpenseInvalidated);
    assert!(!e.invalidation_pending, EInvalidationPending);
    e.invalidation_pending = true;
    new_proposal(group, KIND_INVALIDATE, expense_id, 0, ctx.sender())
}

/// A member requests to withdraw `amount` (<= current credit). Majority
/// approval is required before execute_withdrawal.
public fun request_withdrawal<T>(group: &mut Group<T>, amount: u64, ctx: &TxContext): u64 {
    assert_member(group, ctx.sender());
    assert!(amount > 0, EZeroAmount);
    assert!(amount <= credit_of(group, ctx.sender()), EWithdrawExceedsCredit);
    new_proposal(group, KIND_WITHDRAW, 0, amount, ctx.sender())
}

/// A member approves an open proposal (one vote per member).
public fun approve<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    let voter = ctx.sender();
    assert_member(group, voter);
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &mut group.proposals[proposal_id];
    assert!(!p.approvals.contains(&voter), EAlreadyApproved);
    p.approvals.push_back(voter);
    let approvals = p.approvals.length();
    event::emit(ProposalApproved {
        group_id: object::id(group),
        proposal_id,
        voter,
        approvals,
        member_count: group.members.length(),
    });
}

/// The proposer cancels their own open proposal.
public fun cancel_proposal<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    assert!(group.proposals[proposal_id].proposer == ctx.sender(), ENotProposer);
    close_proposal(group, proposal_id, false);
}

/// Anyone executes an approved invalidation: the exact recorded effect is
/// reversed and the expense is marked invalidated (once only).
public fun execute_invalidation<T>(group: &mut Group<T>, proposal_id: u64) {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &group.proposals[proposal_id];
    assert!(p.kind == KIND_INVALIDATE, EWrongProposalKind);
    assert!(has_majority(group, proposal_id), ENoMajority);
    let expense_id = p.expense_id;
    let e = &group.expenses[expense_id];
    let (payer, amount, parts, shares) = (e.payer, e.amount, e.participants, e.shares);
    assert_parties_present(group, payer, &parts);
    apply_expense(group, payer, amount, &parts, &shares, true);
    close_proposal(group, proposal_id, true);
    group.expenses[expense_id].invalidated = true;
    assert_invariant(group);
    event::emit(ExpenseInvalidated { group_id: object::id(group), expense_id, proposal_id });
}

/// The requester executes an approved withdrawal. The amount is re-checked
/// against current credit and the pool balance.
public fun execute_withdrawal<T>(group: &mut Group<T>, proposal_id: u64, ctx: &mut TxContext): Coin<T> {
    let who = ctx.sender();
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &group.proposals[proposal_id];
    assert!(p.kind == KIND_WITHDRAW, EWrongProposalKind);
    assert!(p.proposer == who, ENotProposer);
    assert!(has_majority(group, proposal_id), ENoMajority);
    let amount = p.amount;
    assert!(amount <= credit_of(group, who), EWithdrawExceedsCredit);
    assert!(amount <= group.pool.value(), EInsufficientPool);

    apply_delta(group, who, amount, true);
    let out = coin::take(&mut group.pool, amount, ctx);
    group.total_withdrawn = group.total_withdrawn + (amount as u128);
    close_proposal(group, proposal_id, true);
    assert_invariant(group);
    event::emit(Withdrawn {
        group_id: object::id(group),
        member: who,
        proposal_id,
        amount,
        net_after: group.nets[who],
        pool_balance: group.pool.value(),
    });
    out
}

fun new_proposal<T>(group: &mut Group<T>, kind: u8, expense_id: u64, amount: u64, proposer: address): u64 {
    assert!(group.open_proposals.length() < MAX_OPEN_PROPOSALS, ETooManyProposals);
    let proposal_id = group.proposal_count;
    group.proposal_count = proposal_id + 1;
    group.proposals.add(proposal_id, Proposal { kind, proposer, expense_id, amount, approvals: vector[proposer] });
    group.open_proposals.push_back(proposal_id);
    event::emit(ProposalCreated { group_id: object::id(group), proposal_id, kind, proposer, expense_id, amount });
    proposal_id
}

fun close_proposal<T>(group: &mut Group<T>, proposal_id: u64, executed: bool) {
    let p = group.proposals.remove(proposal_id);
    let (_, i) = group.open_proposals.index_of(&proposal_id);
    group.open_proposals.remove(i);
    if (p.kind == KIND_INVALIDATE) group.expenses[p.expense_id].invalidation_pending = false;
    event::emit(ProposalClosed { group_id: object::id(group), proposal_id, executed });
}

// === Deposits ===

/// Any member deposits any positive amount. Their net rises by the coin
/// value; going past zero is a prepayment (credit).
public fun deposit<T>(group: &mut Group<T>, payment: Coin<T>, ctx: &TxContext) {
    let who = ctx.sender();
    assert_member(group, who);
    let amount = payment.value();
    assert!(amount > 0, EZeroAmount);
    apply_delta(group, who, amount, false);
    group.pool.join(payment.into_balance());
    group.total_deposited = group.total_deposited + (amount as u128);
    assert_invariant(group);
    event::emit(Deposited {
        group_id: object::id(group),
        member: who,
        amount,
        net_after: group.nets[who],
        pool_balance: group.pool.value(),
    });
}

// === Net math ===

/// Add (`debit == false`) or subtract `x` from `who`'s net, keeping the
/// credit/debt totals in sync. Aborts with EOverflow past u64::MAX.
fun apply_delta<T>(group: &mut Group<T>, who: address, x: u64, debit: bool) {
    let old = group.nets[who];
    let new = if (debit) net_sub(old, x) else net_add(old, x);
    if (old.negative) group.total_debt = group.total_debt - (old.magnitude as u128)
    else group.total_credit = group.total_credit - (old.magnitude as u128);
    if (new.negative) group.total_debt = group.total_debt + (new.magnitude as u128)
    else group.total_credit = group.total_credit + (new.magnitude as u128);
    *(&mut group.nets[who]) = new;
}

/// net + x
public fun net_add(n: Net, x: u64): Net {
    if (!n.negative) {
        assert!((n.magnitude as u128) + (x as u128) <= MAX_U64, EOverflow);
        Net { negative: false, magnitude: n.magnitude + x }
    } else if (x <= n.magnitude) {
        let m = n.magnitude - x;
        Net { negative: m != 0, magnitude: m }
    } else {
        Net { negative: false, magnitude: x - n.magnitude }
    }
}

/// net - x
public fun net_sub(n: Net, x: u64): Net {
    if (n.negative || n.magnitude == 0) {
        assert!((n.magnitude as u128) + (x as u128) <= MAX_U64, EOverflow);
        let m = n.magnitude + x;
        Net { negative: m != 0, magnitude: m }
    } else if (x <= n.magnitude) {
        Net { negative: false, magnitude: n.magnitude - x }
    } else {
        Net { negative: true, magnitude: x - n.magnitude }
    }
}

public fun net_new(negative: bool, magnitude: u64): Net { Net { negative: negative && magnitude != 0, magnitude } }

public fun net_is_negative(n: &Net): bool { n.negative }

public fun net_magnitude(n: &Net): u64 { n.magnitude }

fun assert_member<T>(group: &Group<T>, who: address) { assert!(group.nets.contains(who), ENotMember); }

fun assert_invariant<T>(group: &Group<T>) {
    assert!(
        group.total_credit >= group.total_debt &&
        group.total_credit - group.total_debt == (group.pool.value() as u128),
        EInvariant,
    );
}

// === Views ===

public fun name<T>(group: &Group<T>): String { group.name }
public fun organizer<T>(group: &Group<T>): address { group.organizer }
public fun members<T>(group: &Group<T>): vector<address> { group.members }
public fun member_count<T>(group: &Group<T>): u64 { group.members.length() }
public fun is_member<T>(group: &Group<T>, who: address): bool { group.nets.contains(who) }

/// Signed net of a member. Aborts with ENotMember for non-members.
public fun net_of<T>(group: &Group<T>, who: address): Net {
    assert_member(group, who);
    group.nets[who]
}

public fun credit_of<T>(group: &Group<T>, who: address): u64 {
    let n = net_of(group, who);
    if (n.negative) 0 else n.magnitude
}

public fun debt_of<T>(group: &Group<T>, who: address): u64 {
    let n = net_of(group, who);
    if (n.negative) n.magnitude else 0
}

/// min(credit, pool): the most a withdrawal request could pay out right now.
public fun withdrawable<T>(group: &Group<T>, who: address): u64 {
    let (c, p) = (credit_of(group, who), group.pool.value());
    if (c < p) c else p
}

public fun pool_balance<T>(group: &Group<T>): u64 { group.pool.value() }
public fun total_credit<T>(group: &Group<T>): u128 { group.total_credit }
public fun total_debt<T>(group: &Group<T>): u128 { group.total_debt }
public fun total_deposited<T>(group: &Group<T>): u128 { group.total_deposited }
public fun total_withdrawn<T>(group: &Group<T>): u128 { group.total_withdrawn }
public fun expense_count<T>(group: &Group<T>): u64 { group.expense_count }
public fun open_proposals<T>(group: &Group<T>): vector<u64> { group.open_proposals }

/// (recorded_by, payer, amount, invalidated, invalidation_pending)
public fun expense_info<T>(group: &Group<T>, expense_id: u64): (address, address, u64, bool, bool) {
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    (e.recorded_by, e.payer, e.amount, e.invalidated, e.invalidation_pending)
}

/// (participants, shares) as currently recorded.
public fun expense_split<T>(group: &Group<T>, expense_id: u64): (vector<address>, vector<u64>) {
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    (e.participants, e.shares)
}

/// (kind, proposer, expense_id, amount, approvals)
public fun proposal_info<T>(group: &Group<T>, proposal_id: u64): (u8, address, u64, u64, vector<address>) {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &group.proposals[proposal_id];
    (p.kind, p.proposer, p.expense_id, p.amount, p.approvals)
}

/// Strict majority of the current members: approvals * 2 > member_count.
public fun has_majority<T>(group: &Group<T>, proposal_id: u64): bool {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    group.proposals[proposal_id].approvals.length() * 2 > group.members.length()
}

public fun invite_group_id(invite: &Invite): ID { invite.group_id }

// === Test-only ===

#[test_only]
/// Recompute the invariant from scratch by iterating members.
public fun check_invariant_for_testing<T>(group: &Group<T>): bool {
    let (mut credit, mut debt) = (0u128, 0u128);
    group.members.do_ref!(|m| {
        let n = group.nets[*m];
        if (n.negative) debt = debt + (n.magnitude as u128)
        else credit = credit + (n.magnitude as u128);
    });
    credit == group.total_credit && debt == group.total_debt &&
        credit - debt == (group.pool.value() as u128)
}
