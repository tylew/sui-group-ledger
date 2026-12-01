/// Group expense ledger v4: expense-first netting (Splitwise-style) with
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
/// - No one has unilateral power over recorded expenses: edits (exact
///   reversal + re-apply) and invalidations (exact reversal) both need a
///   majority vote.
/// - Members join with single-use `Invite` objects that any member can mint,
///   and can leave only at net exactly 0. Expenses from an earlier membership
///   of a member who left (even if they rejoined) stay locked.
/// - Proposals take yes/no votes (changeable, retractable) and expire
///   PROPOSAL_TTL_EPOCHS after creation.
/// - A fully settled group can be archived by majority vote; it is then
///   frozen (every mutating function aborts with EArchived).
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
/// Retired in v4 (direct edits were removed); code kept reserved.
#[allow(unused_const)]
const ENotExpenseOwner: u64 = 18;
const EExpenseInvalidated: u64 = 19;
/// An edit or invalidation proposal is already open for this expense.
const EChangePending: u64 = 20;
const EPartyLeft: u64 = 21;
const ENoSuchProposal: u64 = 22;
/// Sender already cast this same vote.
const EAlreadyApproved: u64 = 23;
const ENoMajority: u64 = 24;
const EWrongProposalKind: u64 = 25;
const ENotProposer: u64 = 26;
const ETooManyProposals: u64 = 27;
const EWrongGroup: u64 = 28;
const EInviteExpired: u64 = 29;
const ENonZeroNet: u64 = 30;
const ELastMember: u64 = 31;
const EArchived: u64 = 32;
const EProposalExpired: u64 = 33;
const ENotExpired: u64 = 34;
const ENotRejected: u64 = 35;
const ENoVote: u64 = 36;
const EPoolNotEmpty: u64 = 37;
const ENonZeroNets: u64 = 38;

const MAX_U64: u128 = 18_446_744_073_709_551_615;
/// Max participants per expense (the duplicate check is O(n^2)).
const MAX_PARTICIPANTS: u64 = 256;
/// Max members per group. Bounds `leave` and the vote loops.
const MAX_MEMBERS: u64 = 256;
/// Max simultaneously open proposals. Bounds the cleanup loop in `leave`.
const MAX_OPEN_PROPOSALS: u64 = 64;

/// Proposals expire this many epochs after creation.
const PROPOSAL_TTL_EPOCHS: u64 = 30;

const KIND_INVALIDATE: u8 = 0;
const KIND_WITHDRAW: u8 = 1;
const KIND_ARCHIVE: u8 = 2;
const KIND_EDIT: u8 = 3;

// ProposalClosed.status values.
const STATUS_CANCELLED: u8 = 0;
const STATUS_EXECUTED: u8 = 1;
const STATUS_REJECTED: u8 = 2;
const STATUS_EXPIRED: u8 = 3;
const STATUS_PROPOSER_LEFT: u8 = 4;
const STATUS_ARCHIVED: u8 = 5;

// VoteCast.vote values.
const VOTE_NONE: u8 = 0;
const VOTE_YES: u8 = 1;
const VOTE_NO: u8 = 2;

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
    /// True while an edit or invalidation proposal is open for this expense.
    change_pending: bool,
    /// Group join sequence when the current effect was applied. A party whose
    /// join sequence is >= this has left (and maybe rejoined) since: locked.
    member_seq: u64,
}

/// The replacement effect of a proposed edit, validated at proposal time.
public struct EditSpec has copy, drop, store {
    payer: address,
    amount: u64,
    participants: vector<address>,
    shares: vector<u64>,
    description: String,
    /// Group join sequence at proposal time; new parties must still be in
    /// the same membership at execution.
    member_seq: u64,
}

/// A majority-vote proposal: invalidate or edit an expense, withdraw, or archive.
public struct Proposal has drop, store {
    kind: u8,
    proposer: address,
    /// KIND_INVALIDATE and KIND_EDIT.
    expense_id: u64,
    /// KIND_WITHDRAW (amount to withdraw) and KIND_EDIT (new amount).
    amount: u64,
    /// KIND_EDIT only.
    edit: Option<EditSpec>,
    /// Yes voters (the proposer is included automatically).
    yes: vector<address>,
    /// No voters.
    no: vector<address>,
    /// First epoch in which the proposal is expired.
    expires_epoch: u64,
}

