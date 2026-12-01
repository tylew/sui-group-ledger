#[test_only]
module sui_group_ledger::group_ledger_tests;

use std::string;
use sui::coin::{Self, Coin};
use sui::test_scenario::{Self as ts, Scenario};
use sui_group_ledger::group_ledger::{Self as gl, Group, Invite};

/// Stand-in for USDC (6 decimals).
public struct USDC has drop {}

const ALICE: address = @0xA; // organizer
const BOB: address = @0xB;
const CAROL: address = @0xC;
const DAVE: address = @0xD;
const EVE: address = @0xE; // never a member

const ONE: u64 = 1_000_000; // 1 USDC
const MAX: u64 = 18_446_744_073_709_551_615;

// === Helpers ===

/// ALICE creates a group with BOB and CAROL as initial members.
fun setup(): Scenario {
    let mut s = ts::begin(ALICE);
    gl::create_group<USDC>(string::utf8(b"trip"), vector[BOB, CAROL], s.ctx());
    s
}

fun abc(): vector<address> { vector[ALICE, BOB, CAROL] }

fun expense(s: &mut Scenario, sender: address, payer: address, amount: u64, parts: vector<address>, shares: vector<u64>): u64 {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let id = gl::add_expense(&mut g, payer, amount, parts, shares, string::utf8(b"x"), s.ctx());
    ts::return_shared(g);
    id
}

fun propose_edit(s: &mut Scenario, sender: address, id: u64, payer: address, amount: u64, parts: vector<address>, shares: vector<u64>): u64 {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let pid = gl::propose_edit(&mut g, id, payer, amount, parts, shares, string::utf8(b"edited"), s.ctx());
    ts::return_shared(g);
    pid
}

fun exec_edit(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::execute_edit(&mut g, pid, s.ctx());
    ts::return_shared(g);
}

/// Edit through a vote in a 3-member group: `sender` proposes, one other
/// member approves (2 of 3), and a non-member executes.
fun edit(s: &mut Scenario, sender: address, id: u64, payer: address, amount: u64, parts: vector<address>, shares: vector<u64>) {
    let pid = propose_edit(s, sender, id, payer, amount, parts, shares);
    approve(s, if (sender == ALICE) BOB else ALICE, pid);
    exec_edit(s, EVE, pid);
}

fun deposit(s: &mut Scenario, sender: address, amount: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let c = coin::mint_for_testing<USDC>(amount, s.ctx());
    gl::deposit(&mut g, c, s.ctx());
    ts::return_shared(g);
}

fun request(s: &mut Scenario, sender: address, amount: u64): u64 {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let id = gl::request_withdrawal(&mut g, amount, s.ctx());
    ts::return_shared(g);
    id
}

fun propose_inval(s: &mut Scenario, sender: address, expense_id: u64): u64 {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let id = gl::propose_invalidation(&mut g, expense_id, s.ctx());
    ts::return_shared(g);
    id
}

fun vote(s: &mut Scenario, sender: address, pid: u64, yes: bool) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::vote(&mut g, pid, yes, s.ctx());
    ts::return_shared(g);
}

fun approve(s: &mut Scenario, sender: address, pid: u64) { vote(s, sender, pid, true) }

fun retract(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::retract_vote(&mut g, pid, s.ctx());
    ts::return_shared(g);
}

fun reject(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::reject_proposal(&mut g, pid);
    ts::return_shared(g);
}

fun propose_archive(s: &mut Scenario, sender: address): u64 {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let id = gl::propose_archive(&mut g, s.ctx());
    ts::return_shared(g);
    id
}

fun exec_archive(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::execute_archive(&mut g, pid, s.ctx());
    ts::return_shared(g);
}

fun advance_epochs(s: &mut Scenario, n: u64) {
    let mut i = 0;
    while (i < n) { s.next_epoch(ALICE); i = i + 1; };
}

fun is_open(s: &mut Scenario, pid: u64): bool {
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let open = gl::open_proposals(&g).contains(&pid);
    ts::return_shared(g);
    open
}

fun cancel(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::cancel_proposal(&mut g, pid, s.ctx());
    ts::return_shared(g);
}

fun exec_inval(s: &mut Scenario, sender: address, pid: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::execute_invalidation(&mut g, pid, s.ctx());
    ts::return_shared(g);
}

fun exec_withdraw(s: &mut Scenario, sender: address, pid: u64, expect: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let c = gl::execute_withdrawal(&mut g, pid, s.ctx());
    assert!(c.value() == expect);
    transfer::public_transfer(c, sender);
    ts::return_shared(g);
}

/// `inviter` mints an invite, sends it to `who`, and `who` joins.
fun invite_and_join(s: &mut Scenario, inviter: address, who: address) {
    s.next_tx(inviter);
    {
        let g = s.take_shared<Group<USDC>>();
        let inv = gl::create_invite(&g, option::none(), s.ctx());
        transfer::public_transfer(inv, who);
        ts::return_shared(g);
    };
    s.next_tx(who);
    let mut g = s.take_shared<Group<USDC>>();
    let inv = s.take_from_sender<Invite>();
    gl::join(&mut g, inv, s.ctx());
    ts::return_shared(g);
}

fun leave(s: &mut Scenario, who: address) {
    s.next_tx(who);
    let mut g = s.take_shared<Group<USDC>>();
    gl::leave(&mut g, s.ctx());
    ts::return_shared(g);
}

/// Assert the signed net of `who` and the from-scratch invariant.
fun check(s: &mut Scenario, who: address, negative: bool, mag: u64) {
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let n = gl::net_of(&g, who);
    assert!(gl::net_is_negative(&n) == negative);
    assert!(gl::net_magnitude(&n) == mag);
    assert!(gl::check_invariant_for_testing(&g));
    ts::return_shared(g);
}

