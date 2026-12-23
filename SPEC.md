# Filecoin Services Specification

## Pricing

### Pricing Model

FilecoinWarmStorageService uses **immutable, owner-registered storage terms**. Each dataset selects a payment currency and storage price at creation and cannot switch terms afterward. The legacy terms are USDFC, 18 decimals, and 2.5 USDFC per TiB/month.

Fixed fees, reserve amounts, and timing constants remain defined in [`service_contracts/src/lib/PriceListUSDFC.sol`](service_contracts/src/lib/PriceListUSDFC.sol). Fees and reserve amounts are scaled from 18-decimal units to the selected currency's precision, rounding down. The design assumes USD-stablecoin economics, but currency selection is the owner's responsibility; no stablecoin classification or exchange-rate conversion is enforced.

Providers may advertise prices in the ServiceProviderRegistry, but those advertisements do not determine FWSS payments. A provider accepts a client's selected terms by creating the dataset.

### Storage Terms

```solidity
struct StorageTerms {
    address token;
    uint8 tokenDecimals;
    bytes32 salt;
    uint96 pricePerTiBPerMonth;
    uint8 payVersion;
}
```

`payVersion` selects the payment contract for datasets created with the terms: `0` is FilecoinPayV1 and `1` is FilecoinPayV2.
Registration rejects other values.
Record zero and every record registered before the field existed read `0`.

The owner calls `registerStorageTerms(terms)` to register or re-enable an ordinary definition, and `disableStorageTerms(id)` to stop new datasets selecting it. Definitions never change; disabling does not affect existing datasets, their payments, or lifecycle operations. Registration verifies token decimals and supports 0–18 decimals; the native currency uses address zero and 18 decimals. The minimum price is `ceil(2.5e18 / 10**(18 - tokenDecimals))`, so reducing the floor requires a contract change.

Record zero is an independent, immutable legacy definition `(USDFC, 18, bytes32(0), uint96(2.5e18), 0)`, initialized during fresh deployment or the atomic storage-terms upgrade migration. It is not an alias or pointer to an ordinary record. Every ordinary definition, including the exact same legacy tuple, is identified by:

```solidity
keccak256(abi.encode(
    keccak256("filecoin.FWSS.StorageTerms.v2"),
    terms.token,
    terms.tokenDecimals,
    terms.salt,
    terms.pricePerTiBPerMonth,
    terms.payVersion
))
```

Different salts distinguish otherwise identical terms. Ordinary records can be disabled and re-enabled through management, but `disableStorageTerms(bytes32(0))` reverts: only a future explicit upgrade migration may write zero's enabled flag. Initialization is idempotent and never re-enables zero after such a migration.

The legacy creation payload `abi.encode(payer, clientDataSetId, keys, values, signature)` selects zero. The terms-aware payload is `abi.encode(payer, clientDataSetId, keys, values, signature, storageTermsId)`, including an explicit zero if desired. Its EIP-712 type is:

```text
CreateDataSetWithStorageTerms(uint256 clientDataSetId,address payee,MetadataEntry[] metadata,bytes32 storageTermsId)MetadataEntry(string key,string value)
```

Both payloads use the existing `CreateDataSet` SessionKeyRegistry scope and share replay protection. The signature type follows the payload variant, not whether the terms ID is zero. FilBeam is permitted only when the selected currency is the deployment's USDFC token.

### Rate Calculation

For every terms ID, a nonempty dataset's payment rate is:

```text
EPOCHS_PER_MONTH = 86400
TiB = 1099511627776
monthlyStorage = floor(totalBytes * terms.pricePerTiBPerMonth / TiB)
monthlyDatasetFee = floor(0.12e18 / 10**(18 - terms.tokenDecimals))
finalRate = floor((monthlyStorage + monthlyDatasetFee) / EPOCHS_PER_MONTH)
```

Combining monthly charges before per-epoch division avoids separately truncating each component. A dataset with no pieces has zero streaming rate. This calculation applies uniformly to zero and nonzero terms IDs.

**Precision note:** FilecoinPay rates are integer smallest-token units per epoch. The loss is less than one smallest unit per epoch, or less than 0.0864 tokens over 30 days for a six-decimal token at constant size. A nominal 1 TiB dataset priced at 2.5 with a 0.12 dataset fee streams 30 base units per epoch, or 2.592 tokens per 30 days, at six decimals. There is no fractional carry or rounding up.

### Operation Fees

In addition to the ongoing storage rate, FWSS charges one-time fees for specific lifecycle operations. These fees are deducted from a **lifecycle reserve** maintained as fixed lockup on the PDP rail.

| Operation | Fee | Trigger | Recipient |
|---|---|---|---|
| Create dataset | $0.025 | `dataSetCreated` callback | SP |
| Add pieces | $0.008 + $0.003 × n | `piecesAdded` callback (n = piece count) | SP |
| Schedule piece removals | $0.007 | `piecesScheduledRemove` callback | SP |
| Terminate service (consent) | $0.006 | SP-initiated termination with payer EIP-712 signature | SP |

The terminate fee applies only in the **consent case**: when the SP calls `terminateService` with a valid payer signature in `extraData`. Direct termination by the payer or unilateral SP termination does not incur this fee.

#### Lifecycle Reserve

The lifecycle reserve is seeded at **0.50 units of the selected currency**, scaled to its decimals, when the dataset is created.
Datasets on FilecoinPayV1 hold it as `lockupFixed` on their PDP rail.
Datasets on FilecoinPayV2 have no reserve to refill: FWSS pays each one-time fee from the client's FilecoinPayV2 balance when it arises, so their PDP rail keeps only the scaled terminate fee locked.
Dollar amounts in the fee table describe the intended stablecoin economics, not an exchange-rate conversion.

```
LIFECYCLE_RESERVE_TARGET = 0.50 tokens
REPLENISH_THRESHOLD      = 0.025 tokens
```

**Flush mechanism**: Operation fees are not paid immediately. Each triggering operation increments `pendingOneTimePayments` (a local field in `DataSetInfo`). The accumulated amount is flushed the next time `updateStorageRates` runs—once per `piecesAdded` and once per `nextProvingPeriod`:

```
modifyRailPayment(pdpRailId, newStorageRate, pendingFees)
lifecycleReserveBalance -= pendingFees
pendingOneTimePayments   = 0
```

This keeps the hot path at one external call per event.

**Replenishment**: When `lifecycleReserveBalance < pending + REPLENISH_THRESHOLD`, the reserve is topped back up via `modifyRailLockup`, setting `lockupFixed` to `LIFECYCLE_RESERVE_TARGET + pending`. After the next flush deducts the pending fees, the net balance returns to `LIFECYCLE_RESERVE_TARGET`. For `piecesAdded` and `nextProvingPeriod`, replenishment and flush happen together inside `updateStorageRates`. For `piecesScheduledRemove`, replenishment fires immediately at scheduling time—before the fee is deferred to the next flush—so the reserve covers accumulating debt even when piece removals precede the next proving period by a long interval.

**Post-termination**: Once the PDP rail is terminated, `modifyRailLockup` can no longer raise `lockupFixed`. The reserve balance at termination time is the maximum available for wind-down fees. Clients anticipating many post-termination piece removals should pre-fund the reserve before terminating.

**Manual top-up**: The payer can call `topUpLifecycleReserve(dataSetId, amount)` at any time before termination. The payer must have sufficient available funds and `lockupAllowance` to cover the increase; `modifyRailLockup` enforces this via the standard operator approval checks.

### Price Discovery