/// Shared group ledger, generic over the settlement coin type.
public struct Group<phantom T> has key {
    id: UID,
    name: String,
    organizer: address,
    members: vector<address>,
    nets: Table<address, Net>,
    /// address -> join sequence number of the current membership.
    joined: Table<address, u64>,
    /// Next join sequence number (incremented on every join).
    join_seq: u64,
    archived: bool,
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
    proposal_id: u64,
    proposed_by: address,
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
    expires_epoch: u64,
}
public struct VoteCast has copy, drop {
    group_id: ID,
    proposal_id: u64,
    voter: address,
    /// VOTE_NONE (retracted), VOTE_YES or VOTE_NO.
    vote: u8,
    yes: u64,
    no: u64,
    member_count: u64,
}
public struct ProposalClosed has copy, drop { group_id: ID, proposal_id: u64, status: u8 }
public struct GroupArchived has copy, drop { group_id: ID, proposal_id: u64 }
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
        joined: table::new(ctx),
        join_seq: 0,
        archived: false,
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
    assert_active(group);
    assert_member(group, ctx.sender());
    let invite = Invite { id: object::new(ctx), group_id: object::id(group), created_by: ctx.sender(), expires_epoch };
    event::emit(InviteCreated { group_id: object::id(group), invite_id: object::id(&invite), created_by: ctx.sender() });
    invite
}

