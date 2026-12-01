/// Group expense ledger: expense-first netting (Splitwise-style) with
/// asynchronous on-chain settlement in a single coin type `T` (USDC in practice).
///
/// Model
/// - Members record real-world payments as expenses with splits.
/// - Each member has a signed running net: positive = the group owes them
///   (they may withdraw), negative = they owe the group (they should deposit).
/// - Debtors deposit `Coin<T>` into the shared `Group` (net moves up toward 0).
///   Creditors withdraw (net moves down toward 0), limited by
///   min(positive net, pool balance).
///
/// Core invariant (asserted after every state change):
///     sum(net_i) == pool_balance
/// equivalently  total_credit - total_debt == pool_balance, where
/// total_credit = sum of positive nets and total_debt = sum of |negative nets|.
/// Expenses are zero-sum (sum(net) unchanged); a deposit of d raises sum(net)
/// and the pool by d; a withdrawal of w lowers both by w. Before any
/// settlement the pool is 0, so sum(net) == 0.
module sui_group_ledger::group_ledger;

use std::string::String;
use sui::balance::{Self, Balance};
use sui::coin::{Self, Coin};
use sui::event;
use sui::table::{Self, Table};

// === Abort codes ===

/// Sender is not a member of the group.
const ENotMember: u64 = 1;
/// Sender is not the group admin.
const ENotAdmin: u64 = 2;
/// Address is already a member.
const EAlreadyMember: u64 = 3;
/// An amount (expense, share, deposit, withdrawal) was zero.
const EZeroAmount: u64 = 4;
/// Payer is not a member.
const EPayerNotMember: u64 = 5;
/// A split participant is not a member.
const EParticipantNotMember: u64 = 6;
/// Participant list is empty or longer than MAX_PARTICIPANTS.
const EBadParticipantCount: u64 = 7;
/// The same address appears twice in a split.
const EDuplicateParticipant: u64 = 8;
/// Exact shares vector length differs from participants length.
const EShareLengthMismatch: u64 = 9;
/// Exact shares do not sum to the expense amount.
const EShareSumMismatch: u64 = 10;
/// Equal split amount is smaller than the number of participants
/// (someone would get a zero share).
const EAmountTooSmall: u64 = 11;
/// A net magnitude would exceed u64::MAX.
const EOverflow: u64 = 12;
/// Depositor has no debt (net >= 0).
const ENoDebt: u64 = 13;
/// Deposit is larger than the depositor's debt (overpay is rejected).
const EDepositExceedsDebt: u64 = 14;
/// Withdrawal exceeds the sender's positive net.
const EWithdrawExceedsCredit: u64 = 15;
/// Withdrawal exceeds the pool balance.
const EInsufficientPool: u64 = 16;
/// Internal accounting invariant violated (should be unreachable).
const EInvariant: u64 = 17;
/// Group is at MAX_MEMBERS.
const EGroupFull: u64 = 18;

const MAX_U64: u128 = 18_446_744_073_709_551_615;
/// Upper bound on participants per expense (bounds gas / loop length).
const MAX_PARTICIPANTS: u64 = 256;
/// Upper bound on members per group (bounds the `members` vector).
const MAX_MEMBERS: u64 = 1000;

// === Objects ===

/// Signed net stored as sign + magnitude. Canonical form: zero is never
/// negative (`magnitude == 0 => negative == false`).
public struct Net has copy, drop, store {
    negative: bool,
    magnitude: u64,
}

/// Shared group ledger, generic over the settlement coin type.
public struct Group<phantom T> has key {
    id: UID,
    name: String,
    admin: address,
    /// Member list in join order (for enumeration).
    members: vector<address>,
    /// address -> signed net.
    nets: Table<address, Net>,
    /// Settled funds held by the group.
    pool: Balance<T>,
    /// Sum of positive nets.
    total_credit: u128,
    /// Sum of |negative nets|.
    total_debt: u128,
    /// Number of expenses recorded (also the next expense id).
    expense_count: u64,
    /// Lifetime totals, for auditing.
    total_deposited: u128,
    total_withdrawn: u128,
}

// === Events ===

public struct GroupCreated has copy, drop {
    group_id: ID,
    admin: address,
    name: String,
}

public struct MemberAdded has copy, drop {
    group_id: ID,
    member: address,
    added_by: address,
}

public struct ExpenseRecorded has copy, drop {
    group_id: ID,
    expense_id: u64,
    recorded_by: address,
    payer: address,
    amount: u64,
    participants: vector<address>,
    /// Final per-participant shares (after remainder handling).
    shares: vector<u64>,
    description: String,
}

public struct Deposited has copy, drop {
    group_id: ID,
    member: address,
    amount: u64,
    /// Remaining debt after the deposit.
    debt_after: u64,
    pool_balance: u64,
}

public struct Withdrawn has copy, drop {
    group_id: ID,
    member: address,
    amount: u64,
    /// Remaining credit after the withdrawal.
    credit_after: u64,
    pool_balance: u64,
}