`getPriceList()` on the FWSS proxy continues returning the **legacy USDFC** catalogue, preserving its existing ABI and meaning. It returns a nested `PriceList` struct grouping streaming rates, one-time fees, and lockup amounts/periods:

```solidity
struct PriceList {
    IERC20 token;
    PriceListRates rates;       // storage, dataset fee, CDN egress, cache-miss egress
    PriceListFees fees;          // create, add-pieces base+per-piece, schedule-removals, terminate
    PriceListLockups lockups;    // lifecycle reserve, replenish threshold, CDN amounts, lockup periods
}
```

For selected terms, call `getStorageTerms(storageTermsId)` to obtain the immutable definition and its current enabled status. Discover registrations and availability changes through `StorageTermsRegistered` and `StorageTermsDisabled` events; `DataSetStorageTermsSelected` identifies a dataset's selection. `getDataSetV2` and `getClientDataSetsV2(client, offset, limit)` return `DataSetInfoViewV2`, appending `storageTermsId` after the existing fields. V2 listing requires pagination arguments; use `(client, 0, 0)` to retrieve all datasets. The original getters are deprecated but preserve both overloads and their original return shapes, including array element widths.

### Pricing Updates

Only the contract owner can register additional ordinary terms. Existing datasets keep their selected immutable definitions; new pricing applies only to datasets that select the relevant record. Management cannot disable zero, so legacy-format requests and explicit selection of zero remain available unless a future explicit migration disables zero; either action does not interrupt existing legacy datasets.

### Rate Update Timing

Rate recalculation timing differs for additions and deletions due to proving semantics:

- **Adding pieces**: The rate and corresponding lockup requirement update immediately when `piecesAdded()` is called, even before proving activation. This fail-fast behavior protects providers by rejecting additions the client cannot fund before the provider commits resources. Streaming storage payment becomes eligible only after the first `nextProvingPeriod()` activates proving; pre-activation epochs settle with zero payment. One-time lifecycle fees remain payable before activation.

- **Removing pieces**: Deletions are scheduled and take effect at the next proving boundary (`nextProvingPeriod()`). The client continues paying the existing rate until the removal is finalized. This deferral is required because proofs may challenge any portion of the current data set during the proving period—the provider must continue storing and proving all existing data until the period ends.
  `piecesScheduledRemove()` marks the data set, so the next `nextProvingPeriod()` recalculates the rate from PDPVerifier's leaf count even when a `piecesAdded()` in between already charged the removal fee.

**Why the asymmetry?**

During each proving period, proofs are generated over a fixed data set. The prover must maintain the complete data set because challenges can target any leaf:

- **Additions expand the proof space** but don't affect existing challenges. Before activation they update the rate and lockup without earning streaming payment. After activation the new rate becomes payable immediately, even though the added pieces won't be challenged until the next period.

- **Deletions would shrink the proof space** mid-period, potentially invalidating challenges. The data must remain intact until `nextProvingPeriod()` finalizes the removal. Only then does the rate decrease.

This ensures proof integrity while providing fair payment semantics: additions reserve funding immediately and become payable once proving is active, while deletions remain payable until the proving period boundary.

### Rate Changes After Termination

On FilecoinPayV2, FWSS rejects new additions and removal requests from the start of provider notice.
Only removals already scheduled can change the rate before the notice expires.

**FilecoinPayV1 data sets**

When a service is terminated (by client or provider), the payment rail enters a lockup period during which funds continue flowing to the provider. Rate change behavior differs from active rails:

- **Additions are blocked**: `piecesAdded()` reverts after termination. No new pieces can be added to a terminated dataset.

- **Deletions are allowed**: Piece removals can still be scheduled during the lockup window via `piecesScheduledRemove()`, and take effect at the next proving boundary.

- **Rate can only decrease or stay the same**: Since additions are blocked, the only size changes come from deletions. FilecoinPay enforces `newRate <= oldRate` on terminated rails—rate increases are rejected with `RateChangeNotAllowedOnTerminatedRail`.

This design ensures the provider receives payment at or above the rate established before termination. The lockup period guarantees payment for the agreed service level, while still allowing the client to reduce their data footprint (and rate) through deletions.

### Funding and Top-Up

Clients pay for storage by depositing the currency selected by their dataset's terms into FilecoinPay.
The selected terms' `payVersion` decides where the rails open.
With FilecoinPayV1 terms, including record zero, they open on FilecoinPayV1, where the client grants FWSS operator approval for that currency.
A client opts a new dataset into FilecoinPayV2 by signing the ID of terms registered with `payVersion` 1.
On FilecoinPayV2 the client authorizes FWSS with `CREATE_RAIL`, and in one `executeScript` call FWSS opens the rails, locks the terminate fee and the CDN lockups, and pays the creation fee to the payee.
FWSS runs scripts that modify FilecoinPayV2 rails under the `MODIFY_RAILS` scope, which lets it create, rate, lock, unlock, pay out of and terminate the rails it operates, drawing on the payer's balance, but not deposit, withdraw, transfer or authorize with FWSS's own balance.
FilecoinPayV2 keeps a fee from every payout to a payee: 1/50 in FIL, WFIL and USDFC, 1/25 in other tokens.
FWSS charges and locks the full amounts, so the payee receives each payout less that fee, while FWSS events report the full amount.
Scheduling piece removals on FilecoinPayV2 pays its fee to the payee at once, with a lock and a disburse on the PDP rail.
Adding pieces on FilecoinPayV2 sets the PDP rail's rate, moves the rate's lockup on the rail, and pays the add fee to the payee, in one script.
After piece removals, `nextProvingPeriod` on FilecoinPayV2 sets the PDP rail's rate for the remaining leaf count and unlocks the lockup difference, in one script with no fee.
That grant has no rate or lockup allowance like the FilecoinPayV1 operator approval, so only FWSS's own logic bounds what it locks and charges on those rails.
On FilecoinPayV2, `terminateCDNService` reads both rails together and closes the active rails in one script.
If the payer has already closed one rail, FWSS can still close the other.
On FilecoinPayV2, consent or payer exit ends service immediately, while provider exit starts a 30-day notice period.
See Service Termination below.
Funds flow to providers over time based on the storage rate.

**Lockup**: To protect providers from non-payment, FWSS requires clients to maintain a 30-day reserve of funds. This "lockup" guarantees the provider will be paid for at least 30 days even if the client stops adding funds. The lockup is not a pre-payment—funds still flow to the provider gradually—but it cannot be withdrawn while the storage agreement is active.

```
lockupRequired = finalRate × EPOCHS_PER_MONTH
```

FilecoinPayV2 has no lockup period, so FWSS locks `rate × DEFAULT_LOCKUP_PERIOD` on the PDP rail itself and moves the lock whenever it changes the rate.
FWSS records the lock in `DataSetInfo.pdpRateLockup`, so a later change of `DEFAULT_LOCKUP_PERIOD` moves each rail's lock by the difference at its next rate change.
When the payer leaves alone, the rate lock pays the payee.
With consent, the payer gets the rate lock back less any debt.
During provider notice the rail keeps the lock until a rate change adjusts it or closure releases it.
An empty dataset has zero streaming lockup and retains its fixed lifecycle reserve.
On FilecoinPayV1, creation also requires approval and available-funds headroom for the scaled monthly dataset fee, anticipating later piece additions.
On FilecoinPayV2 the balance only has to cover the locks and the creation fee; FilecoinPayV2 reverts the script when it does not.
For datasets with data, streaming lockup covers the truncated per-epoch rate for the lockup period.