/// Invite holder joins at net 0. The invite is consumed (single use).
public fun join<T>(group: &mut Group<T>, invite: Invite, ctx: &TxContext) {
    assert_active(group);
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
    assert_active(group);
    let who = ctx.sender();
    assert_member(group, who);
    assert!(group.nets[who].magnitude == 0, ENonZeroNet);
    assert!(group.members.length() > 1, ELastMember);
    group.nets.remove(who);
    group.joined.remove(who);
    let (_, idx) = group.members.index_of(&who);
    group.members.remove(idx);

    let ids = group.open_proposals;
    ids.do!(|pid| {
        if (group.proposals[pid].proposer == who) {
            close_proposal(group, pid, STATUS_PROPOSER_LEFT);
        } else {
            remove_vote(&mut group.proposals[pid], who);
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
    assert_active(group);
    assert!(ctx.sender() == group.organizer, ENotOrganizer);
    assert_member(group, to);
    group.organizer = to;
    event::emit(OrganizerChanged { group_id: object::id(group), from: ctx.sender(), to });
}

fun insert_member<T>(group: &mut Group<T>, member: address, invited_by: address) {
    assert!(!group.nets.contains(member), EAlreadyMember);
    assert!(group.members.length() < MAX_MEMBERS, EGroupFull);
    group.nets.add(member, Net { negative: false, magnitude: 0 });
    group.joined.add(member, group.join_seq);
    group.join_seq = group.join_seq + 1;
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
    assert_active(group);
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
        change_pending: false,
        member_seq: group.join_seq,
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

/// Every party must still be in the same membership as when the effect was
/// applied: a member with joined sequence >= `seq` joined (or rejoined) later.
fun assert_parties_present<T>(group: &Group<T>, payer: address, participants: &vector<address>, seq: u64) {
    assert_same_membership(group, payer, seq);
    participants.do_ref!(|p| assert_same_membership(group, *p, seq));
}

fun assert_same_membership<T>(group: &Group<T>, who: address, seq: u64) {
    assert!(group.joined.contains(who) && group.joined[who] < seq, EPartyLeft);
}

// === Proposals (majority vote) ===

/// Propose invalidating an expense. The proposer automatically votes yes.
public fun propose_invalidation<T>(group: &mut Group<T>, expense_id: u64, ctx: &TxContext): u64 {
    assert_active(group);
    assert_member(group, ctx.sender());
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &mut group.expenses[expense_id];
    assert!(!e.invalidated, EExpenseInvalidated);
    assert!(!e.change_pending, EChangePending);
    e.change_pending = true;
    new_proposal(group, KIND_INVALIDATE, expense_id, 0, option::none(), ctx)
}

/// Propose replacing an expense's effect with a new payer, amount and split.
/// The new split is validated now with the same rules as add_expense, and
/// every original party must still be in the same membership. The proposer
/// automatically votes yes. Only one edit or invalidation proposal may be
/// open per expense.
public fun propose_edit<T>(
    group: &mut Group<T>,
    expense_id: u64,
    payer: address,
    amount: u64,
    participants: vector<address>,
    exact_shares: vector<u64>,
    description: String,
    ctx: &TxContext,
): u64 {
    assert_active(group);
    assert_member(group, ctx.sender());
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    assert!(!e.invalidated, EExpenseInvalidated);
    assert!(!e.change_pending, EChangePending);
    let (old_payer, old_parts, seq) = (e.payer, e.participants, e.member_seq);
    assert_parties_present(group, old_payer, &old_parts, seq);
    let shares = validate_split(group, payer, amount, &participants, exact_shares);
    group.expenses[expense_id].change_pending = true;
    let spec = EditSpec { payer, amount, participants, shares, description, member_seq: group.join_seq };
    new_proposal(group, KIND_EDIT, expense_id, amount, option::some(spec), ctx)
}

/// A member requests to withdraw `amount` (<= current credit). Majority
/// approval is always required before execute_withdrawal.
public fun request_withdrawal<T>(group: &mut Group<T>, amount: u64, ctx: &TxContext): u64 {
    assert_active(group);
    assert_member(group, ctx.sender());
    assert!(amount > 0, EZeroAmount);
    assert!(amount <= credit_of(group, ctx.sender()), EWithdrawExceedsCredit);
    new_proposal(group, KIND_WITHDRAW, 0, amount, option::none(), ctx)
}

/// Propose archiving the group (see execute_archive).
public fun propose_archive<T>(group: &mut Group<T>, ctx: &TxContext): u64 {
    assert_active(group);
    assert_member(group, ctx.sender());
    new_proposal(group, KIND_ARCHIVE, 0, 0, option::none(), ctx)
}

/// Cast or change a vote (`approve` = yes/no). One vote per member; casting
/// the same vote twice aborts with EAlreadyApproved.
public fun vote<T>(group: &mut Group<T>, proposal_id: u64, approve: bool, ctx: &TxContext) {
    let voter = ctx.sender();
    assert_open_for_voting(group, proposal_id, voter, ctx);
    let p = &mut group.proposals[proposal_id];
    let same = if (approve) p.yes.contains(&voter) else p.no.contains(&voter);
    assert!(!same, EAlreadyApproved);
    remove_vote(p, voter);
    if (approve) p.yes.push_back(voter) else p.no.push_back(voter);
    emit_vote(group, proposal_id, voter, if (approve) VOTE_YES else VOTE_NO);
}

/// Retract a vote (yes or no). Aborts with ENoVote if the sender had none.
public fun retract_vote<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    let voter = ctx.sender();
    assert_open_for_voting(group, proposal_id, voter, ctx);
    assert!(remove_vote(&mut group.proposals[proposal_id], voter), ENoVote);
    emit_vote(group, proposal_id, voter, VOTE_NONE);
}

/// The proposer cancels their own open proposal.
public fun cancel_proposal<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert_active(group);
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    assert!(group.proposals[proposal_id].proposer == ctx.sender(), ENotProposer);
    close_proposal(group, proposal_id, STATUS_CANCELLED);
}

/// Anyone closes a proposal that has been rejected (no * 2 >= members).
public fun reject_proposal<T>(group: &mut Group<T>, proposal_id: u64) {
    assert_active(group);
    assert!(is_rejected(group, proposal_id), ENotRejected);
    close_proposal(group, proposal_id, STATUS_REJECTED);
}

/// Anyone closes an expired proposal, freeing its slot.
public fun close_expired<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert_active(group);
    assert!(is_expired(group, proposal_id, ctx), ENotExpired);
    close_proposal(group, proposal_id, STATUS_EXPIRED);
}

/// Anyone executes an approved, unexpired invalidation: the exact recorded
/// effect is reversed and the expense is marked invalidated (once only).
public fun execute_invalidation<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert_executable(group, proposal_id, KIND_INVALIDATE, ctx);
    let expense_id = group.proposals[proposal_id].expense_id;
    let e = &group.expenses[expense_id];
    let (payer, amount, parts, shares, seq) = (e.payer, e.amount, e.participants, e.shares, e.member_seq);
    assert_parties_present(group, payer, &parts, seq);
    apply_expense(group, payer, amount, &parts, &shares, true);
    close_proposal(group, proposal_id, STATUS_EXECUTED);
    group.expenses[expense_id].invalidated = true;
    assert_invariant(group);
    event::emit(ExpenseInvalidated { group_id: object::id(group), expense_id, proposal_id });
}