fun check_pool(s: &mut Scenario, amount: u64) {
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::pool_balance(&g) == amount);
    ts::return_shared(g);
}

// === Creation / organizer ===

#[test]
fun create_group_sets_organizer_and_members() {
    let mut s = setup();
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::organizer(&g) == ALICE);
    assert!(gl::name(&g) == string::utf8(b"trip"));
    assert!(gl::members(&g) == abc());
    assert!(gl::is_member(&g, BOB) && !gl::is_member(&g, EVE));
    assert!(gl::pool_balance(&g) == 0 && gl::expense_count(&g) == 0);
    assert!(gl::credit_of(&g, ALICE) == 0 && gl::debt_of(&g, ALICE) == 0);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EAlreadyMember)]
fun create_group_rejects_duplicate_initial_member() {
    let mut s = ts::begin(ALICE);
    gl::create_group<USDC>(string::utf8(b"t"), vector[BOB, ALICE], s.ctx());
    abort 0
}

#[test]
fun organizer_handoff() {
    let mut s = setup();
    s.next_tx(ALICE);
    {
        let mut g = s.take_shared<Group<USDC>>();
        gl::transfer_organizer(&mut g, CAROL, s.ctx());
        assert!(gl::organizer(&g) == CAROL);
        ts::return_shared(g);
    };
    // The new organizer can hand it back on.
    s.next_tx(CAROL);
    let mut g = s.take_shared<Group<USDC>>();
    gl::transfer_organizer(&mut g, BOB, s.ctx());
    assert!(gl::organizer(&g) == BOB);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotOrganizer)]
fun non_organizer_cannot_handoff() {
    let mut s = setup();
    s.next_tx(BOB);
    let mut g = s.take_shared<Group<USDC>>();
    gl::transfer_organizer(&mut g, BOB, s.ctx());
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun organizer_handoff_to_non_member_fails() {
    let mut s = setup();
    s.next_tx(ALICE);
    let mut g = s.take_shared<Group<USDC>>();
    gl::transfer_organizer(&mut g, EVE, s.ctx());
    abort 0
}

#[test]
/// If the organizer leaves at zero, the role passes to the earliest remaining member.
fun organizer_leaving_passes_role() {
    let mut s = setup();
    leave(&mut s, ALICE);
    s.next_tx(BOB);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::organizer(&g) == BOB);
    assert!(gl::members(&g) == vector[BOB, CAROL]);
    ts::return_shared(g);
    s.end();
}

// === Core scenarios ===

#[test]
/// ALICE pays a $600 dinner split 3 ways -> +400 / -200 / -200.
fun dinner_600_equal_split() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    check(&mut s, ALICE, false, 400 * ONE);
    check(&mut s, BOB, true, 200 * ONE);
    check(&mut s, CAROL, true, 200 * ONE);
    check_pool(&mut s, 0);
    s.end();
}

#[test]
/// $600 dinner by ALICE, then a $90 taxi by BOB split 3 ways, before any
/// settlement: ALICE +370, BOB -140, CAROL -230.
fun dinner_then_followup_by_other_payer() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 90 * ONE, abc(), vector[]);
    check(&mut s, ALICE, false, 370 * ONE);
    check(&mut s, BOB, true, 140 * ONE);
    check(&mut s, CAROL, true, 230 * ONE);
    check_pool(&mut s, 0);
    s.end();
}

#[test]
fun followup_flips_sign() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 900 * ONE, abc(), vector[]);
    check(&mut s, ALICE, false, 100 * ONE);
    check(&mut s, BOB, false, 400 * ONE);
    check(&mut s, CAROL, true, 500 * ONE);
    s.end();
}

// === Splits / rounding ===

#[test]
fun exact_split() {
    let mut s = setup();
    expense(&mut s, CAROL, CAROL, 100, abc(), vector[50, 30, 20]);
    check(&mut s, ALICE, true, 50);
    check(&mut s, BOB, true, 30);
    check(&mut s, CAROL, false, 80);
    s.end();
}

#[test]
fun payer_not_participant_and_record_on_behalf() {
    let mut s = setup();
    expense(&mut s, CAROL, ALICE, 100, vector[BOB, CAROL], vector[]);
    check(&mut s, ALICE, false, 100);
    check(&mut s, BOB, true, 50);
    check(&mut s, CAROL, true, 50);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (rec, payer, amt, inval, pending) = gl::expense_info(&g, 0);
    assert!(rec == CAROL && payer == ALICE && amt == 100 && !inval && !pending);
    ts::return_shared(g);
    s.end();
}

#[test]
fun equal_split_remainder_goes_to_first_participants() {
    assert!(gl::equal_shares(100, 3) == vector[34, 33, 33]);
    assert!(gl::equal_shares(101, 3) == vector[34, 34, 33]);
    assert!(gl::equal_shares(3, 3) == vector[1, 1, 1]);
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, vector[BOB, CAROL, ALICE], vector[]);
    check(&mut s, BOB, true, 34);
    check(&mut s, CAROL, true, 33);
    check(&mut s, ALICE, false, 67);
    s.end();
}