// === Group lifecycle ===

/// Create and share a new group. The sender becomes admin and first member.
public fun create_group<T>(name: String, ctx: &mut TxContext) {
    let group = new_group<T>(name, ctx);
    transfer::share_object(group);
}

fun new_group<T>(name: String, ctx: &mut TxContext): Group<T> {
    let admin = ctx.sender();
    let mut group = Group<T> {
        id: object::new(ctx),
        name,
        admin,
        members: vector[],
        nets: table::new(ctx),
        pool: balance::zero(),
        total_credit: 0,
        total_debt: 0,
        expense_count: 0,
        total_deposited: 0,
        total_withdrawn: 0,
    };
    event::emit(GroupCreated { group_id: object::id(&group), admin, name });
    insert_member(&mut group, admin, admin);
    group
}

/// Admin adds a member. A new member starts at net 0 and is unaffected by
/// expenses recorded before they joined.
public fun add_member<T>(group: &mut Group<T>, member: address, ctx: &TxContext) {
    assert!(ctx.sender() == group.admin, ENotAdmin);
    insert_member(group, member, ctx.sender());
}

fun insert_member<T>(group: &mut Group<T>, member: address, added_by: address) {
    assert!(!group.nets.contains(member), EAlreadyMember);
    assert!(group.members.length() < MAX_MEMBERS, EGroupFull);
    group.nets.add(member, Net { negative: false, magnitude: 0 });
    group.members.push_back(member);
    event::emit(MemberAdded { group_id: object::id(group), member, added_by });
}

// === Expenses ===

/// Record an expense of `amount` paid by `payer`, split across `participants`.
///
/// - `exact_shares` empty  -> equal split. Each participant gets
///   `amount / n`; the remainder `amount % n` is distributed 1 unit each to
///   the first `amount % n` participants in the order given.
/// - `exact_shares` non-empty -> must have one non-zero share per participant
///   and sum exactly to `amount`.
///
/// The sender, payer and all participants must be members. The payer may
/// (and usually does) appear in `participants`. Net effect:
/// payer += amount, each participant -= share (zero-sum).
public fun add_expense<T>(
    group: &mut Group<T>,
    payer: address,
    amount: u64,
    participants: vector<address>,
    exact_shares: vector<u64>,
    description: String,
    ctx: &TxContext,
) {
    let sender = ctx.sender();
    assert!(group.nets.contains(sender), ENotMember);
    assert!(group.nets.contains(payer), EPayerNotMember);
    assert!(amount > 0, EZeroAmount);
    let n = participants.length();
    assert!(n > 0 && n <= MAX_PARTICIPANTS, EBadParticipantCount);

    // Validate participants: members, no duplicates (O(n^2), n <= 256).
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

    let shares = if (exact_shares.is_empty()) {
        equal_shares(amount, n)
    } else {
        validate_exact(amount, &exact_shares, n);
        exact_shares
    };

    // Debit participants first, then credit the payer, so a payer who is
    // also a participant never hits a spurious intermediate overflow.
    i = 0;
    while (i < n) {
        apply_delta(group, participants[i], shares[i], true);
        i = i + 1;
    };
    apply_delta(group, payer, amount, false);

    let expense_id = group.expense_count;
    group.expense_count = expense_id + 1;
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
}

/// Equal split: base = amount / n; first (amount % n) participants get +1.
public fun equal_shares(amount: u64, n: u64): vector<u64> {
    assert!(n > 0, EBadParticipantCount);
    assert!(amount >= n, EAmountTooSmall);
    let base = amount / n;
    let rem = amount % n;
    let mut shares = vector[];
    let mut i = 0;
    while (i < n) {
        shares.push_back(if (i < rem) base + 1 else base);
        i = i + 1;
    };
    shares
}

fun validate_exact(amount: u64, shares: &vector<u64>, n: u64) {
    assert!(shares.length() == n, EShareLengthMismatch);
    let mut sum: u128 = 0;
    let mut i = 0;
    while (i < n) {
        let s = shares[i];
        assert!(s > 0, EZeroAmount);
        sum = sum + (s as u128); // n <= 256 so this cannot overflow u128
        i = i + 1;
    };
    assert!(sum == (amount as u128), EShareSumMismatch);
}

// === Settlement ===

/// Debtor deposits `payment` to reduce their debt. The full coin value must
/// be <= current debt; overpayment is rejected (split the coin in the PTB).
public fun deposit<T>(group: &mut Group<T>, payment: Coin<T>, ctx: &TxContext) {
    let sender = ctx.sender();
    assert!(group.nets.contains(sender), ENotMember);
    let amount = payment.value();
    assert!(amount > 0, EZeroAmount);
    let net = group.nets[sender];
    assert!(net.negative, ENoDebt);
    assert!(amount <= net.magnitude, EDepositExceedsDebt);

    apply_delta(group, sender, amount, false);
    group.pool.join(payment.into_balance());
    group.total_deposited = group.total_deposited + (amount as u128);
    assert_invariant(group);

    event::emit(Deposited {
        group_id: object::id(group),
        member: sender,
        amount,
        debt_after: debt_of(group, sender),
        pool_balance: group.pool.value(),
    });
}