**Pre-flight check precision:** Creation checks use the scaled monthly dataset fee directly, rather than reconstructing it from a truncated per-epoch rate. This is conservative, particularly for lower-decimal currencies.

**Storage duration** extends as clients deposit additional funds:

```
storageDuration = availableFunds ÷ finalRate
```

Deposits extend the duration without changing the rate (unless adding pieces triggers an immediate rate recalculation, or scheduled deletions take effect at the next proving boundary).

**Delinquency**: When a client's funded epoch falls below the current epoch, the payment rail can no longer be settled—no further payments flow to the provider. The provider may terminate the service to claim payment from the locked funds, guaranteeing up to 30 days of payment from the last funded epoch.

## Settlement and Payment Validation

### Proving Activation Lifecycle

Data set creation does not activate proving. Client tooling typically uses PDPVerifier's combined create-and-add operation. PDPVerifier delivers that operation to FWSS as separate `dataSetCreated()` and `piecesAdded()` callbacks. A data set may receive one or more such piece callbacks before the service provider's first `nextProvingPeriod()` call.

The data set may also be terminated before proving activates. The first `nextProvingPeriod()` can still activate proving while the PDP rail's termination window remains open. A callback that modifies payment state must execute strictly before `pdpEndEpoch`; at `pdpEndEpoch`, activation succeeds only when no pending fee or scheduled removal requires a payment update. Consent-based immediate termination can therefore coincide with activation in the same epoch when no payment update is needed.

The first `nextProvingPeriod()` sets `provingActivationEpoch` to the current epoch `A` and schedules the first deadline. `A` is a boundary marker, not a billable epoch; the first billable proving epoch is `A+1`.

If all pieces are removed, PDPVerifier reports `NO_CHALLENGE_SCHEDULED` and FWSS suspends proving by clearing the current deadline. The original activation epoch remains the lifetime origin for proving-period deadlines, proof bitmap indices, and payment validation. Adding pieces later does not rebase this history.

For an inactive data set with a prior activation, `nextPDPChallengeWindowStart()` returns a challenge window on the original timeline. Given the current epoch `C`, it chooses the earliest canonical deadline `D = A + n*M` with `D >= C+M`, and returns `D-W`, where `W` is the challenge-window size. The subsequent `nextProvingPeriod()` independently derives the earliest valid deadline at execution, accepts only a challenge epoch in its window, and preserves `A`.

Periods elapsed while proving is suspended have no proof and settle with zero payment once their deadlines pass. Proof bits recorded before suspension retain their original period IDs and remain payable. Pieces added while proving is suspended update the rate and lockup immediately, but epochs before the selected reactivation period have no proof and therefore earn no streaming payment.

Because the view call and transaction use their respective current epochs, the returned window can become stale before inclusion if the earliest valid deadline advances. A caller receiving `InvalidChallengeEpoch` must query `nextPDPChallengeWindowStart()` again and retry. The challenge must also satisfy PDPVerifier's normal minimum and maximum delay rules; the current mainnet and calibnet parameters provide ample headroom.

Before activation, `piecesAdded()` still updates the Filecoin Pay rate and lockup requirement. This enforces funding before the provider commits storage, but does not make pre-activation epochs payable. When Filecoin Pay later presents a rate segment ending at or before `A`, `validatePayment()` advances `settleUpto` through the segment with zero payment. Segments crossing `A` exclude their pre-activation epochs from payment. This also lets terminated, never-activated data sets release their streaming lockup cleanly.

One-time lifecycle fees are independent of proving activation and remain payable when their operations occur.

### Proving Period Epoch Conventions

Proving periods use **exclusive-inclusive** epoch ranges. The activation epoch (set when `nextProvingPeriod()` is first called) is a boundary marker, not a billable epoch.

With activation epoch `A` and period length `M` (maxProvingPeriod, e.g. 2880 for a 1-day proving period):

```
Period 0: epochs (A,   A+M]         (billable epochs A+1 through A+M)
Period 1: epochs (A+M, A+2M]        (billable epochs A+M+1 through A+2M)
Period N: epochs (A+N*M, A+(N+1)*M]
```

The **deadline** for period N is `A + (N+1)*M`, the last epoch of the period, and the last epoch at which a proof can be submitted.

The formula `(epoch - A - 1) / M` maps an epoch to its period number.
The deadline belongs to the period that ends there.
At or before activation there is no proving period, so the helper returns `type(uint256).max` and deletion skips bitmap cleanup.

Using the same logic, settlement ranges also use exclusive-inclusive `(fromEpoch, toEpoch]`. The settlement `fromEpoch` should be the last settled epoch, and the range is treated as exclusive of that epoch. `fromEpoch` is also clamped up to `A`, so any `fromEpoch <= A` results in the first billable epoch being `A+1`. `toEpoch` is the last epoch to settle, and the range is treated as inclusive of this epoch.

### Settlement Rules (Proven / Faulted / Open)

`validatePayment()` is called by FilecoinPay during `settleRail()`.

Settlement progress (`settledUpTo`) tracks the epoch up to which payments have been processed. `validatePayment()` determines how far settlement can advance and how much payment is due.

Because payment amount is tied to successfully submitted proofs, it's possible for period can advance `settleUpTo` while contributing zero to the payment.

Each proving period is in one of three states:

- **Proven**: Period has a valid proof. Settlement advances and payment is proportional to proven epochs.
- **Faulted**: Deadline has passed with no proof. Settlement advances but payment is zero.
- **Open**: Deadline has not yet passed, no proof. Settlement is blocked at the period boundary because the provider may still submit a proof.

When `provingActivationEpoch == 0` (data set created, possibly populated, but the SP has not yet called `nextProvingPeriod`), `validatePayment()` short-circuits with zero payment and `settleUpto = toEpoch`, so settlement can advance through pre-activation epochs. Without this, `settleRail()` reverts with `NoProgressInSettlement` on never-activated data sets.

### Partial-Period Settlement (FilecoinPay Rate Changes)

Where base rail rate changes have occurred (e.g. pieces were added mid-period, changing the payment rate), FilecoinPay settles each rate "segment" independently (see `_settleWithRateChanges`). Each segment gets its own `validatePayment()` call with a `toEpoch` that may fall anywhere within a proving period. So `validatePayment()` must be able to handle settlement of near-arbitrary ranges (see `_findProvenEpochs`).

### Settlement Algorithm (_findProvenEpochs)

The function iterates through each proving period that overlaps the settlement range `(fromEpoch, toEpoch]`, applying the proven/faulted/open rules uniformly to each. Partial periods at the start and end of the range are handled by clamping: each period contributes epochs from `max(periodStart, fromEpoch)` to `min(toEpoch, deadline)`. Only the last period in the range can be open — since `toEpoch <= block.number`, all earlier periods' deadlines have necessarily passed.

`validatePayment()` signals the final settlement epoch to FilecoinPay, which is recorded as `settledUpTo` on the rail. The next setllement call uses this as its `fromEpoch`, so settlement progresses incrementally. The provider is paid proportional to the number of proven epochs within the range requested for settlement by FilecoinPay, whether that range covers multiple periods, or a partial period due to rate change segmentation.

### Settlement During FilecoinPayV1 Lockup

After termination, the payment rail enters a lockup period. Settlement continues normally during this time:

- If the provider proves all periods, they receive full payment
- If the provider fails to prove some periods, those epochs receive zero payment
- If the provider abandons entirely, settlement advances with zero payment once all deadlines pass