/// Anyone executes an approved, unexpired edit. All old and new parties must
/// still be in the same membership; then the old effect is exactly reversed
/// and the proposed one applied.
public fun execute_edit<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert_executable(group, proposal_id, KIND_EDIT, ctx);
    let p = &group.proposals[proposal_id];
    let (expense_id, proposed_by, spec) = (p.expense_id, p.proposer, *p.edit.borrow());
    let e = &group.expenses[expense_id];
    let (old_payer, old_amount, old_parts, old_shares, old_seq) = (e.payer, e.amount, e.participants, e.shares, e.member_seq);
    assert_parties_present(group, old_payer, &old_parts, old_seq);
    assert_parties_present(group, spec.payer, &spec.participants, spec.member_seq);

    apply_expense(group, old_payer, old_amount, &old_parts, &old_shares, true);
    apply_expense(group, spec.payer, spec.amount, &spec.participants, &spec.shares, false);
    close_proposal(group, proposal_id, STATUS_EXECUTED);
    let seq = group.join_seq;
    let e = &mut group.expenses[expense_id];
    e.payer = spec.payer;
    e.amount = spec.amount;
    e.participants = spec.participants;
    e.shares = spec.shares;
    e.description = spec.description;
    e.member_seq = seq;
    assert_invariant(group);
    event::emit(ExpenseEdited {
        group_id: object::id(group),
        expense_id,
        proposal_id,
        proposed_by,
        old_payer,
        old_amount,
        payer: spec.payer,
        amount: spec.amount,
        participants: spec.participants,
        shares: spec.shares,
        description: spec.description,
    });
}

