#[test_only]
module sui_group_ledger::group_ledger_tests;

use std::string;
use sui::coin::{Self, Coin};
use sui::test_scenario::{Self as ts, Scenario};
use sui_group_ledger::group_ledger::{Self as gl, Group};

/// Stand-in for USDC (6 decimals).
public struct USDC has drop {}

const ADMIN: address = @0xA;
const BOB: address = @0xB;
const CAROL: address = @0xC;
const DAVE: address = @0xD;
const EVE: address = @0xE; // never a member

const ONE: u64 = 1_000_000; // 1 USDC
const MAX: u64 = 18_446_744_073_709_551_615;

// === Helpers ===

/// ADMIN creates a group and adds BOB and CAROL.
fun setup(): Scenario {
    let mut s = ts::begin(ADMIN);
    gl::create_group<USDC>(string::utf8(b"trip"), s.ctx());
    s.next_tx(ADMIN);
    {
        let mut g = s.take_shared<Group<USDC>>();
        gl::add_member(&mut g, BOB, s.ctx());
        gl::add_member(&mut g, CAROL, s.ctx());
        ts::return_shared(g);
    };
    s
}

fun abc(): vector<address> { vector[ADMIN, BOB, CAROL] }

fun expense(s: &mut Scenario, sender: address, payer: address, amount: u64, parts: vector<address>, shares: vector<u64>) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    gl::add_expense(&mut g, payer, amount, parts, shares, string::utf8(b"x"), s.ctx());
    ts::return_shared(g);
}

fun deposit(s: &mut Scenario, sender: address, amount: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let c = coin::mint_for_testing<USDC>(amount, s.ctx());
    gl::deposit(&mut g, c, s.ctx());
    ts::return_shared(g);
}

fun withdraw(s: &mut Scenario, sender: address, amount: u64) {
    s.next_tx(sender);
    let mut g = s.take_shared<Group<USDC>>();
    let c = gl::withdraw(&mut g, amount, s.ctx());
    assert!(c.value() == amount);
    transfer::public_transfer(c, sender);
    ts::return_shared(g);
}

/// Assert signed net of `who` (negative flag + magnitude) and invariant.
fun check(s: &mut Scenario, who: address, negative: bool, mag: u64) {
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    let n = gl::net_of(&g, who);
    assert!(gl::net_is_negative(&n) == negative);
    assert!(gl::net_magnitude(&n) == mag);
    assert!(gl::check_invariant_for_testing(&g));
    ts::return_shared(g);
}

fun check_pool(s: &mut Scenario, amount: u64) {
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::pool_balance(&g) == amount);
    ts::return_shared(g);
}

// === Creation / membership ===

#[test]
fun create_group_sets_admin_and_members() {
    let mut s = setup();
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::admin(&g) == ADMIN);
    assert!(gl::name(&g) == string::utf8(b"trip"));
    assert!(gl::member_count(&g) == 3);
    assert!(gl::members(&g) == abc());
    assert!(gl::is_member(&g, BOB) && !gl::is_member(&g, EVE));
    assert!(gl::pool_balance(&g) == 0 && gl::expense_count(&g) == 0);
    assert!(gl::credit_of(&g, ADMIN) == 0 && gl::debt_of(&g, ADMIN) == 0);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::ENotAdmin)]
fun non_admin_cannot_add_member() {
    let mut s = setup();
    s.next_tx(BOB);
    let mut g = s.take_shared<Group<USDC>>();
    gl::add_member(&mut g, DAVE, s.ctx());
    abort 0
}

#[test, expected_failure(abort_code = gl::EAlreadyMember)]
fun cannot_add_member_twice() {
    let mut s = setup();
    s.next_tx(ADMIN);
    let mut g = s.take_shared<Group<USDC>>();
    gl::add_member(&mut g, BOB, s.ctx());
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun net_of_non_member_aborts() {
    let mut s = setup();
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    gl::net_of(&g, EVE);
    abort 0
}

// === Core scenarios requested by Tyler ===

#[test]
/// ADMIN pays a $600 dinner split equally among 3 -> +400 / -200 / -200.
fun dinner_600_equal_split() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 600 * ONE, abc(), vector[]);
    check(&mut s, ADMIN, false, 400 * ONE);
    check(&mut s, BOB, true, 200 * ONE);
    check(&mut s, CAROL, true, 200 * ONE);
    check_pool(&mut s, 0);
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::total_credit(&g) == 400 * (ONE as u128));
    assert!(gl::total_debt(&g) == 400 * (ONE as u128));
    assert!(gl::expense_count(&g) == 1);
    ts::return_shared(g);
    s.end();
}