The client's locked funds are released proportionally as settlement progresses. Unproven epochs result in funds returning to the client rather than flowing to the provider.

### Service Termination

**FilecoinPayV1 data sets**

The payer or service provider calls `terminateService` on FWSS.

`terminateService` calls `FilecoinPay.terminateRail(pdpRailId)`. That call sets the rail's `endEpoch` and starts the lockup-period countdown to finalization. FilecoinPay then calls `railTerminated()` back into FWSS, since FWSS is the PDP rail's validator. The callback sets `info.pdpEndEpoch`, emits `PDPPaymentTerminated`, and verifies that the terminator is FWSS itself. The effect of that last check is that the PDP rail can only be terminated through `terminateService`. A direct `FilecoinPay.terminateRail` call from a client or SP is rejected inside the callback.

**Unilateral termination**: When the payer or SP terminates without a consent signature, `lockupPeriod` is left at its existing 30-day value and `endEpoch = block.number + lockupPeriod`. The payer's funds continue flowing to the provider during that window.

**Immediate termination (consent case)**: When the SP calls `terminateService(dataSetId, extraData)` with a valid payer EIP-712 signature, FWSS sets `lockupPeriod = 0` before calling `terminateRail`: `endEpoch = block.number` and the payer's streaming buffer is released immediately, along with the lifecycle reserve. A payer signature implies consent to releasing the lifecycle reserve and paying the terminate fee from `pending` in one step, so for underfunded payers this reverts (FilecoinPay blocks the lockup-period change) rather than falling back to the standard 30-day window.

The lockup reset and reserve release also run when the scaled termination fee and all pending earlier fees are zero.

CDN rails are not touched by `terminateService`. In the standard case they remain active through the PDP rail's 30-day lockup window; for well-funded payers in the immediate case the lockup window is zero so CDN settlement can proceed right away. When the dataset is subsequently deleted (`dataSetDeleted` callback), FWSS performs best-effort termination of the CDN rails. FilBeam must settle usage before deletion removes the data set record. On FilecoinPayV1 the unsettled fixed lock returns to the payer when the rails are settled after their 5-day lockup period. On FilecoinPayV2 the lock returns as soon as the rail closes.

Client-initiated termination of a zero-rate rail (a CDN rail called directly on FilecoinPay) is permitted because `isAccountLockupFullySettled` is trivially true when the payment rate is zero. For a non-zero-rate rail like the PDP rail, a client whose account has fallen behind on lockup settlement cannot call `FilecoinPay.terminateRail` directly. However, `terminateService` on FWSS still works for the payer, because FWSS is the caller of `terminateRail` in that path.

Data sets can also reach teardown without `terminateService` via the abandonment path; see below.

**FilecoinPayV2 data sets**

The service provider can submit the payer's signature to end service immediately for the scaled termination fee.
The payer alone can end service immediately for the current rate times `DEFAULT_LOCKUP_PERIOD` (30 days).
A scheduled removal changes that amount when the next proving period updates the rate.
Both paths leave CDN rails for `terminateCDNService` or `dataSetDeleted`.

FWSS reads the PDP rail once and resolves payment held by earlier settlements even if settlement cannot advance.
It pays the held amount with the charge if that period was proven and unlocks it otherwise.
The same script terminates the rail.
The callback pays proven funded epochs and refunds other funded epochs, including any open period that can no longer receive a proof.
FilecoinPayV2 pays debt for epochs beyond the funded range from the remaining lock, without checking proofs, and returns the rest to the payer.
After a payer-only exit that debt can consume the termination fee reserve.

When the service provider calls `terminateService` without a signature, FWSS sets `pdpEndEpoch` to the request block plus `DEFAULT_LOCKUP_PERIOD`.
The provider can still prove before that epoch.
FWSS rejects new additions and removal requests during notice.
Removals already scheduled can change the rate before the deadline.
A rate change still requires a fully funded settlement.
The payer can end the notice early without a second notice charge.
A signed exit still pays the termination fee.

At or after `pdpEndEpoch`, anyone can call `terminateService` with empty extra data to close the PDP rail without a fee.
Proofs stop at the deadline, regardless of transaction ordering in that block.
Deletion requires the PDP rail to be gone.
Late finalization preserves the scheduled end and the callback refunds funded accrual past that epoch.
The rail continues to contribute to the account drain rate until someone closes it.
If funding runs out, FilecoinPayV2 calculates debt through the actual close block, including epochs past the scheduled end.

FWSS emits `ServiceTerminated` on a termination request, including the start of notice.
Finalizing an expired notice does not emit a second request.
Use FilecoinPayV2's `RailTerminated` for the actual close block.
Only FilecoinPayV1 uses `PDPPaymentTerminated`.
The payer can also terminate directly on FilecoinPayV2, bypassing the callback and forfeiting the entire rail balance to the payee.
The next `terminateService`, proof, `nextProvingPeriod` or `dataSetDeleted` that detects the missing rail clears the recorded locks without another payout.
A proof that detects the exit must still pass the challenge and deadline checks and earns nothing.
FWSS rejects new pieces, scheduled removals and proofs once it records the end.
`dataSetDeleted` reads both CDN rails together and closes any still open in one script. Each successful close returns the remaining lock to the payer immediately. If a close fails, deletion reverts and the data set record stays.
When an inactive data set has a live PDP rail and no termination scheduled, `dataSetDeleted` closes the PDP rail without a termination fee.
FWSS resolves held payment according to proofs and releases the rest of the rail balance, including its locks, before termination so it cannot pay unproven debt.
The settlement callback pays proven funded epochs and refunds other funded epochs.
FWSS emits `DataSetAbandoned` before attempting to close the CDN rails.

### Batched detection of closed FilecoinPayV2 PDP rails

Anyone can call `sweepTerminatedRails(uint256[] dataSetIds)` to record direct payer exits without waiting for a proof or a request from either party.
Pass nonzero data set IDs in strictly increasing order.
A zero, duplicate or out-of-order ID reverts the batch before FWSS calls FilecoinPayV2.
FWSS skips unknown or deleted data sets, FilecoinPayV1 rails and records whose end has arrived with both locks already clear.
It reads the remaining PDP rails in one FilecoinPayV2 script under the `NONE` scope and skips the call if none remain.
For each missing rail, FWSS clears the lifecycle reserve and rate lockup and sets `pdpEndEpoch` to the detection block or an earlier scheduled end.
Use FilecoinPayV2's `RailTerminated` for the actual close block.
The sweep makes no payments, leaves CDN rails and data sets intact, and never closes a live rail, even after the notice deadline.
Call `terminateService` separately to finalize an expired notice.

### Dataset Deletion Requirements

**FilecoinPayV2 data sets**

Close the PDP rail before calling `deleteDataSet`, or use the abandonment path if the data set is inactive and no termination is scheduled.
If the provider gave notice, call `terminateService` again at or after the deadline to close a rail that is still live.
A closed rail needs no further settlement.
Settle any outstanding CDN usage before deletion removes the data set record.

**FilecoinPayV1 data sets**

Dataset deletion (`dataSetDeleted`) requires the payment rail to be fully settled before the dataset can be removed:

```
require(settledUpTo >= endEpoch, RailNotFullySettled)
```

**Rationale**: The `validatePayment()` callback reads dataset state (proving status, periods proven) to calculate payment amounts. If the dataset is deleted before settlement completes, `validatePayment()` cannot function, forcing clients to use `settleTerminatedRailWithoutValidation()` which pays the full amount regardless of proof status.

**Implications**:

