# FWSS Pricing Rationale

The durable record of the FilecoinWarmStorageService pricing schedule: why each fee exists, how it was derived, and how to re-derive it. Resolves [#468](https://github.com/FilOzone/filecoin-services/issues/468); supersedes the pre-GA pricing drafts.

The contract is the source of truth, not this document. List prices are `internal constant` literals in [`PriceListUSDFC.sol`](../service_contracts/src/lib/PriceListUSDFC.sol), and the live schedule is readable on-chain via `getPriceList()` on the view contract that FWSS reports through `viewContractAddress()`. This doc explains those numbers, it does not define them.

> **Calibration basis (read first).** An SP pays the *effective gas price* (base fee + priority tip) per gas, not the base fee alone. [FIP-0115](https://github.com/filecoin-project/FIPs/blob/master/FIPS/fip-0115.md) (NV28, mainnet June 2026) made the base fee responsive to congestion, so the effective price now swings widely (week-scale spikes reach several times the sustained level). The schedule is sized at the tx-weighted mean effective price over the post-FIP-0115 regime — 1.912M attoFIL/gas at the last derivation (2026-08) — with 10x headroom absorbing spikes, gas drift, and FIL:USDFC moves. The price level and the FIL = $1 assumption (section 3) are the two things to watch for recalibration (section 4).

---

## 1. The pricing schedule

FWSS bills in two forms, both in USDFC (18 decimals), both through FilecoinPay rails:

- **Streaming rates** accrue per epoch while data is stored.
- **One-time fees** fire when a lifecycle operation occurs, paid to the SP to reimburse the gas it fronts for that call. They draw from a small pre-funded **lifecycle reserve** on the PDP rail.

| Component | List price | Kind | Paid to | Constant |
|---|---|---|---|---|
| Storage | 2.50 USDFC / TiB / month | streaming | SP | `STORAGE_PRICE_PER_TIB_PER_MONTH` |
| Proving (per data set) | 0.12 USDFC / month | streaming, additive | SP | `DATASET_FEE_PER_MONTH` |
| Create data set | 0.025 USDFC | one-time | SP | `CREATE_DATA_SET_FEE` |
| Add pieces | 0.008 + 0.003 x N USDFC | one-time, per call | SP | `ADD_PIECES_BASE_FEE`, `ADD_PIECES_PER_PIECE_FEE` |
| Schedule piece removals | 0.007 USDFC | one-time, per call | SP | `SCHEDULE_PIECE_REMOVALS_FEE` |
| Terminate service | 0.006 USDFC | one-time | SP | `TERMINATE_FEE` |
| CDN egress | 7 USDFC / TiB | usage (FilBeam) | SP / FilBeam | `CDN_EGRESS_PRICE_PER_TIB`, `CACHE_MISS_EGRESS_PRICE_PER_TIB` |
| Lifecycle reserve | 0.50 target / 0.025 replenish | lockup | refunded | `LIFECYCLE_RESERVE_TARGET`, `REPLENISH_THRESHOLD` |

`N` is the piece count in the `addPieces` call. The reserve is a lockup, not a charge: unused balance returns at rail finalization.

**Which data sets this schedule applies to.** Version 1 storage terms, including record zero, charge the per-data-set fee and the one-time fees above, scaled to the token's decimals. The owner can also register version 2 storage terms that carry their own per-data-set fee and one-time fees, in the token's smallest unit and including zero. They fit payers whose cost basis differs from this derivation, for example a payer that pays the operation gas directly. The lifecycle reserve target and replenish threshold stay at the values above for every version. Fees larger than the default schedule are covered by replenishment, or for a large create fee by a larger seeded reserve (section 5). `getStorageTermsFees(storageTermsId)` reports the fees a data set's terms charge.

**Not in the schedule (and why):**

- **No sybil fee.** v1.2.x burned 0.1 USDFC per data set via a separate FilecoinPay auction rail; v1.3.0 removes it, folding the anti-spam role into the elevated create fee (section 2).
- **No delete-data-set fee.** Deletion is an SP-side cleanup, not a client charge. The client-facing teardown is covered by the terminate fee together with the create fee; the SP's on-chain cleanup gas is offset separately by recovering its 0.1 FIL PDPVerifier cleanup deposit. *(Earlier drafts listed a 0.00112 delete fee gated on an EIP-712 delete authorization that was since removed from FWSS; there is no `deleteDataSetFee`.)* The case where cleanup gas exceeds the deposit is in section 5.
- **Commission is 0 bps** (`SERVICE_COMMISSION_BPS`): FWSS takes no cut of the streaming rail.

---

## 2. Design rationale, per component

**What the one-time fees protect against:** an SP fronts FIL gas for each lifecycle call (create, add, remove, terminate) on the client's behalf. Without reimbursement it absorbs that cost, under-pricing heavy-lifecycle clients and opening a free DoS on SP gas. The fees pass the gas through to whoever caused it.

**Streaming: storage + proving, additive not floored.** The rate is `naturalRate(bytes) + provingFee`, replacing the old `max(naturalRate, floor)` clamp. Storage scales with TiB; proving gas is flat per data set (5 challenges per period regardless of size), so a per-TiB term plus a fixed per-data-set term fits SP cost better than one clamp. Side effect: empty data sets pay zero, retiring the separate "floor on empty data sets" design.

**Create data set: 0.025, a deliberate over-charge.** A soft sybil deterrent replacing the old 0.1 FIL burn at lower magnitude, paid to the SP (covering its create gas and lifecycle admin, and raising the cost of spamming empty data sets). Measured `createDataSet` gas is ~618M; the 10x cost figure is ~0.012, so the deterrent margin has eroded from ~200x at first calibration to ~2x. Held at 0.025; restoring the deterrent is out of scope here.

**Add pieces: base + per-piece.** Two terms for two gas components: fixed per-call overhead (base) and marginal per piece (calldata plus storage). `0.008 + 0.003 x N` tracks SP cost from one piece to a full batch. Batches cap at 41 pieces (the per-event data-size limit, not a contract constant; the repo's `OpFees` tests use `BATCH_CAP = 41`), so `N` is bounded. SDK/Curio apply a conservative 40 in practice.

**The authorizer budget rides in the gated fees.** The per-data-set authorizer ([#536](https://github.com/FilOzone/filecoin-services/pull/536)) runs a client-programmable `isAuthorized` subcall inside `addPieces`, `schedulePieceRemovals`, and `terminateService`, hard-capped at 150M gas (`AUTHORIZER_GAS_LIMIT`). The fees are fixed gas pass-throughs, so each gated fee funds the full cap in its base; measured worst case is +146-156M gas per call. Users without an authorizer over-pay by a sub-cent amount.

**Schedule piece removals: 0.007.** Covers the enqueue leg plus the authorizer budget. Removal gas splits in two: the enqueue (`schedulePieceDeletions`, ~218M measured on an fvm-anvil fork of mainnet state — it emits no event on mainnet, [FilOzone/pdp#281](https://github.com/FilOzone/pdp/issues/281) proposes one) and the delete, processed later inside `nextProvingPeriod`, entangled with proving and unrecovered by this fee. A flat fee under-recovers very large batches (`schedulePieceDeletions` is bounded only by PDPVerifier's 2000-deep queue); accepted for simplicity.

**Terminate service: 0.006, consent path only.** Covers the measured consent-termination gas (~148.5M observed on mainnet) plus the authorizer budget (termination is authorizer-gated too). The fee is charged only on the consent-based immediate termination: the SP calls `terminateService` with the payer's signed authorization in `extraData` (the contract requires the caller to be the SP here), which terminates the PDP rail immediately by zeroing its lockup. A no-signature termination (empty `extraData`, callable by either the payer or the SP) takes the non-immediate path and charges nothing. CDN rails persist until data-set deletion rather than being torn down here.

**Lifecycle reserve: how one-time fees are paid.** The PDP rail holds a fixed-lockup pool (0.50 target, replenished below 0.025), refunded at finalization if unused. It is sized to the wind-down budget: FilecoinPay forbids raising a terminated rail's lockup, so after termination the remaining reserve is the only source for the remaining lifecycle ops — the consent terminate (0.006) plus about 70 `schedulePieceRemovals` calls (0.007 each) over the 30-day lockup period; a client needing more must pre-fund before terminating. During normal operation the target also keeps ~3.7 max-batch `addPieces` calls of headroom between replenishments, so most ops cost one FilecoinPay interaction instead of an extra lockup-modify (+187M gas measured on mainnet, and a live dependency on the payer's unlocked balance) per call. Mainnet check at the current 0.10/0.005 config: a steady app replenishes about every 7 days; 0.50 preserves that cadence at the new fee levels.

---

## 3. How the numbers were derived

The listed prices were last derived in August 2026. The methodology, per operation:

1. **Measure gas on the with-metadata path** (~99% of mainnet adds carry metadata; the original no-metadata basis left it structurally unpriced). Supporting rules: subtract in **gas units, not FIL** (base-fee-independent, so a "combo minus baseline" difference holds across sample times); **isolate FWSS** from other PDPVerifier users (`set_id IN (SELECT data_set_id FROM fwss_data_set_created)`); **derive by difference** where an op never runs alone (`createDataSet` = create+add combo - warm add; `addPieces` per-piece = least-squares slope over batch size); ops mainnet can't isolate (the removals enqueue) are measured on an fvm-anvil fork of mainnet state.
2. **Convert to USDFC:** gas x the *effective gas price* (tx-weighted mean over the post-FIP-0115 regime; 1.912M attoFIL/gas at derivation — see block [0] of `pricing-measurement.sql` for the standing window and spike cross-check) / 1e18, at the stated assumption **FIL = $1** (`usdfc_per_fil = 1.0`; section 5).
3. **x10** for headroom against price spikes, gas drift, and FIL:USDFC moves. Not profit (commission is zero). Authorizer-gated ops add the 150M budget to their gas basis before pricing (section 2).

| Component | Gas basis | Raw 10x | Listed |
|---|---|---|---|
| `ADD_PIECES_BASE_FEE` | 258.4M + 150M authorizer | 0.00781 | 0.008 |
| `ADD_PIECES_PER_PIECE_FEE` | 156.7M | 0.00300 | 0.003 |
| `SCHEDULE_PIECE_REMOVALS_FEE` | 218.0M enqueue + 150M authorizer | 0.00704 | 0.007 |
| `TERMINATE_FEE` | 148.5M + 150M authorizer | 0.00571 | 0.006 |
| `DATASET_FEE_PER_MONTH` | 7.58B/month compact / 9.95B legacy (nextPP + prove daily, post-upgrade) | 0.145 / 0.190 | 0.12 (below raw 10x; see note) |
| `CREATE_DATA_SET_FEE` | 617.7M | 0.01181 | 0.025 (deliberate over-charge, section 2) |

The companion [`pricing-measurement.sql`](pricing-measurement.sql) (run against [foc-observer](https://github.com/FilOzone/foc-observer)) holds the queries. Every one-time fee holds >=1x coverage to FIL = $10, a proportional gas-price rise, or any combination multiplying to <=10x.

**Proving fee note.** The proving basis is priced post-upgrade: pdp#292 (compact piece storage) and pdp#297 (deletion out of `nextProvingPeriod`) ship in the same window as this schedule. Measured on an fvm-anvil fork of mainnet state (`fvm-anvil benchmarks/pdp-verifier/run_proving.py`, deletion-free daily cycle, 5-challenge proofs, deltas applied to the mainnet-observed basis): datasets created post-upgrade prove at 7.58B gas/month (-34% vs deployed), pre-upgrade datasets at 9.95B (-6.7%; their storage layout is permanent). 0.12 prices the compact fleet — all future growth — at ~8.3x and the legacy fleet at ~6.3x; the worst observed spike week (8.1M attoFIL/gas) still covers at ~1.5x. The legacy population is capped at pre-upgrade dataset IDs and only shrinks, and the recalibration cadence (section 4) catches gas-unit drift before headroom thins.

---

## 4. Recalibrating in future

Re-derive periodically and after anything touching gas: a protocol upgrade, an FVM gas-model change, or a sustained base-fee shift, and consider updating the pricing schedule to maintain reasonable economics.

**Runbook:** run [`pricing-measurement.sql`](pricing-measurement.sql) against foc-observer (`network: mainnet`). Three variables, re-measure all three:

1. **gas units** drift up ~3-4x over six months from contract-state growth (HAMT/KAMT depth, storage slots);
2. the **effective gas price** became far more responsive to congestion under FIP-0115's revised base-fee mechanism; and
3. the **FIL:USDFC rate**, pinned at $1 in the schedule, should be re-evaluated live.

**Schema note:** the indexer keeps receipt fields (`gas_used`, `effective_gas_price`) in a `tx_meta` view (one row per tx), joined by `tx_hash`, not on event rows. Dedupe to one row per tx (`MAX(m.gas_used)` grouped by `tx_hash`) so multi-event and multi-piece `addPieces` txs are not double- or piece-weighted.

**Live data can't give you** a clean standalone `createDataSet` (mainnet bundles an add), the `+CDN` creation premium at identical state, or the `schedulePieceDeletions` enqueue cost (no event) — measure those on an fvm-anvil fork of mainnet state instead.

To change a price: edit the literal in `PriceListUSDFC.sol` and ship a UUPS announce-then-execute upgrade.

---

## 5. Open sensitivities and gray areas

- **Effective-price volatility.** FIP-0115 made the base fee responsive to congestion, so the effective price swings widely — week-scale spikes have reached ~4x the sustained mean, with single-tx outliers far beyond. The schedule prices at the regime mean and lets the 10x headroom absorb spikes; a doubling of the sustained mean is the primary recalibration trigger (section 4).
- **FIL:USDFC (a second, independent multiplier).** Cost is in FIL, fees in USDFC, and the schedule pins FIL = $1. Divide coverage by the live FIL price: with FIL below $1 today the fees over-recover (coverage sits above the nominal 10x); at FIL = $2 they would sit ~5x. Stacks on effective-price moves; recalibration evaluates at the live rate, not the pin.
- **CDN creation premium thinly measured.** ~334M gas from n=3 post-upgrade combos; directional, confirm on devnet.
- **Removal cost entangled.** The fee covers the enqueue leg only (section 2); the deletion leg, the larger and piece-count-dependent one, stays fused with proving inside `nextProvingPeriod` (~240M gas/piece observed) and is unrecovered. It is being disentangled in [FilOzone/pdp#297](https://github.com/FilOzone/pdp/pull/297) (resumable scheduled piece deletion); re-measure once that deploys.
- **Cleanup gas vs the 0.1 FIL deposit (abandonment).** Deleting a data set's pieces costs gas the SP normally recovers via its 0.1 FIL PDPVerifier cleanup deposit, so routine teardown nets out. With many pieces the cleanup gas can exceed 0.1 FIL, and a rational SP may abandon the set: it stops proving and charging and frees the data server-side, leaving the inert data set on-chain and forfeiting the deposit. After `INACTIVITY_WINDOW` (86400 epochs, ~30 days) cleanup becomes permissionless and the deposit goes to whoever completes it, so abandoned sets get cleaned by profit-seekers (few pieces) or network-aligned parties (chain hygiene). The residual is large-piece-count sets uneconomic for anyone to clean, which linger on-chain though effectively deleted.
- **Reserve sizing under version 2 terms.** The reserve target and threshold are sized for the default schedule. Version 2 terms with larger fees drain the reserve faster, so the payer funds more replenishments, and the reserve covers fewer post-termination removals. When a create fee would take the reserve below the replenish threshold, creation seeds the reserve at the target plus the fee and checks the payer's funds and allowance for that amount. If the data set is abandoned before the first flush, the SP forfeits the fee, as with any pending fee. With zero fees the reserve sits idle and returns at termination or finalization.
- **Authorizer budget sized to the cap, not typical use.** The gated fees fund the full 150M worst case; a trivial authorizer costs ~nothing and P256 ~105M, so cheap-authorizer users over-pay within the fee. If real authorizers settle far below the cap (e.g. a P256 syscall FIP at ~2M), the bi-annual recalibration reclaims it.