#[test]
/// $600 dinner by ADMIN, then $90 taxi by BOB split 3 ways, before any
/// settlement: ADMIN +370, BOB -140, CAROL -230 (sum 0).
fun dinner_then_followup_by_other_payer() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 90 * ONE, abc(), vector[]);
    check(&mut s, ADMIN, false, 370 * ONE);
    check(&mut s, BOB, true, 140 * ONE);
    check(&mut s, CAROL, true, 230 * ONE);
    check_pool(&mut s, 0);
    s.end();
}

#[test]
/// A follow-up big enough to flip a debtor into a creditor.
fun followup_flips_sign() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 600 * ONE, abc(), vector[]);
    // BOB pays $900 hotel split 3 -> BOB: -200 + 900 - 300 = +400
    expense(&mut s, BOB, BOB, 900 * ONE, abc(), vector[]);
    check(&mut s, ADMIN, false, 100 * ONE);
    check(&mut s, BOB, false, 400 * ONE);
    check(&mut s, CAROL, true, 500 * ONE);
    s.end();
}

// === Splits / rounding ===

#[test]
fun exact_split() {
    let mut s = setup();
    // CAROL pays 100: ADMIN 50, BOB 30, CAROL 20
    expense(&mut s, CAROL, CAROL, 100, abc(), vector[50, 30, 20]);
    check(&mut s, ADMIN, true, 50);
    check(&mut s, BOB, true, 30);
    check(&mut s, CAROL, false, 80);
    s.end();
}

#[test]
/// Payer not in the split: they are credited the full amount.
fun payer_not_participant() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, vector[BOB, CAROL], vector[]);
    check(&mut s, ADMIN, false, 100);
    check(&mut s, BOB, true, 50);
    check(&mut s, CAROL, true, 50);
    s.end();
}

#[test]
/// Member records an expense paid by someone else.
fun record_on_behalf_of_payer() {
    let mut s = setup();
    expense(&mut s, CAROL, BOB, 60, abc(), vector[]);
    check(&mut s, BOB, false, 40);
    check(&mut s, ADMIN, true, 20);
    check(&mut s, CAROL, true, 20);
    s.end();
}

#[test]
fun equal_split_remainder_goes_to_first_participants() {
    assert!(gl::equal_shares(100, 3) == vector[34, 33, 33]);
    assert!(gl::equal_shares(101, 3) == vector[34, 34, 33]);
    assert!(gl::equal_shares(99, 3) == vector[33, 33, 33]);
    assert!(gl::equal_shares(3, 3) == vector[1, 1, 1]);
    assert!(gl::equal_shares(7, 1) == vector[7]);
    let mut s = setup();
    // 100 units / 3, order [BOB, CAROL, ADMIN] -> BOB gets the dust unit.
    expense(&mut s, ADMIN, ADMIN, 100, vector[BOB, CAROL, ADMIN], vector[]);
    check(&mut s, BOB, true, 34);
    check(&mut s, CAROL, true, 33);
    check(&mut s, ADMIN, false, 67);
    s.end();
}

#[test]
/// Dust never leaks: across many uneven splits nets still sum to 0.
fun rounding_dust_is_conserved() {
    let mut s = setup();
    let mut i = 0;
    while (i < 10) {
        expense(&mut s, ADMIN, ADMIN, 1_000_001 + i, abc(), vector[]);
        i = i + 1;
    };
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::check_invariant_for_testing(&g));
    assert!(gl::total_credit(&g) == gl::total_debt(&g));
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EAmountTooSmall)]
fun equal_split_amount_below_participant_count() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 2, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EShareSumMismatch)]
fun exact_shares_must_sum_to_amount() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, abc(), vector[50, 30, 19]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EShareLengthMismatch)]
fun exact_shares_length_mismatch() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, abc(), vector[50, 50]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun exact_share_zero_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, abc(), vector[100, 0, 0]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun zero_expense_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 0, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EDuplicateParticipant)]
fun duplicate_participant_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, vector[BOB, CAROL, BOB], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EBadParticipantCount)]
fun empty_participants_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, vector[], vector[]);
    abort 0
}