/// Creditor withdraws `amount`, which must be <= min(credit, pool balance).
public fun withdraw<T>(group: &mut Group<T>, amount: u64, ctx: &mut TxContext): Coin<T> {
    let sender = ctx.sender();
    assert!(group.nets.contains(sender), ENotMember);
    assert!(amount > 0, EZeroAmount);
    assert!(amount <= credit_of(group, sender), EWithdrawExceedsCredit);
    assert!(amount <= group.pool.value(), EInsufficientPool);

    apply_delta(group, sender, amount, true);
    let out = coin::take(&mut group.pool, amount, ctx);
    group.total_withdrawn = group.total_withdrawn + (amount as u128);
    assert_invariant(group);

    event::emit(Withdrawn {
        group_id: object::id(group),
        member: sender,
        amount,
        credit_after: credit_of(group, sender),
        pool_balance: group.pool.value(),
    });
    out
}

/// Convenience: withdraw min(credit, pool) to the sender. Aborts if zero.
public fun withdraw_max<T>(group: &mut Group<T>, ctx: &mut TxContext): Coin<T> {
    let amount = withdrawable(group, ctx.sender());
    withdraw(group, amount, ctx)
}

// === Net helpers ===

/// Apply a signed delta of `x` to `who` (debit = subtract), keeping
/// total_credit / total_debt in sync. Aborts with EOverflow if the
/// resulting magnitude would exceed u64::MAX.
fun apply_delta<T>(group: &mut Group<T>, who: address, x: u64, debit: bool) {
    let old = group.nets[who];
    let new = if (debit) net_sub(old, x) else net_add(old, x);
    // Remove old contribution, add new one.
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

public fun net_new(negative: bool, magnitude: u64): Net {
    Net { negative: negative && magnitude != 0, magnitude }
}

public fun net_is_negative(n: &Net): bool { n.negative }

public fun net_magnitude(n: &Net): u64 { n.magnitude }

fun assert_invariant<T>(group: &Group<T>) {
    assert!(
        group.total_credit >= group.total_debt &&
        group.total_credit - group.total_debt == (group.pool.value() as u128),
        EInvariant,
    );
}

// === Views ===

public fun name<T>(group: &Group<T>): String { group.name }

public fun admin<T>(group: &Group<T>): address { group.admin }

public fun members<T>(group: &Group<T>): vector<address> { group.members }

public fun member_count<T>(group: &Group<T>): u64 { group.members.length() }

public fun is_member<T>(group: &Group<T>, who: address): bool { group.nets.contains(who) }

/// Signed net of a member. Aborts with ENotMember for non-members.
public fun net_of<T>(group: &Group<T>, who: address): Net {
    assert!(group.nets.contains(who), ENotMember);
    group.nets[who]
}

/// Positive part of a member's net (0 if in debt).
public fun credit_of<T>(group: &Group<T>, who: address): u64 {
    let n = net_of(group, who);
    if (n.negative) 0 else n.magnitude
}

/// Debt of a member (0 if not in debt).
public fun debt_of<T>(group: &Group<T>, who: address): u64 {
    let n = net_of(group, who);
    if (n.negative) n.magnitude else 0
}

/// What a member can withdraw right now: min(credit, pool balance).
public fun withdrawable<T>(group: &Group<T>, who: address): u64 {
    let c = credit_of(group, who);
    let p = group.pool.value();
    if (c < p) c else p
}

public fun pool_balance<T>(group: &Group<T>): u64 { group.pool.value() }

public fun total_credit<T>(group: &Group<T>): u128 { group.total_credit }

public fun total_debt<T>(group: &Group<T>): u128 { group.total_debt }

public fun total_deposited<T>(group: &Group<T>): u128 { group.total_deposited }

public fun total_withdrawn<T>(group: &Group<T>): u128 { group.total_withdrawn }

public fun expense_count<T>(group: &Group<T>): u64 { group.expense_count }

// === Test-only ===

#[test_only]
/// Recompute the invariant from scratch by iterating members.
public fun check_invariant_for_testing<T>(group: &Group<T>): bool {
    let mut credit: u128 = 0;
    let mut debt: u128 = 0;
    let mut i = 0;
    while (i < group.members.length()) {
        let n = group.nets[group.members[i]];
        if (n.negative) debt = debt + (n.magnitude as u128)
        else credit = credit + (n.magnitude as u128);
        i = i + 1;
    };
    credit == group.total_credit && debt == group.total_debt &&
        credit - debt == (group.pool.value() as u128)
}