#[test]
fun rounding_dust_is_conserved() {
    let mut s = setup();
    let mut i = 0;
    while (i < 10) {
        expense(&mut s, ALICE, ALICE, 1_000_001 + i, abc(), vector[]);
        i = i + 1;
    };
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::check_invariant_for_testing(&g));
    assert!(gl::total_credit(&g) == gl::total_debt(&g));
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EAmountTooSmall)]
fun equal_split_amount_below_participant_count() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 2, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EShareSumMismatch)]
fun exact_shares_must_sum_to_amount() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, abc(), vector[50, 30, 19]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EShareLengthMismatch)]
fun exact_shares_length_mismatch() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, abc(), vector[50, 50]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun exact_share_zero_rejected() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, abc(), vector[100, 0, 0]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun zero_expense_rejected() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 0, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EDuplicateParticipant)]
fun duplicate_participant_rejected() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, vector[BOB, CAROL, BOB], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EBadParticipantCount)]
fun empty_participants_rejected() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, vector[], vector[]);
    abort 0
}

// === Access control ===

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_record_expense() {
    let mut s = setup();
    expense(&mut s, EVE, ALICE, 100, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EPayerNotMember)]
fun payer_must_be_member() {
    let mut s = setup();
    expense(&mut s, ALICE, EVE, 100, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EParticipantNotMember)]
fun participant_must_be_member() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, vector[ALICE, EVE], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_deposit() {
    let mut s = setup();
    deposit(&mut s, EVE, 10);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_request_withdrawal() {
    let mut s = setup();
    request(&mut s, EVE, 10);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_vote() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    approve(&mut s, EVE, pid);
    abort 0
}

// === Deposits (incl. prepay) ===

#[test]
fun partial_deposit_reduces_debt() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 40);
    check(&mut s, BOB, true, 60);
    check_pool(&mut s, 40);
    s.end();
}

#[test]
/// Overpaying is a prepayment: net goes positive, and a later expense consumes it.
fun overpay_becomes_credit_then_consumed() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]); // BOB -100
    deposit(&mut s, BOB, 150);
    check(&mut s, BOB, false, 50);
    check_pool(&mut s, 150);
    // A later expense paid by CAROL eats into BOB's prepaid credit.
    expense(&mut s, CAROL, CAROL, 90, abc(), vector[]); // BOB +50 -30 = +20
    check(&mut s, BOB, false, 20);
    check(&mut s, CAROL, true, 40);
    check(&mut s, ALICE, false, 170);
    s.end();
}

#[test]
/// Pure prepay with no expenses, then withdrawing it back via majority.
fun prepay_then_withdraw() {
    let mut s = setup();
    deposit(&mut s, BOB, 100 * ONE);
    check(&mut s, BOB, false, 100 * ONE);
    let pid = request(&mut s, BOB, 100 * ONE);
    approve(&mut s, CAROL, pid);
    exec_withdraw(&mut s, BOB, pid, 100 * ONE);
    check(&mut s, BOB, false, 0);
    check_pool(&mut s, 0);
    s.end();
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun zero_deposit_rejected() {
    let mut s = setup();
    deposit(&mut s, BOB, 0);
    abort 0
}

// === Withdrawal requests ===

#[test]
/// Full lifecycle: dinner + taxi, settle, majority-approved withdrawals.
fun settlement_with_majority_withdrawals() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 90 * ONE, abc(), vector[]);
    deposit(&mut s, BOB, 140 * ONE);
    // ALICE asks for 140 (all that is in the pool); BOB approves -> 2/3.
    let p1 = request(&mut s, ALICE, 140 * ONE);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        assert!(!gl::has_majority(&g, p1));
        assert!(gl::withdrawable(&g, ALICE) == 140 * ONE);
        ts::return_shared(g);
    };
    approve(&mut s, BOB, p1);
    exec_withdraw(&mut s, ALICE, p1, 140 * ONE);
    check(&mut s, ALICE, false, 230 * ONE);
    deposit(&mut s, CAROL, 230 * ONE);
    let p2 = request(&mut s, ALICE, 230 * ONE);
    approve(&mut s, CAROL, p2);
    exec_withdraw(&mut s, ALICE, p2, 230 * ONE);
    check(&mut s, ALICE, false, 0);
    check(&mut s, BOB, false, 0);
    check(&mut s, CAROL, false, 0);
    check_pool(&mut s, 0);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        assert!(gl::total_deposited(&g) == 370 * (ONE as u128));
        assert!(gl::total_withdrawn(&g) == 370 * (ONE as u128));
        assert!(gl::open_proposals(&g).is_empty());
        ts::return_shared(g);
    };
    let c1 = s.take_from_sender<Coin<USDC>>();
    let c2 = s.take_from_sender<Coin<USDC>>();
    assert!(c1.value() + c2.value() == 370 * ONE);
    s.return_to_sender(c1);
    s.return_to_sender(c2);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
fun withdrawal_without_majority_fails() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    let pid = request(&mut s, ALICE, 100);
    exec_withdraw(&mut s, ALICE, pid, 100); // only 1 of 3
    abort 0
}

#[test, expected_failure(abort_code = gl::EWithdrawExceedsCredit)]
fun withdrawal_request_above_credit_rejected() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    request(&mut s, ALICE, 201);
    abort 0
}

#[test, expected_failure(abort_code = gl::EWithdrawExceedsCredit)]
fun debtor_cannot_request_withdrawal() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    request(&mut s, BOB, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::EWithdrawExceedsCredit)]
/// Credit shrinks between approval and execution (expense edited) -> re-check fails.
fun withdrawal_rechecks_credit_at_execution() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 300, abc(), vector[]); // ALICE +200
    deposit(&mut s, BOB, 100);
    deposit(&mut s, CAROL, 100);
    let pid = request(&mut s, ALICE, 200);
    approve(&mut s, BOB, pid);
    edit(&mut s, ALICE, e, ALICE, 150, abc(), vector[]); // ALICE credit now 100 < 200
    exec_withdraw(&mut s, ALICE, pid, 200);
    abort 0
}