- Providers must wait for settlement to complete before deleting datasets
- Clients can always settle rails (with zero payment for unproven periods) once deadlines pass
- Dataset deletion timing is controlled by proving period deadlines, not just the lockup period

**Timing**: To delete a dataset after termination:
1. Wait for `block.number >= pdpEndEpoch` (lockup period elapsed)
2. Wait for all proving period deadlines within the lockup to pass
3. Call `settleRail()` to complete settlement (rail may auto-finalize)
4. Call `deleteDataSet()` to remove the dataset

For well-funded payers in the immediate termination case (`lockupPeriod = 0`, so `endEpoch = block.number`), steps 1–4 can all be batched into a single transaction: `terminateService` → `settleRail` → `deleteDataSet`.

**State cleared**: The `dataSetDeleted` callback removes `dataSetInfo`, `provingDeadlines`, `provenThisPeriod`, `provingActivationEpoch`, `railToDataSet[pdpRailId]`, the dataset's entry in `clientDataSets[payer]`, and all `dataSetMetadata` entries. `clientNonces[payer][nonce]` is **not** cleared. It is retained to prevent replay of authorization signatures.

**CDN rails are not checked**: The settled-up-to requirement above and the `pdpEndEpoch` checks in the timing list both apply to the PDP rail only. FWSS does not verify CDN rail termination or settlement before allowing dataset deletion, because it does not track the CDN rails' `endEpoch` (there is no validator callback to set it). In the normal flow this is safe: CDN rails are terminated as part of the `dataSetDeleted` callback itself.

**Abandonment path**: When `pdpEndEpoch == 0` (the SP never called `terminateService`), the data set can still be deleted once inactive for `INACTIVITY_WINDOW` (30 days from `lastProvenEpoch`, or from `provingActivationEpoch` for activated-but-never-proven data sets). PDPVerifier gates this: SP-only within the window, permissionless after. FWSS layers its own `_verifyInactivity` check on top so the SP cannot use this path to skip `terminateService` on an active data set. Inline teardown via `LibRails.abandonRails` settles the PDP rail (advancing through unproven epochs via the pre-activation short-circuit), releases the lifecycle reserve back to the payer, terminates the rail, and best-efforts the CDN rails. The SP forfeits any pending one-time op-fees; this is intentional, since the SP walked away. For well-funded payers the lockup period is zeroed before termination, releasing the streaming buffer immediately. For underfunded payers the lockup period cannot be zeroed, so the PDP rail retains its default 30-day window and the streaming buffer is released only after that window elapses.

## CDN Payment Rails

Datasets with CDN support have three payment rails: a **PDP rail** for storage proving, and two **CDN rails** for content delivery:

- **Cache-miss rail** (`cacheMissRailId`): Pays to the storage provider (SP) for origin fetches
- **Bandwidth rail** (`cdnRailId`): Pays to the FilBeam beneficiary address (immutably set at deployment)

Both CDN rails have `paymentRate = 0` and use fixed lockup for one-time payments based on usage.
At dataset creation the cache-miss rail is seeded with **0.3 USDFC** and the CDN rail with **0.7 USDFC**.
The **5-day lockup period** after deletion applies only to FilecoinPayV1.
On FilecoinPayV2, FWSS attempts to close each remaining CDN rail during deletion.

### Payment Models

PDP and CDN rails use fundamentally different payment models:

**PDP rail**: Uses proof-based settlement. FWSS acts as validator, receiving callbacks to verify that storage proofs were submitted before authorizing payment. Settlement amounts depend on proving status.

**CDN rails**: Use usage-based settlement via one-time payments. No validator is set. The FilBeam controller calculates payment amounts based on actual egress metrics and calls `settleFilBeamPaymentRails()` on FWSS, which executes one-time payments from the fixed lockup. This decouples CDN payment logic from the proof-based model used for storage.

### CDN Rail Operations

**Top-up**: Clients call `topUpCDNPaymentRails()` on FWSS to increase their CDN fixed lockup, which extends their egress allowance.

**Settlement**: The FilBeam controller calls `settleFilBeamPaymentRails()` on FWSS to execute one-time payments based on usage data. This is the intended settlement path.

**Termination**: The intended path is `terminateCDNService()` on FWSS, which terminates both CDN rails and clears the `withCDN` metadata.

### Direct FilecoinPay Access

On FilecoinPayV1, the payer can call `terminateRail()` directly because CDN rails have no validator and their rate is zero.
On FilecoinPayV2, the payer can close either rail with `TERMINATERAILBY`, forfeiting its balance to the recipient.

### CDN Metadata Synchronization

FWSS tracks CDN-enabled datasets using a `withCDN` metadata key. This metadata is set when CDN rails are created and deleted when CDN service is terminated through FWSS.

If CDN rails are terminated directly via FilecoinPay (bypassing FWSS), the `withCDN` metadata remains set because FWSS receives no callback. This creates an out-of-sync state where FWSS believes CDN is active but the underlying rails are terminated or finalized. Subsequent CDN operations (`topUpCDNPaymentRails`, `settleFilBeamPaymentRails`) will fail when they attempt to interact with the inactive rails.

Dataset deletion clears the metadata after FWSS attempts to close any remaining CDN rails.

### Service Termination

`terminateService` only affects the PDP rail.
FilBeam must settle usage before deletion removes the data set record.
On FilecoinPayV1, FWSS attempts to terminate both CDN rails during deletion. After normal deletion, the remaining balance returns to the payer when the rails are settled after their 5-day lockup period.
On FilecoinPayV2, `terminateCDNService` and `dataSetDeleted` close the remaining rails together and return their unused locks to the payer. If a close fails, the transaction reverts and preserves the metadata for a retry.

## Contract Architecture

FWSS is composed of multiple independently-deployed contracts connected by on-chain references. Understanding the coupling between these contracts is essential for reasoning about upgradeability, failure recovery, and migration.

### System Diagram

```mermaid
flowchart TB
  PDPV["PDPVerifier (UUPS proxy)"]
  FWSS["FilecoinWarmStorageService (UUPS proxy)"]
  FPV["FilecoinPayV1 (immutable)"]
  FPV2["FilecoinPayV2 (immutable)"]
  SPR["ServiceProviderRegistry (UUPS proxy)"]
  SKR["SessionKeyRegistry (immutable)"]
  SV["StateView (immutable)"]
  USDFC["USDFC Token (immutable ERC20)"]

  PDPV -->|PDPListener callbacks| FWSS
  FWSS -->|createRail, modifyRailPayment| FPV
  FWSS -->|executeScript: create rails for FilecoinPayV2 terms| FPV2
  FPV -->|IValidator: validatePayment, railTerminated| FWSS
  FWSS -->|getProviderIdByAddress, getProviderPayee| SPR
  FWSS -->|authorizationExpiry| SKR
  SV -->|read-only queries| FWSS
  FWSS -.->|references| USDFC
  FPV -.->|references| USDFC
```

Solid arrows indicate call direction. Dashed arrows indicate token references. Bidirectional arrows between FWSS and FilecoinPayV1 reflect the callback pattern: FWSS calls FilecoinPayV1 to manage rails, and FilecoinPayV1 calls back into FWSS (as an IValidator) during settlement and termination.

### Contract Inventory