// === Access control ===

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_record_expense() {
    let mut s = setup();
    expense(&mut s, EVE, ADMIN, 100, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EPayerNotMember)]
fun payer_must_be_member() {
    let mut s = setup();
    expense(&mut s, ADMIN, EVE, 100, abc(), vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EParticipantNotMember)]
fun participant_must_be_member() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 100, vector[ADMIN, EVE], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_deposit() {
    let mut s = setup();
    deposit(&mut s, EVE, 10);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENotMember)]
fun non_member_cannot_withdraw() {
    let mut s = setup();
    withdraw(&mut s, EVE, 10);
    abort 0
}

// === Settlement ===

#[test]
/// Full lifecycle: dinner + taxi, partial and full settlement, pool ends at 0.
fun partial_then_full_settlement() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 600 * ONE, abc(), vector[]);
    expense(&mut s, BOB, BOB, 90 * ONE, abc(), vector[]);
    // BOB pays part of his 140 debt.
    deposit(&mut s, BOB, 40 * ONE);
    check(&mut s, BOB, true, 100 * ONE);
    check_pool(&mut s, 40 * ONE);
    // ADMIN withdraws what is available (40 of 370).
    s.next_tx(ADMIN);
    {
        let g = s.take_shared<Group<USDC>>();
        assert!(gl::withdrawable(&g, ADMIN) == 40 * ONE);
        assert!(gl::withdrawable(&g, BOB) == 0);
        ts::return_shared(g);
    };
    withdraw(&mut s, ADMIN, 40 * ONE);
    check(&mut s, ADMIN, false, 330 * ONE);
    check_pool(&mut s, 0);
    // Remaining debtors settle fully.
    deposit(&mut s, BOB, 100 * ONE);
    deposit(&mut s, CAROL, 230 * ONE);
    check(&mut s, BOB, false, 0);
    check(&mut s, CAROL, false, 0);
    check_pool(&mut s, 330 * ONE);
    // Creditor drains the rest with withdraw_max.
    s.next_tx(ADMIN);
    {
        let mut g = s.take_shared<Group<USDC>>();
        let c = gl::withdraw_max(&mut g, s.ctx());
        assert!(c.value() == 330 * ONE);
        transfer::public_transfer(c, ADMIN);
        assert!(gl::total_deposited(&g) == 370 * (ONE as u128));
        assert!(gl::total_withdrawn(&g) == 370 * (ONE as u128));
        ts::return_shared(g);
    };
    check(&mut s, ADMIN, false, 0);
    check_pool(&mut s, 0);
    // The creditor actually received the coins.
    s.next_tx(ADMIN);
    let c1 = s.take_from_sender<Coin<USDC>>();
    let c2 = s.take_from_sender<Coin<USDC>>();
    assert!(c1.value() + c2.value() == 370 * ONE);
    s.return_to_sender(c1);
    s.return_to_sender(c2);
    s.end();
}

#[test]
/// Expenses recorded between settlements keep accumulating correctly.
fun expense_after_partial_settlement() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]); // A+200 B-100 C-100
    deposit(&mut s, BOB, 100);                            // B 0, pool 100
    withdraw(&mut s, ADMIN, 60);                          // A+140, pool 40
    expense(&mut s, CAROL, CAROL, 60, vector[ADMIN, BOB], vector[]); // A+110 B-30 C-40
    check(&mut s, ADMIN, false, 110);
    check(&mut s, BOB, true, 30);
    // CAROL: -100 + 60 = -40
    check(&mut s, CAROL, true, 40);
    check_pool(&mut s, 40);
    s.end();
}

#[test]
/// Withdrawal is capped by the pool even when credit is larger.
fun withdrawable_is_min_of_credit_and_pool() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 30);
    s.next_tx(ADMIN);
    let g = s.take_shared<Group<USDC>>();
    assert!(gl::withdrawable(&g, ADMIN) == 30);
    ts::return_shared(g);
    s.end();
}

#[test, expected_failure(abort_code = gl::EInsufficientPool)]
fun withdraw_limited_by_pool_balance() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 30);
    withdraw(&mut s, ADMIN, 31);
    abort 0
}