#[test, expected_failure(abort_code = gl::EInsufficientPool)]
fun withdrawal_rechecks_pool_at_execution() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 30);
    let pid = request(&mut s, ALICE, 31); // credit 200 ok, pool only 30
    approve(&mut s, CAROL, pid);
    exec_withdraw(&mut s, ALICE, pid, 31);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotProposer)]
fun only_requester_executes_withdrawal() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    let pid = request(&mut s, ALICE, 100);
    approve(&mut s, BOB, pid);
    exec_withdraw(&mut s, BOB, pid, 100);
    abort 0
}

#[test, expected_failure(abort_code = gl::EAlreadyApproved)]
fun cannot_vote_twice() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    approve(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoSuchProposal)]
fun cancelled_request_cannot_execute() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    approve(&mut s, BOB, pid);
    cancel(&mut s, ALICE, pid);
    exec_withdraw(&mut s, ALICE, pid, 10);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotProposer)]
fun only_proposer_can_cancel() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    cancel(&mut s, BOB, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EWrongProposalKind)]
fun cannot_execute_withdrawal_as_invalidation() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    approve(&mut s, BOB, pid);
    exec_inval(&mut s, ALICE, pid);
    abort 0
}

// === Invalidation by majority ===

#[test]
fun invalidation_by_majority_reverses_exactly() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    let bad = expense(&mut s, BOB, BOB, 1000, abc(), vector[]); // dust split 334/333/333
    expense(&mut s, CAROL, CAROL, 90 * ONE, abc(), vector[]);
    let pid = propose_inval(&mut s, CAROL, bad);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let (_, _, _, _, pending) = gl::expense_info(&g, bad);
        assert!(pending);
        ts::return_shared(g);
    };
    approve(&mut s, ALICE, pid);
    exec_inval(&mut s, EVE, pid); // anyone may execute
    // Equivalent to only the dinner + taxi.
    check(&mut s, ALICE, false, 370 * ONE);
    check(&mut s, BOB, true, 230 * ONE);
    check(&mut s, CAROL, true, 140 * ONE);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (_, _, _, inval, pending) = gl::expense_info(&g, bad);
    assert!(inval && !pending);
    assert!(gl::open_proposals(&g).is_empty());
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
fun invalidation_without_majority_fails() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    exec_inval(&mut s, BOB, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EExpenseInvalidated)]
fun expense_invalidated_only_once() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, BOB, pid);
    propose_inval(&mut s, BOB, 0);
    abort 0
}

#[test, expected_failure(abort_code = gl::EChangePending)]
fun one_open_invalidation_per_expense() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    propose_inval(&mut s, BOB, 0);
    propose_inval(&mut s, CAROL, 0);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoSuchExpense)]
fun invalidate_unknown_expense() {
    let mut s = setup();
    propose_inval(&mut s, BOB, 7);
    abort 0
}

#[test]
/// Invalidation after settlement: ALICE's credit drops, BOB's prepaid deposit becomes credit.
fun invalidation_after_settlement_keeps_invariant() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    let pid = propose_inval(&mut s, BOB, 0);
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, BOB, pid);
    check(&mut s, ALICE, false, 0);
    check(&mut s, BOB, false, 100);
    check(&mut s, CAROL, false, 0);
    check_pool(&mut s, 100);
    s.end();
}

// === Edits ===

#[test]
/// Any member proposes, the majority approves, anyone executes: exact reversal + re-apply.
fun edit_by_majority_is_exact() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 90 * ONE, abc(), vector[]);
    // Dinner was really $300, paid by CAROL, split ALICE/BOB only. BOB proposes.
    let pid = propose_edit(&mut s, BOB, e, CAROL, 300 * ONE, vector[ALICE, BOB], vector[100 * ONE, 200 * ONE]);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let (payer, amt, parts, shares, _) = gl::proposal_edit(&g, pid);
        assert!(payer == CAROL && amt == 300 * ONE && parts == vector[ALICE, BOB]);
        assert!(shares == vector[100 * ONE, 200 * ONE]);
        let (_, _, _, _, pending) = gl::expense_info(&g, e);
        assert!(pending);
        ts::return_shared(g);
    };
    // Nothing changes until execution.
    check(&mut s, ALICE, false, 370 * ONE);
    approve(&mut s, CAROL, pid);
    exec_edit(&mut s, EVE, pid);
    // taxi: A -30, B +60, C -30; dinner': A -100, B -200, C +300
    check(&mut s, ALICE, true, 130 * ONE);
    check(&mut s, BOB, true, 140 * ONE);
    check(&mut s, CAROL, false, 270 * ONE);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (rec, payer, amt, _, pending) = gl::expense_info(&g, e);
    assert!(rec == ALICE && payer == CAROL && amt == 300 * ONE && !pending);
    let (parts, shares) = gl::expense_split(&g, e);
    assert!(parts == vector[ALICE, BOB] && shares == vector[100 * ONE, 200 * ONE]);
    assert!(gl::open_proposals(&g).is_empty());
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
/// The payer alone (even as recorder) cannot change the expense.
fun edit_without_majority_fails() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    exec_edit(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
fun edit_with_no_votes_fails() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    vote(&mut s, BOB, pid, false);
    exec_edit(&mut s, ALICE, pid);
    abort 0
}

#[test]
fun edit_rejected_by_no_votes() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    vote(&mut s, BOB, pid, false);
    vote(&mut s, CAROL, pid, false);
    reject(&mut s, EVE, pid);
    check(&mut s, ALICE, false, 60); // unchanged
    // The expense can be proposed for change again.
    propose_inval(&mut s, BOB, e);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_propose_edit() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_edit(&mut s, EVE, e, ALICE, 60, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EShareSumMismatch)]