/// The requester executes an approved, unexpired withdrawal. The amount is
/// re-checked against current credit and the pool balance.
public fun execute_withdrawal<T>(group: &mut Group<T>, proposal_id: u64, ctx: &mut TxContext): Coin<T> {
    let who = ctx.sender();
    assert_executable(group, proposal_id, KIND_WITHDRAW, ctx);
    let p = &group.proposals[proposal_id];
    assert!(p.proposer == who, ENotProposer);
    let amount = p.amount;
    assert!(amount <= credit_of(group, who), EWithdrawExceedsCredit);
    assert!(amount <= group.pool.value(), EInsufficientPool);

    apply_delta(group, who, amount, true);
    let out = coin::take(&mut group.pool, amount, ctx);
    group.total_withdrawn = group.total_withdrawn + (amount as u128);
    close_proposal(group, proposal_id, STATUS_EXECUTED);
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

/// Anyone executes an approved, unexpired archive proposal. Re-checks that the
/// pool is empty and every net is 0. All other open proposals are closed and
/// the group is frozen; views keep working.
public fun execute_archive<T>(group: &mut Group<T>, proposal_id: u64, ctx: &TxContext) {
    assert_executable(group, proposal_id, KIND_ARCHIVE, ctx);
    assert!(group.pool.value() == 0, EPoolNotEmpty);
    assert!(group.total_credit == 0 && group.total_debt == 0, ENonZeroNets);
    close_proposal(group, proposal_id, STATUS_EXECUTED);
    let ids = group.open_proposals;
    ids.do!(|pid| close_proposal(group, pid, STATUS_ARCHIVED));
    group.archived = true;
    assert_invariant(group);
    event::emit(GroupArchived { group_id: object::id(group), proposal_id });
}

fun new_proposal<T>(
    group: &mut Group<T>,
    kind: u8,
    expense_id: u64,
    amount: u64,
    edit: Option<EditSpec>,
    ctx: &TxContext,
): u64 {
    assert!(group.open_proposals.length() < MAX_OPEN_PROPOSALS, ETooManyProposals);
    let proposer = ctx.sender();
    let proposal_id = group.proposal_count;
    group.proposal_count = proposal_id + 1;
    let expires_epoch = ctx.epoch() + PROPOSAL_TTL_EPOCHS;
    group.proposals.add(proposal_id, Proposal { kind, proposer, expense_id, amount, edit, yes: vector[proposer], no: vector[], expires_epoch });
    group.open_proposals.push_back(proposal_id);
    event::emit(ProposalCreated { group_id: object::id(group), proposal_id, kind, proposer, expense_id, amount, expires_epoch });
    proposal_id
}

fun close_proposal<T>(group: &mut Group<T>, proposal_id: u64, status: u8) {
    let p = group.proposals.remove(proposal_id);
    let (_, i) = group.open_proposals.index_of(&proposal_id);
    group.open_proposals.remove(i);
    if (p.kind == KIND_INVALIDATE || p.kind == KIND_EDIT) group.expenses[p.expense_id].change_pending = false;
    event::emit(ProposalClosed { group_id: object::id(group), proposal_id, status });
}

/// Remove `who`'s vote of either kind. Returns true if there was one.
fun remove_vote(p: &mut Proposal, who: address): bool {
    let (in_yes, i) = p.yes.index_of(&who);
    if (in_yes) { p.yes.remove(i); return true };
    let (in_no, j) = p.no.index_of(&who);
    if (in_no) { p.no.remove(j); return true };
    false
}

fun assert_open_for_voting<T>(group: &Group<T>, proposal_id: u64, voter: address, ctx: &TxContext) {
    assert_active(group);
    assert_member(group, voter);
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    assert!(!is_expired(group, proposal_id, ctx), EProposalExpired);
}

fun assert_executable<T>(group: &Group<T>, proposal_id: u64, kind: u8, ctx: &TxContext) {
    assert_active(group);
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    assert!(group.proposals[proposal_id].kind == kind, EWrongProposalKind);
    assert!(!is_expired(group, proposal_id, ctx), EProposalExpired);
    assert!(has_majority(group, proposal_id), ENoMajority);
}

fun emit_vote<T>(group: &Group<T>, proposal_id: u64, voter: address, vote: u8) {
    let p = &group.proposals[proposal_id];
    event::emit(VoteCast {
        group_id: object::id(group),
        proposal_id,
        voter,
        vote,
        yes: p.yes.length(),
        no: p.no.length(),
        member_count: group.members.length(),
    });
}

// === Deposits ===

/// Any member deposits any positive amount. Their net rises by the coin
/// value; going past zero is a prepayment (credit).
public fun deposit<T>(group: &mut Group<T>, payment: Coin<T>, ctx: &TxContext) {
    assert_active(group);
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

fun assert_active<T>(group: &Group<T>) { assert!(!group.archived, EArchived); }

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
public fun is_archived<T>(group: &Group<T>): bool { group.archived }
public fun proposal_ttl_epochs(): u64 { PROPOSAL_TTL_EPOCHS }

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

/// (recorded_by, payer, amount, invalidated, change_pending)
public fun expense_info<T>(group: &Group<T>, expense_id: u64): (address, address, u64, bool, bool) {
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    (e.recorded_by, e.payer, e.amount, e.invalidated, e.change_pending)
}

/// (participants, shares) as currently recorded.
public fun expense_split<T>(group: &Group<T>, expense_id: u64): (vector<address>, vector<u64>) {
    assert!(group.expenses.contains(expense_id), ENoSuchExpense);
    let e = &group.expenses[expense_id];
    (e.participants, e.shares)
}

/// (kind, proposer, expense_id, amount, yes voters, no voters, expires_epoch)
public fun proposal_info<T>(group: &Group<T>, proposal_id: u64): (u8, address, u64, u64, vector<address>, vector<address>, u64) {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &group.proposals[proposal_id];
    (p.kind, p.proposer, p.expense_id, p.amount, p.yes, p.no, p.expires_epoch)
}

/// Proposed replacement of an edit proposal:
/// (payer, amount, participants, shares, description).
public fun proposal_edit<T>(group: &Group<T>, proposal_id: u64): (address, u64, vector<address>, vector<u64>, String) {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    let p = &group.proposals[proposal_id];
    assert!(p.kind == KIND_EDIT, EWrongProposalKind);
    let s = p.edit.borrow();
    (s.payer, s.amount, s.participants, s.shares, s.description)
}

/// Passes: yes * 2 > current member count.
public fun has_majority<T>(group: &Group<T>, proposal_id: u64): bool {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    group.proposals[proposal_id].yes.length() * 2 > group.members.length()
}

/// Rejected: no * 2 >= current member count (yes can no longer reach a majority).
public fun is_rejected<T>(group: &Group<T>, proposal_id: u64): bool {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    group.proposals[proposal_id].no.length() * 2 >= group.members.length()
}

/// Expired: current epoch >= expires_epoch.
public fun is_expired<T>(group: &Group<T>, proposal_id: u64, ctx: &TxContext): bool {
    assert!(group.proposals.contains(proposal_id), ENoSuchProposal);
    ctx.epoch() >= group.proposals[proposal_id].expires_epoch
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
