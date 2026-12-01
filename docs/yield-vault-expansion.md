# Yield Vault: Expansion and Monetization Strategy

> **Status: NOT IMPLEMENTED. NOT PLANNED FOR DEPLOYMENT.**
>
> This is a design study, kept as a record of one possible way to monetize the
> ledger. There is no vault code in this repository and none is planned.
>
> **Why not:** the numbers don't work at any realistic scale. At about 4.4% APY
> with 75% of idle funds deployed, the protocol would earn roughly **$26k a
> year per $1M of idle group funds** (after funding the loss reserve). Against
> that sit an external audit of roughly $30k to $80k, ongoing monitoring and
> upgrade work, and real lender, liquidity and legal risk to members' money.
> Revenue only becomes meaningful with group balances in the many millions.
>
> The simpler alternative, if monetization is ever needed, is a small flat fee
> on deposits or withdrawals (see the README). It has no lending risk and needs
> no third-party integration.
>
> Research and figures are as of 2026-11-30 and will go stale. Re-verify
> everything (addresses, TVL, APYs, audits, incidents) before relying on it.

Context: `sui-group-ledger` v3 (`sources/group_ledger.move`, 884 lines).

---

## 0. One-paragraph summary

USDC that groups hold but aren't using gets lent to **Suilend's Main Market USDC reserve**. One shared `YieldVault` holds the position (cToken coins) for every group. Each group keeps a liquid buffer (target 25% of its principal, plus enough for any open withdrawal requests) and records how much it has deployed as a `deployed: u64` claim on the vault. The ledger invariant becomes `sum(nets) == liquid + deployed`, which is still exact and still checked after every state change. Yield is whatever the vault holds beyond its total principal claim, `vault_assets - total_principal`. Anyone can trigger a harvest. It always pays out to one treasury address set by a timelock. 20% of each harvest goes to a reserve fund until that fund hits its target, and harvest refuses to run if it would leave assets at or below principal. No function in the design sends principal anywhere except back into the group that owns it.

---

## 1. Research findings (sources cited inline)