fun invalid_edit_split_rejected_at_proposal() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_edit(&mut s, BOB, e, ALICE, 60, abc(), vector[10, 10, 10]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EParticipantNotMember)]
fun edit_split_with_non_member_rejected_at_proposal() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_edit(&mut s, BOB, e, ALICE, 60, vector[ALICE, EVE], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoSuchExpense)]
fun edit_unknown_expense() {
    let mut s = setup();
    propose_edit(&mut s, BOB, 9, ALICE, 60, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EExpenseInvalidated)]
fun edit_invalidated_expense_rejected() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, BOB, pid);
    propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EChangePending)]
fun edit_blocked_during_invalidation_vote() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_inval(&mut s, BOB, e);
    propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EChangePending)]
fun invalidation_blocked_during_edit_vote() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    propose_inval(&mut s, BOB, e);
    abort 0
}

#[test, expected_failure(abort_code = gl::EChangePending)]
fun one_open_edit_per_expense() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    propose_edit(&mut s, BOB, e, ALICE, 30, abc(), vector[]);
    abort 0
}

#[test]
fun cancel_invalidation_unblocks_edit() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    cancel(&mut s, BOB, pid);
    edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    check(&mut s, ALICE, false, 40);
    s.end();
}

#[test, expected_failure(abort_code = gl::EProposalExpired)]
fun expired_edit_cannot_execute() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    approve(&mut s, BOB, pid);
    advance_epochs(&mut s, 30);
    exec_edit(&mut s, ALICE, pid);
    abort 0
}

#[test]
fun expired_edit_closed_unblocks_expense() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    advance_epochs(&mut s, 30);
    s.next_tx(EVE);
    {
        let mut g = s.take_shared<Group<USDC>>();
        gl::close_expired(&mut g, pid, s.ctx());
        ts::return_shared(g);
    };
    edit(&mut s, BOB, e, ALICE, 30, abc(), vector[]);
    check(&mut s, ALICE, false, 20);
    s.end();
}

#[test, expected_failure(abort_code = gl::EPartyLeft)]
/// An original party settles and leaves after the proposal: execution fails.
fun old_party_leaves_before_edit_executes() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 100, vector[ALICE, BOB], vector[]);
    let pid = propose_edit(&mut s, CAROL, e, ALICE, 100, vector[ALICE, CAROL], vector[]);
    deposit(&mut s, BOB, 50);
    leave(&mut s, BOB);
    approve(&mut s, ALICE, pid); // 2 of 2
    exec_edit(&mut s, EVE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EPartyLeft)]
/// A new party named in the edit leaves (and even rejoins) before execution.
fun new_party_rejoins_before_edit_executes() {
    let mut s = setup();
    invite_and_join(&mut s, ALICE, DAVE);
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, ALICE, e, ALICE, 80, vector[ALICE, BOB, CAROL, DAVE], vector[]);
    leave(&mut s, DAVE);
    invite_and_join(&mut s, BOB, DAVE);
    approve(&mut s, BOB, pid);
    approve(&mut s, CAROL, pid);
    exec_edit(&mut s, EVE, pid);
    abort 0
}

#[test]
fun edit_proposer_leaving_closes_proposal() {
    let mut s = setup();
    invite_and_join(&mut s, ALICE, DAVE);
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_edit(&mut s, DAVE, e, ALICE, 60, abc(), vector[]);
    leave(&mut s, DAVE);
    assert!(!is_open(&mut s, pid));
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (_, _, _, _, pending) = gl::expense_info(&g, e);
    assert!(!pending);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EWrongProposalKind)]
fun cannot_execute_invalidation_as_edit() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    approve(&mut s, CAROL, pid);
    exec_edit(&mut s, BOB, pid);
    abort 0
}

// === Invites / joins ===

#[test]
/// DAVE joins after the dinner via an invite minted by a non-organizer:
/// he starts at 0, prior nets are untouched, and majority becomes 3 of 4.
fun invite_join_mid_stream() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 600, abc(), vector[]);
    invite_and_join(&mut s, BOB, DAVE);
    check(&mut s, DAVE, false, 0);
    check(&mut s, ALICE, false, 400);
    expense(&mut s, DAVE, DAVE, 400, vector[ALICE, BOB, CAROL, DAVE], vector[]);
    check(&mut s, DAVE, false, 300);
    check(&mut s, BOB, true, 300);
    // The invite was consumed.
    s.next_tx(DAVE);
    assert!(!ts::has_most_recent_for_sender<Invite>(&s));
    // Majority is now 3 of 4.
    let pid = propose_inval(&mut s, DAVE, 0);
    approve(&mut s, BOB, pid);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        assert!(gl::member_count(&g) == 4 && !gl::has_majority(&g, pid));
        ts::return_shared(g);
    };
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, DAVE, pid);
    check(&mut s, ALICE, true, 100);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_create_invite() {
    let mut s = setup();
    s.next_tx(EVE);
    let g = s.take_shared<Group<USDC>>();
    let inv = gl::create_invite(&g, option::none(), s.ctx());
    transfer::public_transfer(inv, EVE);
    abort 0
}

#[test, expected_failure(abort_code = gl::EAlreadyMember)]
fun member_cannot_join_again() {
    let mut s = setup();
    invite_and_join(&mut s, ALICE, BOB);
    abort 0
}

#[test, expected_failure(abort_code = gl::EInviteExpired)]
fun expired_invite_rejected() {
    let mut s = setup();
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let inv = gl::create_invite(&g, option::some(0), s.ctx());
        transfer::public_transfer(inv, DAVE);
        ts::return_shared(g);
    };
    s.next_epoch(ALICE);
    s.next_tx(DAVE);
    let mut g = s.take_shared<Group<USDC>>();
    let inv = s.take_from_sender<Invite>();
    gl::join(&mut g, inv, s.ctx());
    abort 0
}