#[test, expected_failure(abort_code = gl::EWithdrawExceedsCredit)]
fun withdraw_limited_by_credit() {
    let mut s = setup();
    // Two creditors; pool holds more than ADMIN is owed.
    expense(&mut s, ADMIN, ADMIN, 30, vector[CAROL], vector[]); // A+30 C-30
    expense(&mut s, BOB, BOB, 30, vector[CAROL], vector[]);     // B+30 C-60
    deposit(&mut s, CAROL, 60);
    withdraw(&mut s, ADMIN, 31);
    abort 0
}

#[test, expected_failure(abort_code = gl::EWithdrawExceedsCredit)]
fun debtor_cannot_withdraw() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    withdraw(&mut s, CAROL, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun zero_withdraw_rejected() {
    let mut s = setup();
    withdraw(&mut s, ADMIN, 0);
    abort 0
}

#[test, expected_failure(abort_code = gl::EDepositExceedsDebt)]
fun overpay_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 101);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoDebt)]
fun creditor_cannot_deposit() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, ADMIN, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::ENoDebt)]
fun settled_member_cannot_deposit_again() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 100);
    deposit(&mut s, BOB, 1);
    abort 0
}

#[test, expected_failure(abort_code = gl::EZeroAmount)]
fun zero_deposit_rejected() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 300, abc(), vector[]);
    deposit(&mut s, BOB, 0);
    abort 0
}

// === Joins ===

#[test]
/// DAVE joins after the dinner: starts at 0, prior nets untouched, and he
/// participates in later expenses normally.
fun join_mid_stream() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, 600, abc(), vector[]);
    deposit(&mut s, BOB, 50);
    s.next_tx(ADMIN);
    {
        let mut g = s.take_shared<Group<USDC>>();
        gl::add_member(&mut g, DAVE, s.ctx());
        ts::return_shared(g);
    };
    check(&mut s, DAVE, false, 0);
    check(&mut s, ADMIN, false, 400);
    check(&mut s, BOB, true, 150);
    // DAVE pays 400 split among all four.
    expense(&mut s, DAVE, DAVE, 400, vector[ADMIN, BOB, CAROL, DAVE], vector[]);
    check(&mut s, DAVE, false, 300);
    check(&mut s, ADMIN, false, 300);
    check(&mut s, BOB, true, 250);
    check(&mut s, CAROL, true, 300);
    check_pool(&mut s, 50);
    s.end();
}

// === Overflow ===

#[test]
fun max_amount_expense_ok() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, MAX, vector[BOB], vector[]);
    check(&mut s, ADMIN, false, MAX);
    check(&mut s, BOB, true, MAX);
    s.end();
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun credit_overflow_aborts() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, MAX, vector[BOB], vector[]);
    expense(&mut s, ADMIN, ADMIN, 1, vector[CAROL], vector[]);
    abort 0
}

#[test, expected_failure(abort_code = gl::EOverflow)]
fun debt_overflow_aborts() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, MAX, vector[BOB], vector[]);
    expense(&mut s, CAROL, CAROL, 1, vector[BOB], vector[]);
    abort 0
}

#[test]
/// Payer who is also a participant near the limit: debits are applied
/// first, so no spurious overflow.
fun payer_participant_near_max_no_spurious_overflow() {
    let mut s = setup();
    expense(&mut s, ADMIN, ADMIN, MAX - 10, vector[BOB], vector[]);
    // ADMIN +MAX-10; pays 20 split [ADMIN, CAROL]: -10 then +20 => MAX
    expense(&mut s, ADMIN, ADMIN, 20, vector[ADMIN, CAROL], vector[]);
    check(&mut s, ADMIN, false, MAX);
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
    assert!(!gl::net_is_negative(&c) && gl::net_magnitude(&c) == 0); // canonical zero
    let d = gl::net_sub(z, 0);
    assert!(!gl::net_is_negative(&d) && gl::net_magnitude(&d) == 0);
    let e = gl::net_add(gl::net_new(true, 4), 10);
    assert!(!gl::net_is_negative(&e) && gl::net_magnitude(&e) == 6);
    let f = gl::net_sub(gl::net_new(false, 4), 4);
    assert!(!gl::net_is_negative(&f) && gl::net_magnitude(&f) == 0);
    let g = gl::net_new(true, 0); // normalized
    assert!(!gl::net_is_negative(&g));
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