### 1.1 Native USDC on Sui (Circle)
- Mainnet type: `0xdba34672e30cb065b1f93e3ab55318768fd6fef66c15942c9f7cb846e2f900e7::usdc::USDC`. Testnet: `0xa1ec7fc00a6f40db9693ad1415d0c193ad3906494428cf252621037bd7117e29::usdc::USDC`. 6 decimals. ([Circle contract addresses](https://developers.circle.com/stablecoins/usdc-contract-addresses), [Circle Sui quickstart](https://developers.circle.com/stablecoins/quickstart-setup-transfer-usdc-sui))
- Native since 2024-10-08. Wormhole `wUSDC` (`0x5d4b...::coin::COIN`) is a **different, bridged** asset. The vault must hard-pin the native type. ([Circle launch post](https://www.circle.com/blog/now-available-native-usdc-on-sui), [migration guide](https://www.circle.com/blog/sui-migration-guide))
- USDC on Sui is a **regulated currency** with `allow_global_pause = true`. Circle holds the deny capability and can block addresses or pause all USDC. ([circlefin/stablecoin-sui usdc.move](https://github.com/circlefin/stablecoin-sui/blob/master/packages/usdc/sources/usdc.move), [Sui regulated currencies](https://docs.sui.io/onchain-finance/fungible-tokens/regulated-tokens)) This is an issuer risk that exists today with or without a vault. The vault doesn't change it.
- CCTP on Sui is still V1 (TokenMessengerMinter `0x2aa6c5d5...b94e`). ([Circle CCTP Sui V1](https://developers.circle.com/cctp/v1/sui-packages)) This only matters for on-ramps, not the vault.

### 1.2 Sui lenders that support native USDC

| | **Suilend** (recommended) | **NAVI** | **Scallop** | Others |
|---|---|---|---|---|
| Lending TVL (DefiLlama, 2026-10-31) | $142.8M TVL, ~$212M deposits | $141.2M TVL, ~$205M deposits | $8.9M | Current Finance $55.5M (newer, isolated markets); AlphaLend/AlphaFi Lending **winding down** after ALPHA oracle bad debt (Sep 2026), so not an option |
| USDC supplied | ~$30.9M (dashboard figure from search, page itself paywalled) | ~$18.3M ([DefiLlama](https://defillama.com/yields/pool/0fddbf5d-ec14-4570-80d3-a70c85573d3e)) | ~$1.6M ([DefiLlama](https://defillama.com/yields/pool/ddf68725-6ced-4c27-90ca-c14752cd7218)) | |
| USDC supply APY (recent) | ~4.3-4.5% ([tide.ad](https://tide.ad/yield), [JewelSwap guide](https://www.jewelswap.io/blog/how-to-use-suilend)) | ~6.45% base, 30-day avg (DefiLlama) | n/a | |
| Receipt | `Coin<CToken<MAIN_POOL, USDC>>`, a normal coin, so it can be stored as a `Balance` inside our shared object | `AccountCap` object. The position is keyed to the cap's address. | `Coin<MarketCoin<USDC>>` (sCoin), a normal coin | |
| Supply | `lending_market::deposit_liquidity_and_mint_ctokens<P,T>(&mut LendingMarket<P>, reserve_idx, &Clock, Coin<T>, ctx): Coin<CToken<P,T>>` | `incentive_v3::deposit_with_account_cap<T>(clock, storage, pool, asset, coin, incentive_v2, incentive_v3, &AccountCap)` | `protocol::mint::mint<T>(&Version, &mut Market, Coin<T>, &Clock, ctx): Coin<MarketCoin<T>>` | |
| Redeem | `redeem_ctokens_and_withdraw_liquidity<P,T>(market, idx, clock, Coin<CToken>, Option<RateLimiterExemption>, ctx): Coin<T>` | `incentive_v3::withdraw_with_account_cap_v2`, which needs `PriceOracle` + `SuiSystemState` and returns `Balance<T>` | `protocol::redeem::redeem<T>(&Version, &mut Market, Coin<MarketCoin<T>>, &Clock, ctx): Coin<T>` | |
| Oracle needed to withdraw supply? | **No.** Redeem only compounds interest and checks the rate limiter (verified in source). | **Yes.** Withdraw runs through the health/oracle path, and NAVI rejects prices older than 15s, so every withdraw PTB needs a fresh price push. | No | |
| Withdrawal limits | Market-wide USD **outflow rate limiter**. Reserve `MIN_AVAILABLE_AMOUNT = 100`. Fails at 100% utilization. | Fails at 100% utilization | Daily outflow caps per pool. Fails at 100% utilization ("Pool liquidity not enough", error 81921). | |
| Audits | Zellic (Mar 2024), OtterSec (Mar 2024), **Certora formal verification (Feb 2026)** ([audit page](https://docs.suilend.fi/security/suilend-audit)) | OtterSec 2023/2024/2025 (2025 full audit: 2 highs, resolved), MoveBit 2025, Veridise oracle 2024, Salus pentest ([audit page](https://docs.naviprotocol.io/docs/protocol/security/audit-report)) | Zellic, OtterSec, MoveBit, Asymptotic | |
| Known incidents | None in DefiLlama's hacks DB. Main-pool bad debt has been covered from its insurance fund. Isolated pools may socialize losses. ([Suilend risks](https://docs.suilend.fi/security/risks)) | Lending not compromised by the Cetus hack (May 2025), but NAVI paused as a precaution ([coinfomania](https://coinfomania.com/navi-protocol-confirms-safety-post-cetus-breach-and-restores-borrowing/)). A Volo Vault (NAVI group) private-key compromise cost $3.5M (Apr 2026). | Apr 26 2026: 150k SUI (~$142k) drained from a **deprecated rewards (spool) contract** through a missing account/spool check. Core lending untouched, and Scallop covered the loss. ([Blockaid](https://blockaid.io/blog/how-blockaid-detected-a-smart-contract-exploit-on-scallop-in-real-time-and-prevented-loss-on-sui-ecosystem), [BlockSec](https://blocksec.com/blog/weekly-web3-security-roundup-2026-04-26)) | |
| Integration docs | [suilend/suilend](https://github.com/suilend/suilend), [SDK fns](https://cdn.jsdelivr.net/npm/@suilend/sdk@12.3.0/_generated/suilend/lending-market/functions.d.ts), [Aurora worked example](https://docs.intents.aurora.dev/intents-connect/developer-guides/sui/staking-usdc) | [AccountCap integration](https://docs.naviprotocol.io/docs/developer/contract-integration-with-navi/integration-with-account-cap) | [contract-integration.md](https://github.com/scallop-io/sui-lending-protocol/blob/main/contract-integration.md) | |

Ecosystem TVL context: [JewelSwap 2026 comparison](https://www.jewelswap.io/blog/sui-lending-protocols-compared). Sui lending is down about 80% from its July 2025 peak. Smaller pools mean a large withdrawal moves utilization faster, so our share of the reserve has to stay small (§3.4).

### 1.3 Suilend integration details (verified in source, `suilend/suilend` main)
- **Addresses (mainnet):** `LendingMarket<MAIN_POOL>` shared object `0x84030d26d85eaa7035084a057f2f11f701b7e2e4eda87551becbc7c97505ece1`. Type/original package `0xf95b06141ed4a174f239417323bde3f209b972f5930d8521ea38a52aff3a6ddf`. USDC `reserve_array_index = 7`. Latest call package: the Aurora docs cite v23 `0x4989dd9a...2645`, while the repo's `Published.toml` shows v20 `0x3d4353f3...c10f`. **Verify on chain at build time.** Never hardcode the index without checking it. Suilend asserts the coin type on every call, so a wrong index aborts rather than misroutes funds.
- **Rounding:** mint = `floor(liquidity * ctoken_supply / total_supply)`. Redeem = `floor(ctokens * ratio)`. Both round down against the depositor, so each round trip can lose about 1-2 micro-USDC. `reserve::ctoken_ratio()` is public. Call `lending_market::compound_interest` first so the reading is current.
- **Version gating:** every entry asserts `lending_market.version == CURRENT_VERSION` (currently 7). Our package links to one specific Suilend version. **When Suilend migrates the market version, our deploy and recall calls abort until we upgrade our dependency.** That turns a Suilend upgrade into a short liquidity outage for anything beyond the buffer. See §3.2 and §2.6.
- **Contract custody:** cTokens are ordinary `Coin`s, so the vault stores `Balance<CToken<MAIN_POOL, USDC>>` in a field. There's no wallet or owned object involved, and only our module's code can touch it.
- Licence: I found no LICENSE file in the repo root. Confirm before vendoring. Depending on the published on-chain package is normal practice either way.

---

## 2. Architecture

### 2.1 Shape: one shared vault, per-group claims
```
Group<USDC> (shared, existing)          YieldVault (shared, new, one per coin)
  pool: Balance<USDC>   (liquid)          ctokens: Balance<CToken<MAIN_POOL,USDC>>
  deployed: u64         (claim) ───────►  idle: Balance<USDC>        (rounding change, recall excess)
  nets...                                  reserve: Balance<USDC>     (loss reserve, protocol-funded)
                                           total_principal: u64       (= Σ group.deployed)
                                           config / state / treasury
```
- **Why one shared vault rather than one per group:** one position, one reserve, and one place for the rounding cushion. Per-group positions would duplicate the ~1-2 micro-USDC rounding loss and gas in every group and split up the reserve. The cost is contention, because every deploy or recall touches the vault object. But that only happens on rebalance and large withdrawals, not on expenses, votes, or deposits, so it's fine for this app.
- `Group` gets **one new field**, `deployed: u64`, plus three package-only hooks. The vault never edits nets. Groups never touch cTokens.
- Positions aren't attributed to members. Members' credits are claims on their group, and the group's `deployed` is a claim on the vault. The vault owes `total_principal`, and whatever it holds beyond that is yield.

### 2.2 Invariants

| # | Invariant | Checked where |
|---|---|---|
| I1 | `group.total_credit - group.total_debt == group.pool.value() + group.deployed` (the existing check plus `deployed`) | `assert_invariant` after every group mutation |
| I2 | `vault.total_principal == Σ group.deployed` | Maintained by construction. Only the hooks change `deployed`, and each does so in lockstep with `total_principal`. A test sums across groups. |
| I3 | **Healthy:** `assets(vault) >= total_principal`, where `assets = idle + floor(ctokens × ratio)` | Asserted at the end of every harvest. A breach flips the vault to Impaired (§4.2). |
| I4 | USDC leaves the vault only (a) into a `&mut Group` whose `deployed >= amount`, with `deployed -= amount`, or (b) to the treasury, capped at `assets − total_principal − cushion` | Structural. These are the only two code paths that produce `Balance<USDC>`. |
| I5 | The reserve only flows into vault assets (covering a shortfall), or to the treasury when it is above its target **and** I3 holds | Structural |

Because of I1, archiving needs no change. Nets all at zero and an empty pool force `deployed == 0`. `leave` doesn't move money, so it's unaffected too.

### 2.3 Buffer policy
Per group, measured against its **principal** `P = pool + deployed`:
- `target_liquid = max(P × buffer_bps, Σ open withdrawal-proposal amounts, MIN_LIQUID)`
  - Default `buffer_bps = 2500` (25%). Admin can set 10-50%, enforced in code.
  - Open withdrawal requests are public on chain. Withdrawals need a majority vote, so there's a natural lead time, and rebalancing to cover pending requests means most withdrawals never need a pull from the lender.
  - `MIN_LIQUID` defaults to 50 USDC so small groups stay fully liquid.
- **Hysteresis band:** deploy only if `pool > target × 1.4`, and recall if `pool < target × 0.6`. Moves under `MIN_MOVE` (25 USDC) are skipped to avoid gas and rounding dust.
- Groups with `P < 500 USDC` aren't deployed at all, since their yield is negligible and they'd just add risk.

### 2.4 Rebalancing triggers
`yield_vault::rebalance(vault, group, market, clock)` is **permissionless**. A protocol keeper calls it after deposits, after a withdrawal request opens, and on a schedule. The outcome is fully determined by on-chain state, so the worst anyone can do by calling it is force a move toward target. That costs them gas and costs us a little yield. They can't move funds anywhere new.
- Deploy direction: blocked when the vault is paused or impaired, and blocked past the deployment caps (§3.4).
- Recall direction: always allowed, including while paused. **Recall is never pausable.**

### 2.5 Serving a withdrawal when the buffer is short (same transaction)
New wrapper: `yield_vault::execute_withdrawal(vault, group, proposal_id, market, clock, ctx): Coin<USDC>`
1. Read the proposal amount `w` (new core view) and require `has_majority` and not expired. The core re-checks both anyway.
2. `short = w − pool`, if positive. Pay from `vault.idle` first, then redeem `ceil(short / ratio) + 1` cTokens. Return exactly `short` to the group with the `return_from_vault` hook, and keep any excess USDC from rounding in `vault.idle`, where it counts toward assets.
3. Call the existing `group_ledger::execute_withdrawal`, unchanged. It re-checks credit and the pool.

The existing core `execute_withdrawal` still works directly whenever the buffer covers the amount. If the lender can't pay (100% utilization, rate limiter, or a Suilend version bump), step 2 aborts and **the withdrawal waits. Nobody loses anything.** The proposal stays open until it expires, after which the member re-requests. The UI shows "available now" separately from the total.

### 2.6 Accounting: principal vs yield
- `total_principal` is pure bookkeeping in USDC units and never accrues interest.
- `assets_conservative = idle + floor(ctokens × ratio) − ROUNDING_MARGIN`, where `ROUNDING_MARGIN = 2 × (number of position ops since last harvest) + 10` micro-USDC, capped at a fixed maximum.
- `yield = max(0, assets_conservative − total_principal)`.
- `harvest` (§3.1) pays `yield` out, split between the reserve and the treasury, then re-measures and asserts `assets_after >= total_principal` (I3).
- Deposit-side rounding can leave the vault holding slightly less than it was handed. That is covered by a **seed cushion** of 10 USDC from the protocol at init, which is never harvestable, and by unharvested yield. Rounding never touches principal claims.

---

## 3. Capabilities and control

### 3.1 Harvest: no cap needed
`harvest(vault, market, clock, ctx)` is **permissionless**, and its destination is fixed to `vault.treasury`. That's less privilege than a `HarvestCap`, because a stolen key can't redirect funds or harvest early to a different address. If only the operator's keeper should trigger it, a `HarvestCap` gate adds about 5 lines.
- Split: `reserve_share_bps` of yield goes to `vault.reserve` until `reserve >= reserve_target_bps × total_principal`. Defaults are 20% and 2%. The remainder is redeemed and sent to the treasury with `transfer::public_transfer`.
- Aborts if the vault is Impaired or Paused, or if `yield < MIN_HARVEST` (5 USDC).

### 3.2 `AdminCap` (held by a multisig, see §3.5)
- Change parameters **only inside hard-coded bounds:** buffer 10-50%, reserve share 10-50%, reserve target 1-10%, deploy caps.
- Raising the deploy cap or changing the treasury address needs a **2-epoch timelock** (propose, then execute), so changes are public before they take effect. Lowering caps happens immediately.
- `unpause` and `clear_impaired`. The latter only when I3 holds again.
- Update the Suilend reserve index or market ID. This also needs the timelock, and every call still asserts the coin type.
- **Can't:** move principal, send the reserve anywhere, or change `total_principal` or any group's `deployed`.

### 3.3 `GuardianCap` (any number, can be a hot key or monitoring bot)
- `pause()`: stops new deployments and harvests. Recall and withdrawals keep working.
- `emergency_unwind(max_ctokens)`: redeems cTokens into `vault.idle`, in chunks to stay under the rate limiter. The funds stay owed to groups, and `rebalance` then sends them back. This is the "get out of the lender now" button.
- **Can't:** unpause, change parameters, or send funds anywhere except back into the vault.

### 3.4 Deployment caps (risk limits)
- `max_total_deployed`: start at **25,000 USDC** and raise it over time with the timelock.
- `max_reserve_share_bps`: our cTokens must stay at or below **5%** of the Suilend USDC reserve's total supply, read on chain at deploy time. That limits how much we can move utilization, and keeps our exit small relative to the rate-limiter window.
- Optional per-group ceiling: `max_deploy_bps` of a group's principal (75%, which already follows from the 25% buffer).

### 3.5 Upgrade policy
This is the honest weak point. Whoever holds the package `UpgradeCap` can in theory ship code that takes principal, so the "never takes principal" promise is only as strong as upgrade control.
- **At launch:** `compatible` policy, with the `UpgradeCap` wrapped in a **timelocked custom upgrade policy**. The operator publishes the new package digest, and it can't be authorized for N epochs (suggest 7). The cap itself is held by a **2-of-3 Sui native multisig** (three separate keys or devices).
- **After an external audit:** restrict to `only_dep_upgrades`. Our code then becomes frozen, but we can still re-link to new Suilend versions, which handles the version-gating outage in §1.3. If a Suilend change breaks the function signatures, the fallback is a new vault package plus a migration path, which is why the adapter is kept tiny.
- Alternative for maximum trust: make the core ledger immutable in its own package and put the vault in a separate upgradeable package. That needs public hooks gated by a capability the core gives out once, about 30 more lines. Worth considering, but more complex.

---

## 4. Risk and loss policy

### 4.1 Risk register

| Risk | Effect | Mitigation |
|---|---|---|
| Lender exploit or insolvency | Deployed principal impaired | Caps (§3.4), Guardian unwind, reserve fund, loss waterfall (§4.2). Suilend has an insurance fund with a record of covering main-pool bad debt, but that is not guaranteed. |
| Liquidity crunch (100% utilization, rate limiter) | Withdrawals beyond the buffer wait | 25% buffer plus pre-recall for open requests. Pending requests are visible. "Available now" shown in the UI. Withdrawals already take a vote, so a delay of hours fits the existing UX. |
| Suilend version bump | Deploy and recall abort until we re-link | Monitor Suilend upgrades. Keep a dependency-upgrade PR ready, and later use `only_dep_upgrades`. The buffer covers normal flow in the meantime. |
| cToken rounding | Micro-USDC losses per operation | Seed cushion, conservative valuation margin, `MIN_MOVE`, and an extra +1 cToken on redeem. Covered by tests. |
| Oracle failure | Suilend redeem doesn't use an oracle, but borrowers' liquidations do, so it can cause bad debt | Same as lender insolvency |
| USDC issuer pause or deny list | Everything frozen | Applies with or without the vault, so the ToS should mention it anyway |
| Our own bug or upgrade-key compromise | Could drain everything | Audit, timelocked upgrades, multisig, small caps at launch, and an invariant test suite |
| Griefing through permissionless rebalance or harvest | Gas spent, slightly less yield | Fixed destinations and fixed targets |

### 4.2 Loss waterfall (if `assets < total_principal`)
1. Unharvested yield absorbs it first, automatically.
2. `vault.reserve` is moved into the vault's assets by permissionless `cover_shortfall()`.
3. **Protocol top-up:** `top_up(vault, coin)` lets anyone, aTitan included, donate USDC into the vault's assets. Recommended policy is that aTitan commits in the terms to backstop losses with treasury revenue received so far. This is a business decision.
4. If a gap remains, the vault enters **Impaired**: deploys and harvests stop. Groups keep their full `deployed` claim, so members' nets are untouched. Recalls pay out pro rata (`amount × assets / total_principal`), and the unpaid part stays recorded as an open claim, an IOU, that is filled first from all future yield and top-ups. No member's balance is silently reduced.
5. **Only if a loss is declared permanent:** a group-level majority vote, `accept_loss`, writes the group's unpaid claim down pro rata against its creditors' positive nets. This isn't in v1. It's about 60 lines, best built only if it's ever needed, and it can't be triggered by aTitan.

### 4.3 What users see
- **Terms line**, Venmo-style disclosure in the terms of service: *"Idle group funds may be deployed to third-party on-chain lending protocols to earn yield, which the protocol retains. Your balance is not affected by yield. Lending carries smart-contract and liquidity risk; withdrawals may be delayed while funds are recalled. [Protocol] maintains a reserve to cover losses but does not guarantee it will be sufficient."* The risk sentence matters legally, so keep it.
- **In the app:** each member's balance stays exactly as today. The group screen shows **"Available now: $X"** next to the total, because a delayed withdrawal with no explanation becomes a support ticket. A "Group funds" details page shows the lender name, vault status (Healthy, Paused, or Impaired) and reserve size. The vault is public on chain anyway.

---

## 5. Changes to `group_ledger.move` (minimal hooks)

| Change | Lines (est.) |
|---|---|
| `Group.deployed: u64`, set to 0 in `create_group` (possible because nothing is deployed on chain yet) | +2 |
| `assert_invariant`: `== pool.value() + deployed` | ±2 |
| `public(package) fun take_for_deploy(&mut Group<T>, amount): Balance<T>`: asserts active and `amount <= pool`, does `deployed += amount`, asserts invariant | +8 |
| `public(package) fun return_from_vault(&mut Group<T>, b: Balance<T>)`: asserts `b.value() <= deployed`, does `deployed -= value`, joins the pool, asserts invariant | +8 |
| Views: `deployed()`, `principal()` (pool + deployed), `withdrawal_amount(proposal_id)`, `pending_withdrawals()` (sum of open withdrawal proposals) | +18 |
| `withdrawable()` doc and semantics: still `min(credit, pool)`, meaning "available now". Add `claimable()` = credit. | +4 |
| Module doc and README model update | +10 |
| **Total core** | **~50, bringing the core to ~935 lines** |

`execute_withdrawal`, `deposit`, `leave`, `execute_archive` and votes are **unchanged**. The core imports nothing about lenders.

New modules (same package):

| Module | Purpose | Lines (est.) |
|---|---|---|
| `yield_vault.move` | Vault object, caps, config with bounds, rebalance, withdrawal wrapper, harvest, reserve, pause/unwind, impairment, events | ~450 |
| `suilend_adapter.move` | The only module that imports Suilend: `supply`, `redeem_exact`, `value_of`, `reserve_supply`. Thin enough to audit at a glance. | ~90 |
| `mock_lender.move` (`#[test_only]`) | Same signatures as the adapter, with Suilend's floor math, a settable ratio, a liquidity cap and loss injection | ~110 |

Move has no interfaces, so `yield_vault` calls the adapter through `public(package)` functions. Tests use the mock behind a test-only build switch, a mock-backed vault constructor. The adapter is so thin that most of its correctness comes from integration testing (§6).

Events: `FundsDeployed`, `FundsRecalled`, `Harvested{yield, to_reserve, to_treasury}`, `ReserveCovered`, `VaultPaused`, `VaultUnpaused`, `EmergencyUnwind`, `VaultImpaired`, `ParamChangeProposed`, `ParamChangeExecuted`, `TreasuryChanged`.

---

## 6. Test plan

**Unit tests (Move, against the mock lender):**
1. I1 holds after every operation, including deploy, recall, deposit, withdrawal, and the $600 dinner plus $90 taxi flow with funds deployed.
2. I2: Σ `deployed` across 3 groups equals `total_principal` after random sequences.
3. A withdrawal larger than the buffer is served in one transaction by pulling from the lender, with exact amounts. Covers the buffer exactly enough, short by 1 micro-USDC, and pulls entirely from the lender.
4. A withdrawal when the mock is illiquid aborts, and nothing changes: same nets, pool, deployed and vault.
5. Rounding: 1,000 deploy/recall cycles at ratios like 1.000001 and 1.37 never reduce any claim. Losses come out of the cushion only, and the cushion stays non-negative.
6. Harvest: zero yield aborts. Positive yield splits correctly between reserve and treasury. Harvest never leaves `assets < principal` (property-style sweep over ratios). Harvest pays only to the configured treasury.
7. Loss: inject a 3% loss. The reserve covers it and the vault stays Healthy. Inject 30%: the vault goes Impaired, recalls pay pro rata, the IOU is tracked, and deploys and harvests are blocked. A top-up clears it.
8. Caps: deploying beyond `max_total_deployed` or the 5% reserve share is clamped. Parameters outside bounds abort. Timelocked changes abort before the delay and succeed after it.
9. Guardian: pause blocks deploy and harvest but not recall or withdrawal. Unwind moves cTokens to idle. A guardian can't unpause or change parameters.
10. Archive still works after everything is recalled. Archive with `deployed > 0` is impossible, because I1 forces it to zero.
11. Negative capability tests: there is no path to `Balance<USDC>` other than the group hook and the treasury. Checked by a grep-style audit script in CI plus a review checklist.

**Integration:**
12. Testnet: Suilend testnet market, if one is available. Otherwise mainnet `devInspect` or dry-run PTBs against the live `LendingMarket<MAIN_POOL>` to validate the adapter's signatures, the reserve index, and redeem rounding.
13. Mainnet canary: vault capped at 500 USDC of protocol-owned funds for 2 weeks. Then raise to 25k.
14. Upgrade drill: rehearse re-linking to a new Suilend version on testnet.

**External:** an audit of `yield_vault` plus the core diff before any user funds are deployed. OtterSec, Zellic, MoveBit and Asymptotic all audit Sui lenders.

---

## 7. Lender recommendation: Suilend Main Market USDC
- Deepest USDC liquidity of the active lenders, and tied for the biggest Sui lender overall.
- The strongest security record of the three: two audits plus Certora formal verification in Feb 2026, no recorded exploit, and an insurance fund with a history of covering main-pool bad debt.
- The cleanest integration for a contract: cTokens are plain coins held in our shared object, and **redeem needs no oracle**, so withdrawal PTBs stay simple and reliable.
- Downsides: a lower APY than NAVI (~4.4% vs ~6.45%), the outflow rate limiter, and version-gating outages.
- **NAVI is the second lender to add later** (higher yield, also deep). The cost is the `AccountCap` model and the oracle dependency on every withdraw. Splitting across two lenders also halves single-lender hack exposure, but doubles the integration and audit surface. Do it in v2 if TVL justifies it.
- **Scallop: no.** Its USDC pool is small (~$1.6M), it had a deprecated-contract exploit in 2026, and there are whitelist checks on mint and redeem. **AlphaLend: no**, it's winding down. **Current Finance:** not researched in depth, so revisit later.

Revenue reality check: at 4.4% APY with 75% deployed, $1M of idle group funds earns about $33k a year gross, of which about $26k goes to the treasury after the 20% reserve share while the reserve fills. Revenue is negligible until group balances reach seven figures. Weigh that against the audit cost of roughly $30-80k.

---

## 8. Items for a lawyer (not legal advice, just the questions to ask)
1. **Custody and money transmission:** does the protocol, or aTitan as the operator of the keeper, frontend, and upgrade key, "accept and transmit" or custody value? FinCEN's 2019 CVC guidance and state money-transmitter laws focus on control. An upgrade key and treasury control could count as control.
2. **Lending users' funds for our own benefit:** is that a securities or lending activity, for example a yield program like those regulators challenged in crypto earn products? Does keeping all the yield, as opposed to sharing it, change the analysis?
3. **Disclosure:** is a terms line enough given that losses could be socialized (§4.2 step 5)? What risk language is needed, and is consent required at deposit time?
4. **Stablecoin rules:** any constraints on intermediaries holding or deploying USDC under the GENIUS Act's 2025 framework or state stablecoin rules.
5. **Tax and accounting** of protocol revenue, and of the reserve fund (is it protocol property or held for users?).
6. **Sanctions and deny list:** obligations around Circle's deny list and OFAC screening at the frontend.

---

## 9. Open decisions if revisited
1. **Loss backstop:** would the operator commit its yield revenue to cover lender losses before members bear any (§4.2 step 3)? Suggested: yes, up to all revenue to date.
2. **Permanent-loss path:** build `accept_loss` up front, or only if a loss ever happens? Suggested: only if needed.
3. **Risk limits:** 25% liquid buffer, a $25k initial deploy cap, and at most 5% of the lender's USDC reserve.
4. **Reserve:** 20% of yield until it reaches 2% of principal.
5. **Upgrade control:** multisig signers and timelock length (7 epochs suggested), and whether to keep one package moving to dependency-only upgrades, or split an immutable core from an upgradeable vault package.
6. **Harvest trigger:** permissionless to a fixed treasury (suggested), or gated by a `HarvestCap`.
7. **Treasury address** and who controls it.
8. **Lenders:** Suilend only for v1, or Suilend and NAVI together.
9. **Audit budget and timing** before any user funds are deployed.
10. **Before any build:** re-check Suilend's current package address on chain (the repo listed v20 `0x3d43...` while an integration guide cited v23 `0x4989...`), confirm Suilend's licence, and research Current Finance, which was not covered in depth.