#[test, expected_failure(abort_code = gl::EWrongGroup)]
fun invite_bound_to_its_group() {
    let mut s = setup();
    s.next_tx(ALICE);
    let g1 = s.take_shared<Group<USDC>>();
    let id1 = object::id(&g1);
    let inv = gl::create_invite(&g1, option::none(), s.ctx());
    transfer::public_transfer(inv, DAVE);
    ts::return_shared(g1);
    // A second, unrelated group.
    gl::create_group<USDC>(string::utf8(b"other"), vector[], s.ctx());
    s.next_tx(DAVE);
    let id2 = ts::most_recent_id_shared<Group<USDC>>().destroy_some();
    assert!(id1 != id2);
    let mut g2 = s.take_shared_by_id<Group<USDC>>(id2);
    let inv = s.take_from_sender<Invite>();
    gl::join(&mut g2, inv, s.ctx());
    abort 0
}

// === Leaving ===

#[test]
fun leave_at_zero_after_settlement() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    leave(&mut s, BOB);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(!gl::is_member(&g, BOB));
    assert!(gl::members(&g) == vector[ALICE, CAROL]);
    assert!(gl::check_invariant_for_testing(&g));
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENonZeroNet)]
fun cannot_leave_with_debt() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    leave(&mut s, BOB);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENonZeroNet)]
fun cannot_leave_with_credit() {
    let mut s = setup();
    deposit(&mut s, BOB, 1);
    leave(&mut s, BOB);
    abort 0
}

#[test, expected_failure(abort_code = gl::ELastMember)]
fun last_member_cannot_leave() {
    let mut s = ts::begin(ALICE);
    gl::create_group<USDC>(string::utf8(b"solo"), vector[], s.ctx());
    leave(&mut s, ALICE);
    abort 0
}

#[test]
/// Leaving drops the leaver's votes and closes their proposals.
fun leave_drops_votes_and_proposals() {
    let mut s = setup();
    invite_and_join(&mut s, ALICE, DAVE);
    let e = expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    let wr = request(&mut s, ALICE, 100);
    approve(&mut s, DAVE, wr);
    let inv = propose_inval(&mut s, DAVE, e);
    let ar = propose_archive(&mut s, BOB);
    vote(&mut s, DAVE, ar, false);
    leave(&mut s, DAVE);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (_, _, _, _, yes, no, _) = gl::proposal_info(&g, wr);
    assert!(yes == vector[ALICE] && no == vector[]);
    assert!(gl::open_proposals(&g) == vector[wr, ar]);
    let (_, _, _, _, _, no, _) = gl::proposal_info(&g, ar);
    assert!(no == vector[]);
    let (_, _, _, _, pending) = gl::expense_info(&g, e);
    assert!(!pending);
    ts::return_shared(g);
    // DAVE's invalidation proposal is gone.
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(!gl::open_proposals(&g).contains(&inv));
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EPartyLeft)]
fun cannot_invalidate_expense_of_departed_member() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 100, vector[ALICE, BOB], vector[]);
    deposit(&mut s, BOB, 50);
    leave(&mut s, BOB);
    let pid = propose_inval(&mut s, CAROL, e);
    approve(&mut s, ALICE, pid);
    exec_inval(&mut s, CAROL, pid);
    abort 0
}

// === Overflow ===

#[test]
fun max_amount_expense_ok() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, MAX, vector[BOB], vector[]);
    check(&mut s, ALICE, false, MAX);
    check(&mut s, BOB, true, MAX);
    s.end();
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun credit_overflow_aborts() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, MAX, vector[BOB], vector[]);
    expense(&mut s, ALICE, ALICE, 1, vector[CAROL], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun debt_overflow_aborts() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, MAX, vector[BOB], vector[]);
    expense(&mut s, CAROL, CAROL, 1, vector[BOB], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun prepay_overflow_aborts() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, MAX, vector[BOB], vector[]);
    deposit(&mut s, ALICE, 1);
    abort 0
}

#[test]
fun payer_participant_near_max_no_spurious_overflow() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, MAX - 10, vector[BOB], vector[]);
    expense(&mut s, ALICE, ALICE, 20, vector[ALICE, CAROL], vector[]);
    check(&mut s, ALICE, false, MAX);
    check(&mut s, CAROL, true, 10);
    s.end();
}

// === Net helper math ===

#[test]
fun net_math() {
    let z = gl::net_new(false, 0);
    let a = gl::net_add(z, 5);
    assert!(!gl::net_is_negative(&a) && gl::net_magnitude(&a) == 5);
    let b = gl::net_sub(a, 8);
    assert!(gl::net_is_negative(&b) && gl::net_magnitude(&b) == 3);
    let c = gl::net_add(b, 3);
    assert!(!gl::net_is_negative(&c) && gl::net_magnitude(&c) == 0);
    let e = gl::net_add(gl::net_new(true, 4), 10);
    assert!(!gl::net_is_negative(&e) && gl::net_magnitude(&e) == 6);
    let f = gl::net_sub(gl::net_new(false, 4), 4);
    assert!(!gl::net_is_negative(&f) && gl::net_magnitude(&f) == 0);
    assert!(!gl::net_is_negative(&gl::net_new(true, 0)));
    let h = gl::net_sub(gl::net_new(true, 1), MAX - 1);
    assert!(gl::net_is_negative(&h) && gl::net_magnitude(&h) == MAX);
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun net_add_overflow() {
    gl::net_add(gl::net_new(false, MAX), 1);
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun net_sub_overflow() {
    gl::net_sub(gl::net_new(true, MAX), 1);
}

// === Yes / no votes ===

#[test]
fun change_and_retract_votes() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    vote(&mut s, CAROL, pid, false);
    vote(&mut s, CAROL, pid, true); // change no -> yes
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let (_, _, _, _, yes, no, _) = gl::proposal_info(&g, pid);
        assert!(yes == vector[BOB, CAROL] && no == vector[]);
        assert!(gl::has_majority(&g, pid));
        ts::return_shared(g);
    };
    retract(&mut s, CAROL, pid);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let (_, _, _, _, yes, no, _) = gl::proposal_info(&g, pid);
        assert!(yes == vector[BOB] && no == vector[]);
        assert!(!gl::has_majority(&g, pid));
        ts::return_shared(g);
    };
    // The proposer may also switch to no.
    vote(&mut s, BOB, pid, false);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let (_, _, _, _, yes, no, _) = gl::proposal_info(&g, pid);
    assert!(yes == vector[] && no == vector[BOB]);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENoVote)]