| Contract | Upgradeable? | Pattern | Key Role |
|---|---|---|---|
| FilecoinWarmStorageService | Yes | UUPS proxy | Orchestrator — manages datasets, pricing, proving lifecycle, and payment rail operations |
| PDPVerifier | Yes | UUPS proxy | Proof-of-data-possession verification; drives dataset lifecycle via PDPListener callbacks |
| ServiceProviderRegistry | Yes | UUPS proxy | Registry of providers, their capabilities, and payee addresses |
| FilecoinPayV1 | No | Immutable | Payment rails engine — deposits, lockups, streaming settlement, rate changes |
| SessionKeyRegistry | No | Immutable | Session key authorization; maps (user, signer, permission) → expiry |
| StateView | No | Immutable | Read-only view contract for efficient external state queries against FWSS; after the dispatcher transition the FWSS proxy serves the same methods through `FWSSViewModule` |
| [USDFC Token](https://docs.secured.finance/usdfc-stablecoin/overview) | No | Immutable ERC20 | External stablecoin; payment token for all storage and CDN settlements |

### Upgrade Mechanism

FWSS, PDPVerifier, and ServiceProviderRegistry follow the Universal Upgradeable Proxy Standard (UUPS, [ERC-1822](https://eips.ethereum.org/EIPS/eip-1822)), a proxy pattern where the upgrade logic lives in the implementation contract rather than the proxy. The proxy delegates all calls to the current implementation, and only the implementation can authorize a switch to a new one. See the [OpenZeppelin UUPS guide](https://docs.openzeppelin.com/contracts/5.x/api/proxy#UUPSUpgradeable) for details.

On top of the standard UUPS pattern, all three contracts implement the same home-grown **two-step announce-then-upgrade** pattern. The owner first calls `announcePlannedUpgrade(PlannedUpgrade)` with the address of the new implementation (`PlannedUpgrade.nextImplementation`) and a future block number (`PlannedUpgrade.afterEpoch`). The upgrade cannot execute until that block number is reached.  The minimum delay is at least 1 block.  When [`upgradeToAndCall`](https://docs.openzeppelin.com/contracts/5.x/api/proxy#UUPSUpgradeable-upgradeToAndCall-address-bytes-) is later invoked, the internal `_authorizeUpgrade` guard verifies the implementation matches the announcement and the delay has elapsed:

```solidity
function announcePlannedUpgrade(PlannedUpgrade calldata plannedUpgrade) external onlyOwner {
    require(plannedUpgrade.nextImplementation.code.length > 3000); // Prevent accidental upgrades to empty or trivially small implementations.
    require(plannedUpgrade.afterEpoch > block.number); // plannedUpgrade.afterEpoch  must be at least one block later than `block.number`.  The delay is intended to give users time to review the announced implementation before it takes effect.
    nextUpgrade = plannedUpgrade;
    emit UpgradeAnnounced(plannedUpgrade);
}

function _authorizeUpgrade(address newImplementation) internal override onlyOwner {
    require(newImplementation == nextUpgrade.nextImplementation);
    require(block.number >= nextUpgrade.afterEpoch);
    delete nextUpgrade;
}
```
_(This is from the v1.4.0 [`FilecoinWarmStorageService.sol:429-448`](https://github.com/FilOzone/filecoin-services/blob/4cbbea4a4f7da51ad674a1d9d122c6e677acfbec/service_contracts/src/FilecoinWarmStorageService.sol#L429-L448).)_

A successful `_authorizeUpgrade` call will enable the old implementation to set the `newImplementation` address on the proxy, effectively completing the upgrade.

### Immutable Reference Coupling

The FWSS constructor sets several **immutable addresses** that are baked into the implementation bytecode at deploy time:

- `pdpVerifierAddress` — PDPVerifier proxy
- `paymentsContractAddress` — FilecoinPayV1
- `usdfcTokenAddress` — [USDFC token](https://docs.secured.finance/usdfc-stablecoin/deployed-contracts) (external)
- `filBeamBeneficiaryAddress` — CDN beneficiary
- `serviceProviderRegistry` — ServiceProviderRegistry proxy
- `sessionKeyRegistry` — SessionKeyRegistry

Because these are Solidity `immutable` variables, they live in the deployed bytecode rather than in proxy storage. In a UUPS proxy, upgrading the implementation contract replaces the bytecode, so a new implementation can carry different immutable values. Changing any reference therefore requires deploying a new implementation and executing the [two-step upgrade](#upgrade-process).

**Proxy vs. non-proxy references.** References to proxy contracts (PDPVerifier, ServiceProviderRegistry) are **resilient**: those contracts upgrade their own logic independently without requiring any change to FWSS. The FWSS immutable address points at the proxy, which remains stable across upgrades.

References to non-proxy contracts (FilecoinPayV1, SessionKeyRegistry) are **rigid**: replacing them requires a new FWSS implementation carrying the new address, plus the two-step upgrade. State held in the old contract (rail balances, lockups, session key authorizations) is **orphaned** — it cannot be migrated automatically and must be handled explicitly.

**StateView reference.** Unlike the references above, FWSS holds its StateView address in a **storage variable** (`viewContractAddress`), not an immutable. The owner can update it at any time via `setViewContract()` without an FWSS upgrade. It can also be set during an upgrade via the `migrate()` function. External callers (e.g., Synapse) discover the current StateView by reading `viewContractAddress()` from the FWSS proxy. After the ERC-8167 dispatcher transition, `viewContractAddress()` returns the FWSS proxy itself, which serves the view methods; the storage slot keeps the last StateView address.

### Data Flows

The following sequences describe the primary cross-contract call paths.

```mermaid
sequenceDiagram
  participant Caller as Any Caller
  participant Client
  participant SP as Storage Provider
  participant PDPVerifier
  participant FWSS
  participant ServiceProviderRegistry
  participant FilecoinPayV1
  participant FilecoinPayV2

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 1. Dataset Creation
    Client->>SP: signed EIP-712 authorization (extraData)
    SP->>PDPVerifier: createDataSet(listener, extraData)
    PDPVerifier->>FWSS: dataSetCreated callback (extraData)
    Note over FWSS: verify client EIP-712 signature
    FWSS->>ServiceProviderRegistry: getProviderPayee(providerId)
    ServiceProviderRegistry-->>FWSS: payee address
    alt FilecoinPayV2 storage terms
      FWSS->>FilecoinPayV2: executeScript(MODIFY_RAILS, createRail + lock per rail, disburse creation fee)
      FilecoinPayV2-->>FWSS: rails created
    else FilecoinPayV1 storage terms
      FWSS->>FilecoinPayV1: createRail(client, payee, ...)
      FilecoinPayV1-->>FWSS: rail created
    end
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 2. Piece Addition
    Client->>SP: signed EIP-712 authorization (extraData)
    SP->>PDPVerifier: addPieces(setId, pieces, extraData)
    PDPVerifier->>FWSS: piecesAdded callback (extraData)
    Note over FWSS: verify client EIP-712 signature
    Note over FWSS: recalculate rate from new total size
    FWSS->>FilecoinPayV1: modifyRailPayment(railId, newRate)
    FilecoinPayV1-->>FWSS: rate updated
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 3. Schedule Deletions
    Client->>SP: signed EIP-712 authorization (extraData)
    SP->>PDPVerifier: schedulePieceDeletions(setId, pieceIds, extraData)
    PDPVerifier->>FWSS: piecesScheduledRemove callback (extraData)
    Note over FWSS: verify client EIP-712 signature
    Note over FWSS: mark removals pending (rate update deferred to next proving period)
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 4. Settlement
    Caller->>FilecoinPayV1: settleRail(railId)
    FilecoinPayV1->>FWSS: validatePayment(railId, fromEpoch, toEpoch)
    Note over FWSS: find proven periods in range
    FWSS-->>FilecoinPayV1: ValidationResult(modifiedAmount, settleUpto)
    Note over FilecoinPayV1: pay modifiedAmount, advance settledUpTo
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 5. Proving
    SP->>PDPVerifier: provePossession(proof, ...)
    Note over PDPVerifier: verify proof
    PDPVerifier->>FWSS: possessionProven callback
    Note over FWSS: record proof for current proving period
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 6. Next Proving Period
    SP->>PDPVerifier: nextProvingPeriod(setId)
    PDPVerifier->>FWSS: nextProvingPeriod callback
    Note over FWSS: if removals are pending or fees are due
    Note over FWSS: recalculate rate from new total size
    FWSS->>FilecoinPayV1: modifyRailPayment(railId, newRate)
    FilecoinPayV1-->>FWSS: rate updated
  end

  rect rgba(248, 248, 248, 0.2)
    Note over Client: 7. Termination
    Client->>FWSS: (unilateral) terminateService(datasetId)
    SP->>FWSS: (unilateral) terminateService(datasetId)
    SP->>FWSS: (consent) terminateService(datasetId, payerSignature)
    FWSS->>FilecoinPayV1: terminateRail(railId)
    FilecoinPayV1-->>FWSS: rail terminated
    Note over FilecoinPayV1: unilateral enters 30-day lockup<br/>consent sets endEpoch = block.number
  end
```

## Failure Scenarios and Migration Strategy

Each contract in the system could contain a flaw — a logic bug, storage corruption, or an exploitable vulnerability. The impact of a flaw and the available remediation options depend on whether the contract is upgradeable and how tightly it is coupled to the rest of the system. This section frames the analysis for each component; concrete migration mechanisms are marked as TODOs pending further design work.

### PDPVerifier

PDPVerifier is currently a UUPS proxy. The long-term goal is for PDPVerifier to become immutable once the contract has been sufficiently hardened, but at this stage upgradeability is retained to allow correcting security bugs without redeploying the entire system.

Most flaws in PDPVerifier logic can be corrected by deploying a new implementation and executing the two-step upgrade. Because FWSS holds an immutable reference to the PDPVerifier proxy address (not the implementation), the upgrade is **transparent to FWSS** — no changes to FWSS are required.

**When a PDPVerifier fix requires a new FWSS implementation.** Not all fixes are transparent. FWSS implements the `PDPListener` callback interface (defined in PDPVerifier's codebase) and calls `IPDPVerifier.getDataSetLeafCount()` on PDPVerifier directly. If a fix requires changing the `PDPListener` callback signatures, adding new required callback methods, or altering shared types like `Cids.Cid`, FWSS must also be upgraded with a new implementation that matches the updated interface. In these cases, both upgrades must be coordinated.

**Impact assessment.** A PDPVerifier bug could corrupt proof records or allow invalid proofs, which would propagate incorrect settlement amounts through FWSS. Proxy storage persists across upgrades, so any storage corruption introduced by the flaw survives the fix. If the bug wrote incorrect data to storage slots, a post-upgrade migration step may be needed to repair the corrupted state.

**TODO:** Define emergency pause procedures for PDPVerifier. Document storage repair patterns for correcting corrupted proof records after an upgrade.

### FilecoinPayV1

FilecoinPayV1 is **not upgradeable**. It holds all payment rail state: balances, lockups, rate change queues, and settlement progress. A flaw in FilecoinPayV1 is the **hardest to remediate** because there is no in-place upgrade path. The response depends on severity:

**Logic bug or feature gap (incorrect settlement, rate miscalculation, new capability needed).** Deploy FilecoinPayV2, then upgrade FWSS to a **dual-reference implementation** carrying both FilecoinPayV1 and FilecoinPayV2 as immutable references. The new FWSS routes existing rails to v1 and new rails to v2. Existing v1 rails drain naturally through normal settlement and termination — no forced migration. An **opt-in migration path** allows clients and SPs to agree (with signed/verified authorization) to move to new rails: on-chain this means creating new datasets and rails in v2 pointing to the same data on the SP, then terminating the old v1 rails. This is more dramatic on-chain than it is to the user — from the client's and SP's perspective, accounting simply moves over. Users must re-approve USDFC spending allowances for the new contract.

**Catastrophic bug (funds at risk, exploitable).** The worst case. Emergency action may be required on v1 rails before the dual-reference approach can be deployed. Funds locked in existing rails must be settled or recovered from the old contract, potentially under time pressure.

**TODO:** Define emergency response procedures for the catastrophic case. Key decisions include: whether an emergency pause or withdrawal mechanism should be built into FilecoinPayV1 proactively, how to handle rails in mid-lockup under adversarial conditions, and emergency response timelines.

### FilecoinWarmStorageService

FWSS is a UUPS proxy. Most flaws in its logic can be corrected by deploying a new implementation and executing the two-step upgrade. Proxy storage (datasets, proving state, metadata) is preserved across upgrades.

**Impact assessment.** Because the constructor sets immutable references, a new implementation can simultaneously fix logic and change any contract reference (e.g., pointing to a new FilecoinPayV2 or SessionKeyRegistry). This makes FWSS the **pivot point** for system-wide migrations. However, storage layout must remain compatible between implementations — adding or reordering storage variables incorrectly can corrupt all persisted state.

**When a new implementation is not enough.** Several scenarios require more than a simple implementation swap:

- **Proxy storage corruption.** If a bug corrupts critical proxy storage slots — the ERC1967 implementation slot, the OwnableUpgradeable owner slot, or the Initializable version counter — the proxy can become permanently non-upgradeable. For example, if the owner is set to `address(0)`, the `onlyOwner` guard on `_authorizeUpgrade` rejects all callers, and no further upgrades can be authorized. Recovery would require deploying an entirely new FWSS proxy and migrating state.

- **IValidator interface constraint.** FilecoinPayV1 is immutable and calls FWSS through the `IValidator` interface (`validatePayment`, `railTerminated`). A new FWSS implementation must remain backwards-compatible with the existing `IValidator` signatures because FilecoinPayV1 cannot be updated. If a fix fundamentally requires changing the validation interface, it cannot be deployed without also replacing FilecoinPayV1.

- **Inherited storage corruption.** A new implementation inherits the proxy's existing storage. If a bug corrupted FWSS storage (e.g., the `railToDataSet` mapping or `DataSetInfo` entries), the new implementation inherits the corrupted data. Mismatches between FWSS state and FilecoinPayV1 rail state are particularly difficult because the FilecoinPayV1 side cannot be corrected. A new implementation can include migration logic to repair FWSS-side storage, but any state baked into FilecoinPayV1 rails (payee, token, validator address) is permanent.

**TODO:** Define post-upgrade data consistency checks. Document storage layout compatibility requirements and testing procedures for implementation upgrades.

### ServiceProviderRegistry

ServiceProviderRegistry is a UUPS proxy. Most flaws can be corrected via the two-step upgrade, transparent to FWSS. FWSS calls only two view functions on ServiceProviderRegistry — `getProviderIdByAddress` and `getProviderPayee` — both with simple signatures returning primitives. As long as these signatures are preserved, a new ServiceProviderRegistry implementation does not require FWSS changes. FWSS does not import any types from ServiceProviderRegistry.

**Impact assessment.** Provider registration data persists in proxy storage. Existing payment rails are not affected by registry changes because the payee address is baked into each rail at creation time — rails do not re-read the registry after creation. A registry flaw could affect new dataset creation (incorrect payee lookup) but not settlement of existing rails.

**When a new implementation is not enough.** The same proxy storage corruption risks apply as with any UUPS proxy — corruption of the owner or implementation slot renders the proxy non-upgradeable. Additionally, if a registry bug caused datasets to be created with incorrect payee addresses, fixing the registry only prevents new incorrect rails. Already-created rails have the wrong payee permanently baked into FilecoinPayV1, which is immutable. Those rails cannot be retroactively corrected. If the fix required changing the `getProviderIdByAddress` or `getProviderPayee` function signatures, FWSS would also need a new implementation to match.

**TODO:** Evaluate whether to add a pause mechanism to ServiceProviderRegistry to prevent new registrations during an incident.

### SessionKeyRegistry

SessionKeyRegistry is **not upgradeable**. It stores session key authorization mappings used for signature delegation.

**Impact assessment.** The impact of a SessionKeyRegistry flaw is relatively low compared to FilecoinPayV1 because it holds only authorization state, not funds. Replacing it requires a new FWSS implementation pointing to the new registry (plus the two-step upgrade). Users must re-register their session keys in the new contract. Existing datasets and rails are unaffected — session keys are only checked during dataset creation and piece operations, not during settlement or proving.

**TODO:** Evaluate a dual-registry transition period to allow users to migrate keys without a hard cutover. This could be implemented in FWSS (checking both old and new registries) or in the next SessionKeyRegistry itself (falling back to the previous registry for keys not yet migrated).

### StateView (FilecoinWarmStorageServiceStateView)

This section describes the v1.4.0 monolith. [After the dispatcher transition](#view-methods-after-the-dispatcher-transition), the FWSS proxy serves the view methods itself.

StateView is an **immutable**, auto-generated, read-only contract that queries FWSS storage via `extsload`. It provides ~40 view methods for off-chain callers. FWSS holds a mutable reference to its current StateView in a storage variable (`viewContractAddress`), which the owner can update at any time via `setViewContract()` without an FWSS upgrade.

StateView depends on FWSS's storage layout remaining stable — it reads specific storage slots via the auto-generated `FilecoinWarmStorageServiceStateInternalLibrary`. If FWSS storage layout changes, StateView (and the internal library) must be regenerated and redeployed to match.

Because StateView is a read-only contract that reads state from FWSS, **additive deploys are non-breaking**: a new StateView with additional view methods still reads the same underlying FWSS state. Consumers using an older StateView continue to work — they simply lack access to newly added methods. Only bug fixes require coercing consumers to switch to the new address, which is one reason FWSS holds the mutable `viewContractAddress` reference for discoverability. In practice, consumers like Synapse currently hard-wire the StateView address and bump it when a new version is released. This is low-risk given the simplicity of the contract.

**Impact assessment.** A StateView bug affects only read-only queries — it cannot corrupt FWSS state or affect settlement, proving, or any on-chain operations. The blast radius is limited to off-chain consumers that route queries through StateView.

**Remediation.** Deploy a new StateView contract pointing at the same FWSS proxy, then call `setViewContract()` on FWSS to update the reference. This is an owner-only call on the existing proxy and does **not** require an FWSS implementation upgrade. The repository no longer generates StateView, so build a fix from the v1.4.0 release tag. After the dispatcher transition this is no longer needed, because the proxy serves the view methods itself.

#### View Methods After the Dispatcher Transition

After the transition, the FWSS proxy serves the view methods through `FWSSViewModule`, generated from `FilecoinWarmStorageServiceStateLibrary` by `tools/generate_view_module.sh`, and `FWSSViewContractModule` makes `viewContractAddress()` return the proxy, so callers that discover the view contract through FWSS move over without a change. The deployed StateView keeps working, because `ExtsloadModule` still serves the storage reads it makes, as long as the storage layout it reads is unchanged.

A bug in a view method still affects only read-only queries. The fix is a josuke migration that routes the affected selectors to a corrected module, subject to the usual announce delay.

### Cross-Cutting Concerns

Several concerns apply to any multi-contract migration, regardless of which component is flawed.

- **Atomicity**: Multi-contract migrations cannot be atomic on-chain. If FWSS is upgraded to reference a new FilecoinPayV2 but users have not yet migrated their rails, there is a window where the system is partially operational.
- **Coordinated announcement epochs**: When multiple contracts must be upgraded in sequence, the `afterEpoch` delays should be coordinated so that all upgrades can execute in a single maintenance window.
- **Multisig flow**: All upgrades require owner authorization. If the owner is a multisig, the announce and execute steps each require separate multisig transactions with their own signing rounds.
- **Rollback constraints**: UUPS upgrades are not reversible without another upgrade cycle. If a new implementation introduces a regression, the fix requires deploying yet another implementation and waiting through the announcement delay.
- **Pre-upgrade testing**: New implementations should be tested against a fork of the live chain state to verify storage compatibility, correct immutable values, and expected behavior with existing data.
- **Storage layout violations**: Reordering, inserting, or removing storage variables in a new implementation shifts slot assignments, corrupting all persisted proxy state. The codebase mitigates this through an auto-generated [`FilecoinWarmStorageServiceLayout.sol`](https://github.com/FilOzone/filecoin-services/blob/main/service_contracts/src/lib/FilecoinWarmStorageServiceLayout.sol) that documents every storage slot position using `forge inspect`. CI ([`check-gen`](https://github.com/FilOzone/filecoin-services/blob/main/.github/workflows/check.yml)) regenerates this file on every run and fails if the output diverges from the checked-in version, making unintentional slot changes visible in review. Additionally, CI runs `josuke check`, which compares the storage every ERC-8167 module declares with each deployment `josuke.json` records, including the v1.4.0 monolith as `legacy`. This catches not only slot removals and reorderings but also type changes (e.g., `uint256` → `uint128`), offset repacking within the same slot that would silently corrupt proxy state, and two modules declaring different variables over the same storage. The contract source also includes explicit comments tying each variable to its layout slot. However, these are **detection** mechanisms — they surface layout drift in CI and pull-request diffs but do not structurally prevent a developer from reordering variables. The codebase does not use OpenZeppelin storage gaps (`uint256[50] __gap`) or ERC-7201 namespaced storage.
- **Backwards incompatibility of implementation contracts**: Removing or changing the signature of a public/external function in a new implementation breaks callers that depend on the old ABI — most critically FilecoinPayV1, which is immutable and calls FWSS through the `IValidator` interface. The codebase checks in ABI JSON files under [`service_contracts/abi/`](https://github.com/FilOzone/filecoin-services/tree/main/service_contracts/abi) and CI ([`check-abi`](https://github.com/FilOzone/filecoin-services/blob/main/.github/workflows/check.yml)) regenerates them on every run, failing if any ABI has changed. This ensures that any function addition, removal, or signature change is surfaced as a diff during code review. As with storage layout, this is a **detection** mechanism — it flags changes but does not structurally prevent a breaking removal.

**TODO:** Define concrete procedures for coordinated multi-contract upgrades. Document a pre-upgrade testing checklist. Specify rollback procedures and emergency response timelines. Evaluate adopting structural storage protections — such as OpenZeppelin storage gaps, [ERC-7201](https://eips.ethereum.org/EIPS/eip-7201) namespaced storage, [ERC-8042](https://eips.ethereum.org/EIPS/eip-8042), or the [Ithaca storage domain pattern](https://github.com/ithacaxyz/account/blob/ab0a493f04676abc71104623bcfcdede050da2ec/src/IthacaAccount.sol#L102) — for future contracts. Existing contracts will not be migrated to these patterns.