fun retract_without_vote_fails() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    retract(&mut s, CAROL, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EAlreadyApproved)]
fun same_no_vote_twice_fails() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    vote(&mut s, CAROL, pid, false);
    vote(&mut s, CAROL, pid, false);
    abort 0
}

#[test]
fun no_votes_reject_proposal() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    vote(&mut s, ALICE, pid, false);
    vote(&mut s, CAROL, pid, false); // 2 * 2 >= 3
    reject(&mut s, EVE, pid); // anyone may close it
    assert!(!is_open(&mut s, pid));
    // Rejection clears the pending flag: edit works again.
    edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    check(&mut s, ALICE, false, 40);
    s.end();
}

#[test]
/// In a 4-member group a 2-2 tie is a rejection.
fun tie_is_rejection_in_even_group() {
    let mut s = setup();
    invite_and_join(&mut s, ALICE, DAVE);
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    approve(&mut s, BOB, pid);
    vote(&mut s, CAROL, pid, false);
    vote(&mut s, DAVE, pid, false);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        assert!(!gl::has_majority(&g, pid) && gl::is_rejected(&g, pid));
        ts::return_shared(g);
    };
    reject(&mut s, ALICE, pid);
    assert!(!is_open(&mut s, pid));
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotRejected)]
fun reject_requires_enough_no_votes() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    vote(&mut s, CAROL, pid, false); // 1 * 2 < 3
    reject(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
/// No votes don't count toward the yes majority.
fun no_votes_do_not_pass() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    vote(&mut s, CAROL, pid, false);
    exec_inval(&mut s, BOB, pid);
    abort 0
}

// === Expiry ===

#[test]
fun proposal_still_valid_before_expiry() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    advance_epochs(&mut s, gl::proposal_ttl_epochs() - 1);
    approve(&mut s, BOB, pid);
    exec_withdraw(&mut s, ALICE, pid, 10);
    s.end();
}

#[test, expected_failure(abort_code = gl::EProposalExpired)]
fun expired_proposal_cannot_execute() {
    let mut s = setup();
    deposit(&mut s, ALICE, 10);
    let pid = request(&mut s, ALICE, 10);
    approve(&mut s, BOB, pid);
    advance_epochs(&mut s, 30);
    exec_withdraw(&mut s, ALICE, pid, 10);
    abort 0
}

#[test, expected_failure(abort_code = gl::EProposalExpired)]
fun expired_proposal_cannot_be_voted() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    advance_epochs(&mut s, 30);
    approve(&mut s, CAROL, pid);
    abort 0
}

#[test]
fun anyone_closes_expired_proposal() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let (_, _, _, _, _, _, expires) = gl::proposal_info(&g, pid);
        assert!(expires == 30);
        ts::return_shared(g);
    };
    advance_epochs(&mut s, 30);
    s.next_tx(EVE);
    {
        let mut g = s.take_shared<Group<USDC>>();
        gl::close_expired(&mut g, pid, s.ctx());
        ts::return_shared(g);
    };
    assert!(!is_open(&mut s, pid));
    // The expense is editable again.
    edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotExpired)]
fun cannot_close_unexpired_proposal() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, 0);
    advance_epochs(&mut s, 29);
    s.next_tx(EVE);
    let mut g = s.take_shared<Group<USDC>>();
    gl::close_expired(&mut g, pid, s.ctx());
    abort 0
}

// === Rejoin lock ===

/// BOB is in expense 0, settles, leaves, then rejoins through an invite.
fun rejoin_setup(): Scenario {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 100, vector[ALICE, BOB], vector[]);
    deposit(&mut s, BOB, 50);
    leave(&mut s, BOB);
    invite_and_join(&mut s, CAROL, BOB);
    check(&mut s, BOB, false, 0);
    s
}

#[test, expected_failure(abort_code = gl::EPartyLeft)]
fun rejoined_member_old_expense_not_invalidatable() {
    let mut s = rejoin_setup();
    let pid = propose_inval(&mut s, CAROL, 0);
    approve(&mut s, ALICE, pid);
    exec_inval(&mut s, CAROL, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EPartyLeft)]
fun rejoined_member_old_expense_not_editable() {
    let mut s = rejoin_setup();
    edit(&mut s, ALICE, 0, ALICE, 50, vector[ALICE, BOB], vector[]);
    abort 0
}

#[test]
fun rejoined_member_new_expenses_unlocked() {
    let mut s = rejoin_setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    edit(&mut s, ALICE, e, ALICE, 60, abc(), vector[]);
    let pid = propose_inval(&mut s, BOB, e);
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, BOB, pid);
    check(&mut s, ALICE, false, 50); // only expense 0 remains (+50)
    check(&mut s, BOB, false, 0);
    s.end();
}

#[test]
/// Editing an expense to include a newer member re-snapshots its membership,
/// so it stays invalidatable.
fun edit_resnapshots_membership() {
    let mut s = setup();
    let e = expense(&mut s, ALICE, ALICE, 90, abc(), vector[]);
    invite_and_join(&mut s, ALICE, DAVE);
    let ep = propose_edit(&mut s, ALICE, e, ALICE, 80, vector[ALICE, BOB, CAROL, DAVE], vector[]);
    approve(&mut s, BOB, ep);
    approve(&mut s, CAROL, ep); // 3 of 4
    exec_edit(&mut s, EVE, ep);
    check(&mut s, DAVE, true, 20);
    let pid = propose_inval(&mut s, DAVE, e);
    approve(&mut s, BOB, pid);
    approve(&mut s, CAROL, pid);
    exec_inval(&mut s, DAVE, pid);
    check(&mut s, DAVE, false, 0);
    check(&mut s, ALICE, false, 0);
    s.end();
}

// === Archive ===

/// Dinner, full settlement, everyone at 0 with an empty pool.
fun settled_setup(): Scenario {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    deposit(&mut s, CAROL, 100);
    let w = request(&mut s, ALICE, 200);
    approve(&mut s, BOB, w);
    exec_withdraw(&mut s, ALICE, w, 200);
    s
}

fun archive_settled(): Scenario {
    let mut s = settled_setup();
    let pid = propose_archive(&mut s, CAROL);
    approve(&mut s, BOB, pid);
    exec_archive(&mut s, EVE, pid);
    s
}

#[test]
fun archive_settled_group() {
    let mut s = settled_setup();
    // An unrelated open edit proposal is closed by the archive.
    let other = propose_edit(&mut s, ALICE, 0, ALICE, 30, abc(), vector[]);
    let pid = propose_archive(&mut s, CAROL);
    approve(&mut s, BOB, pid);
    exec_archive(&mut s, EVE, pid);
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::is_archived(&g));
    assert!(gl::open_proposals(&g).is_empty());
    assert!(!gl::open_proposals(&g).contains(&other));
    // Views still work.
    assert!(gl::members(&g) == abc());
    assert!(gl::credit_of(&g, ALICE) == 0 && gl::pool_balance(&g) == 0);
    let (_, _, _, inval, pending) = gl::expense_info(&g, 0);
    assert!(!inval && !pending);
    assert!(gl::check_invariant_for_testing(&g));
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENonZeroNets)]
fun archive_fails_with_nonzero_nets() {
    let mut s = setup();
    expense(&mut s, ALICE, ALICE, 300, abc(), vector[]);
    let pid = propose_archive(&mut s, ALICE);
    approve(&mut s, BOB, pid);
    exec_archive(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EPoolNotEmpty)]
fun archive_fails_with_nonzero_pool() {
    let mut s = setup();
    deposit(&mut s, BOB, 5); // prepaid credit sits in the pool
    let pid = propose_archive(&mut s, ALICE);
    approve(&mut s, CAROL, pid);
    exec_archive(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoMajority)]
fun archive_fails_without_majority() {
    let mut s = settled_setup();
    let pid = propose_archive(&mut s, ALICE);
    vote(&mut s, BOB, pid, false);
    exec_archive(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENonZeroNets)]
/// Approved while settled, but a new expense lands before execution.
fun archive_rechecks_at_execution() {
    let mut s = settled_setup();
    let pid = propose_archive(&mut s, ALICE);
    approve(&mut s, BOB, pid);
    expense(&mut s, CAROL, CAROL, 30, abc(), vector[]);
    exec_archive(&mut s, ALICE, pid);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_expense() {
    let mut s = archive_settled();
    expense(&mut s, ALICE, ALICE, 30, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_deposit() {
    let mut s = archive_settled();
    deposit(&mut s, BOB, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_edit() {
    let mut s = archive_settled();
    propose_edit(&mut s, ALICE, 0, ALICE, 30, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_proposals() {
    let mut s = archive_settled();
    propose_archive(&mut s, ALICE);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_withdrawal_request() {
    let mut s = archive_settled();
    request(&mut s, ALICE, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_invite() {
    let mut s = archive_settled();
    s.next_tx(ALICE);
    let g = s.take_shared<Group<USDC>>();
    let inv = gl::create_invite(&g, option::none(), s.ctx());
    transfer::public_transfer(inv, DAVE);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_join_with_old_invite() {
    let mut s = settled_setup();
    s.next_tx(ALICE);
    {
        let g = s.take_shared<Group<USDC>>();
        let inv = gl::create_invite(&g, option::none(), s.ctx());
        transfer::public_transfer(inv, DAVE);
        ts::return_shared(g);
    };
    let pid = propose_archive(&mut s, CAROL);
    approve(&mut s, BOB, pid);
    exec_archive(&mut s, EVE, pid);
    s.next_tx(DAVE);
    let mut g = s.take_shared<Group<USDC>>();
    let inv = s.take_from_sender<Invite>();
    gl::join(&mut g, inv, s.ctx());
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_leave() {
    let mut s = archive_settled();
    leave(&mut s, BOB);
    abort 0
}

#[test, expected_failure(abort_code = gl::EArchived)]
fun archived_rejects_organizer_handoff() {
    let mut s = archive_settled();
    s.next_tx(ALICE);
    let mut g = s.take_shared<Group<USDC>>();
    gl::transfer_organizer(&mut g, BOB, s.ctx());
    abort 0
}
