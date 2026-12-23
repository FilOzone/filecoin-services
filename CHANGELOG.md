# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/)

## [Unreleased]

### Added

- Anyone can call `sweepTerminatedRails(uint256[])` with nonzero data set IDs in strictly increasing order to clear FWSS payment locks for PDP rails already closed on FilecoinPayV2.
- Storage terms gain a `payVersion` field: `0` is FilecoinPayV1, `1` is FilecoinPayV2.
  A data set created with FilecoinPayV2 terms opens its rails on FilecoinPayV2 in one script, with FWSS as the operator.
  The payer deposits the selected currency into FilecoinPayV2 and authorizes FWSS with `CREATE_RAIL`.
  In the same script FWSS locks the terminate fee and the CDN lockups on the new rails and pays the creation fee to the payee, and FilecoinPayV2 reverts the script when the balance is short.
  The stored rail IDs are FilecoinPayV2 rail hashes.
  Record zero and terms registered before the field existed read `0`, so their data sets stay on FilecoinPayV1 as before.
- The FWSS ABI adds `DataSetIdTooLarge` and `UnsupportedPayVersion`.

### Changed

- **Breaking ABI:** `StorageTerms` appends `uint8 payVersion`, which changes the selectors of `registerStorageTerms` and `getStorageTermsId`, the return data of `getStorageTerms`, and the `StorageTermsRegistered` event.
  Terms IDs now hash under `filecoin.FWSS.StorageTerms.v2` with `payVersion` appended, so `getStorageTermsId` no longer returns the 1.6.0 ID of a definition.
  Records registered under 1.6.0 keep their IDs; record zero is unaffected.
- FilecoinPayV2 data sets keep no lifecycle reserve to refill: FWSS pays each one-time fee to the payee when it arises.
  Their PDP rail keeps only the scaled terminate fee locked, which `lifecycleReserveBalance` reports, and `pendingOneTimePayments` stays zero.
  Scheduling piece removals pays its fee with a lock and a disburse on the PDP rail, so payment the rail already holds stays.
  A payer balance short of a fee reverts with FilecoinPayV2 `InsufficientBalance`.
- Adding pieces to a FilecoinPayV2 data set sets its PDP rail rate in one script that needs no grant from the payer, as FilecoinPayV1 rails do.
  The script locks a month of the rate (`rate × DEFAULT_LOCKUP_PERIOD`) on the PDP rail, moves that lock when the rate changes, and pays the add fee to the payee.
  A rate that drops after processed deletions unlocks the difference.
  A payer short of the lock or the fee reverts with FilecoinPayV2 `InsufficientBalance`, and a payer whose balance has run out reverts with `Behind`.
  A rate above FilecoinPayV2's `uint88` reverts with the new `RateTooLarge` error.
  `DataSetInfo` records that lock in a new `pdpRateLockup` field at relative slot 12, so the `settleRail` callback counts neither the reserve nor the lock as held payment without reading the rail.
- After piece removals, `nextProvingPeriod` on a FilecoinPayV2 data set sets its PDP rail rate on FilecoinPayV2 for the remaining leaf count and unlocks the lock difference, instead of calling FilecoinPayV1 and reverting.
  The rate change settles the rail first, so the `settleRail` callback arbitrates the epochs since the last settlement at the old rate.
  When the rail already has that rate, set by a later `piecesAdded` or kept by rounding, `nextProvingPeriod` leaves the rail alone, so a payer who is behind does not block proving.
- On FilecoinPayV2, `terminateService` closes the PDP rail immediately with payer consent or when the payer leaves alone.
  FWSS pays the termination fee with consent or the 30-day rate lock when the payer leaves alone.
  One script releases earlier held payment according to proofs and terminates the rail.
  FilecoinPayV2 settles funded epochs, pays any outstanding debt from the remaining lock and refunds the rest.
  Debt can consume the lifecycle reserve after the notice payment.
  Use FilecoinPayV2's `RailTerminated` for the close block.
  FWSS keeps `PDPPaymentTerminated` for FilecoinPayV1 only.
- A provider calling `terminateService` alone on FilecoinPayV2 starts 30 days of notice.
  The provider can prove until the deadline and the payer can leave early without a notice charge.
  Anyone can call `terminateService` with empty extra data at or after the deadline to close the PDP rail.
  The callback refunds funded accrual past the deadline, but FilecoinPayV2 can still pay debt through the actual close block.
  Deletion waits for the PDP rail to close.
- FWSS detects a direct payer exit on FilecoinPayV2 during termination, proving or deletion.
- On FilecoinPayV2, `dataSetDeleted` reads both CDN rails together and closes any still open in one script.
  Each successful close returns the unused lock to the payer immediately.
  Deletion reverts if a rail that is still open fails to close.
- On FilecoinPayV2, `dataSetDeleted` can close an abandoned PDP rail after inactivity when no termination is scheduled.
  FWSS releases the lifecycle reserve and rate lock to the payer, settles only proven epochs and charges no termination fee.
  FWSS emits `DataSetAbandoned`.
- `retargetDataSetPayee` reverts with `UnsupportedPayVersion` for FilecoinPayV2 data sets, which keep paying the payee they were created with.
- FWSS skips the empty proof bitmap when deleting a data set in the block that activated proving.
- FWSS builds against FilecoinPayV2 `02d13a8`.
  FWSS uses `MODIFY_RAILS` for scripts that modify FilecoinPayV2 rails and the payer still authorizes FWSS with `CREATE_RAIL`.
  `terminateCDNService` closes all active CDN rails in one script. If a close fails, the transaction reverts and keeps `withCDN` for a retry.
  FilecoinPayV2 keeps 1/50 of every payout in FIL, WFIL and USDFC and 1/25 in other tokens, so the payee receives each payout less that fee, while FWSS events report the full amount.
  When the payer terminates a PDP rail on FilecoinPayV2 directly, FilecoinPayV2 skips the `settleRail` callback and pays the payee the whole rail balance, proven or not, and FWSS emits no `PDPPaymentSettled` for it.
  FilecoinPayV2's constructor now takes the WFIL and USDFC token addresses.
  FilecoinPayV2 renumbered its permission bits and script opcodes, so off-chain code that grants `CREATE_RAIL` or builds scripts must take them from this release.

### Fixed

- `LibSignatureVerification.recoverSigner` reverts with `SignatureRecoveryFailed()` when a signature recovers to the zero address, so FWSS never looks up `address(0)` as a session key. `ServiceProviderRegistry` already rejected this case.
- `ExampleSponsoredDataSetFactory.initDataSet` reverts with `ZeroCurator()` for a zero curator, which had left the clone open to a second `initialize` and logged in `address(0)` as a session key. The factory's implementation contract can no longer be initialized, so it cannot be used as a migration successor.

## [1.7.0] - SP Payee and Worker Rotation

This contract-stack release lets a storage provider rotate its worker and payee wallets without moving its data sets. It upgrades ServiceProviderRegistry and PDPVerifier alongside FilecoinWarmStorageService (FWSS); the proxy addresses do not change. Upgrade the contracts in this order on each network: ServiceProviderRegistry, then PDPVerifier, then FWSS.

| Component | Version | Upgrade classification |
|---|---|---|
| Stack (`filecoin-services`) | `v1.7.0` | Routine |
| `FilecoinWarmStorageService` | `1.7.0` | Josuke migration |
| `ServiceProviderRegistry` | `1.3.0` | UUPS upgrade |
| `PDPVerifier` | `3.6.0` | UUPS upgrade ([FilOzone/pdp v3.6.0](https://github.com/FilOzone/pdp/releases/tag/v3.6.0)) |

### Deployment / Rollout Status

Rollout status, network-by-network addresses, announcement and execution epochs, transaction links, and validation evidence are tracked on the [v1.7.0 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.7.0). The proxy addresses remain unchanged.

### Added

- `ServiceProviderRegistry.changeServiceProvider(providerId, newServiceProvider)` rotates a provider's worker. The current payee or the registry owner can call it; the worker cannot rotate itself. Former workers stay mapped to the provider ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- `ServiceProviderRegistry.changePayee(providerId, newPayee)` lets the registry owner change a provider's payee as a vetted recovery path ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- `ServiceProviderRegistry.isAuthorizedWorker(registrationAddress, attemptedAddress)` resolves the current worker for the provider address recorded on a data set, including a former worker. PDPVerifier and FWSS use it for storage-provider authorization. Also adds `getProviderIdByWorkerAddress`, the `PayeeChanged` and `ServiceProviderChanged` events, and `providerActionNonce` ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- `retargetDataSetPayee(dataSetId)` on FWSS moves a live data set's PDP and cache-miss rails to the registry's current payee. The current worker calls it after `changePayee`. The old rails are zeroed, not terminated, and replacements with the same rate and lockup are opened; the CDN rail is unchanged. Emits `DataSetPayeeRetargeted` ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).

### Changed

- FWSS authorizes storage-provider calls on existing data sets through `isAuthorizedWorker`, so the provider's current worker can act on data sets created under a previous worker. Creating a data set requires the current worker ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- `FWSSAuthorizationModule` takes the ServiceProviderRegistry address as a constructor argument ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- Removing a provider registration now requires the payee: `removeProvider()` checks that the caller is the payee, and `removeProvider(providerId, signature)` lets the payee remove it with an optional EIP-712 signature. An address left mapped to an inactive provider can register again ([#674](https://github.com/FilOzone/filecoin-services/pull/674)).
- `lib/pdp` moves to PDPVerifier 3.6.0, which authorizes storage-provider calls through the registry, enforces FRC-0069 PieceCIDv2 sizing in `addPieces()`, and removes the 2,000-piece pending-removal limit and its `MAX_ENQUEUED_REMOVALS()` getter ([FilOzone/pdp v3.6.0](https://github.com/FilOzone/pdp/releases/tag/v3.6.0)).

## [1.6.0] - FWSS Storage Terms and Piece Metadata Cleanup

This contract-stack release adds owner-registered storage terms to FilecoinWarmStorageService (FWSS), so each data set selects an immutable currency and price at creation, and takes legacy piece metadata cleanup out of the proving path. It is the first upgrade delivered as a josuke migration on the ERC-8167 dispatcher. The FWSS proxy addresses do not change.

| Component | Version | Upgrade classification |
|---|---|---|
| Stack (`filecoin-services`) | `v1.6.0` | Routine |
| `FilecoinWarmStorageService` | `1.6.0` | Josuke migration (via `FWSSStorageTermsMigration`) |
| `PDPVerifier` | `3.5.0` | Unchanged |

### Deployment / Rollout Status

Rollout status, network-by-network addresses, announcement and execution epochs, transaction links, and validation evidence are tracked on the [v1.6.0 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.6.0). The FWSS proxy addresses remain unchanged.

### Added

- Added owner-registered, immutable storage terms selecting currency, decimals, price, and salt. The independent legacy definition uses record zero, while every ordinary definition—including the exact legacy tuple—uses its normal hash; ordinary terms can be disabled for new datasets without affecting existing ones ([#627](https://github.com/FilOzone/filecoin-services/issues/627), [#653](https://github.com/FilOzone/filecoin-services/pull/653)).
- Added terms-aware EIP-712 dataset creation using the existing creation scope, and V2 dataset getters exposing the selected terms while preserving deprecated getter ABIs. V2 listing uses `getClientDataSetsV2(client, offset, limit)` ([#653](https://github.com/FilOzone/filecoin-services/pull/653)).
- Added `FWSSPieceMetadataCleanupModule`, a temporary facet whose permissionless `cleanupLegacyPieceMetadata(bytes)` zeroes the piece metadata values, key lists and removal-queue entries that earlier versions left in storage ([#609](https://github.com/FilOzone/filecoin-services/issues/609), [#658](https://github.com/FilOzone/filecoin-services/pull/658)).
  It takes packed operations, including a separate data-slot operation for 32-byte keys, so off-chain tooling can clear the slots in storage-key order.
  Popping entries from a live data set's legacy queue sets `pieceRemovalsPending`, so the rate update the queue signalled still happens.
  A later release removes the facet once the legacy state is gone, which also drops `cleanupLegacyPieceMetadata` and its errors from the published FWSS ABI.
- `MultiMethodAuthorizer`, an example P256 and passkey authorizer for the FWSS `isAuthorized()` hook. It is an example contract and is not deployed as part of FWSS ([#587](https://github.com/FilOzone/filecoin-services/pull/587)).

### Changed

- Storage and dataset charges combine monthly before per-epoch rounding for every terms ID; fees and reserves use the selected currency's precision, and FilBeam remains USDFC-only ([#653](https://github.com/FilOzone/filecoin-services/pull/653)).
- The storage-terms upgrade targets an already-modular FWSS deployment. Announce and execute `FWSSStorageTermsMigration` wrapping the Josuke route migration to initialize legacy terms atomically; do not execute the raw route migration directly. Fresh deployments supply the legacy currency through initialization calldata ([#653](https://github.com/FilOzone/filecoin-services/pull/653)).
- `piecesScheduledRemove` no longer queues piece IDs for metadata cleanup; it sets `DataSetInfo.pieceRemovalsPending`, which the next `nextProvingPeriod` consumes to update the storage rate ([#609](https://github.com/FilOzone/filecoin-services/issues/609), [#658](https://github.com/FilOzone/filecoin-services/pull/658)).
  The field packs into unused bytes of `DataSetInfo` relative slot 10, so no slot moves.
  Piece metadata and removal-queue entries written by earlier versions stay in storage.
  A data set with a non-empty legacy queue gets the rate update at every `nextProvingPeriod` until `cleanupLegacyPieceMetadata` pops the queue, so pop the queues of live data sets first.

### Fixed

- Payer-signed termination now ends the payment window and releases reserves even when the termination fee rounds to zero and no earlier fees remain pending ([#653](https://github.com/FilOzone/filecoin-services/pull/653)).
- Termination that flushes pending fees keeps the rail's existing payment rate, so the new rounding no longer blocks termination for a payer in arrears with `LockupNotSettledRateChangeNotAllowed` ([#655](https://github.com/FilOzone/filecoin-services/pull/655)).
- `nextProvingPeriod` and `dataSetDeleted` no longer delete legacy piece metadata in a loop over the removal queue, so a long queue can no longer make them run out of gas ([#609](https://github.com/FilOzone/filecoin-services/issues/609), [#658](https://github.com/FilOzone/filecoin-services/pull/658)).


## [1.5.0] - FWSS ERC-8167 Dispatcher Transition

This contract-stack release moves FilecoinWarmStorageService (FWSS) from the v1.4.0 UUPS monolith to the upstream ERC-8167 dispatcher, which routes each function selector to a module. The FWSS proxy addresses do not change.

| Component | Version | Upgrade classification |
|---|---|---|
| Stack (`filecoin-services`) | `v1.5.0` | Routine |
| `FilecoinWarmStorageService` | `1.5.0` | One-time dispatcher transition |
| `PDPVerifier` | `3.5.0` | Unchanged |

### Deployment / Rollout Status

Rollout status, network-by-network addresses, announcement and execution epochs, transaction links, and validation evidence are tracked on the [v1.5.0 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.5.0). The FWSS proxy addresses remain unchanged.

### Changed

- The FWSS proxy now runs the unmodified upstream ERC-8167 dispatcher, pinned by code hash, instead of a UUPS implementation. Each FWSS method is served by a module, and josuke deploys the modules and the migration that installs their routes. The switch happens atomically in one delayed upgrade through `FWSSDispatcherTransition` ([#616](https://github.com/FilOzone/filecoin-services/pull/616), [#622](https://github.com/FilOzone/filecoin-services/pull/622)).
- The proxy serves the same FWSS methods as v1.4.0, apart from the UUPS and initializer methods that the dispatcher drops ([#611](https://github.com/FilOzone/filecoin-services/pull/611), [#613](https://github.com/FilOzone/filecoin-services/pull/613), [#623](https://github.com/FilOzone/filecoin-services/pull/623), [#624](https://github.com/FilOzone/filecoin-services/pull/624), [#625](https://github.com/FilOzone/filecoin-services/pull/625), [#628](https://github.com/FilOzone/filecoin-services/pull/628)).
- After the transition, FWSS upgrades are josuke migrations: `announceMigration(migration, delayEpochs)`, then `migrate(migration)`. `announceUpgradePlan` and `upgradeToAndCall` no longer apply ([#616](https://github.com/FilOzone/filecoin-services/pull/616)).
- After the transition, the FWSS proxy itself serves the methods previously defined in `FilecoinWarmStorageServiceStateView`, through `FWSSViewModule`. Until the transition executes on a network, keep reading through the StateView already deployed there. The repository no longer builds or deploys StateView ([#635](https://github.com/FilOzone/filecoin-services/pull/635), [#638](https://github.com/FilOzone/filecoin-services/pull/638)).

### Added

- `ExampleSponsoredDataSet`, an example smart-contract payer for a single data set ([#540](https://github.com/FilOzone/filecoin-services/pull/540), [#605](https://github.com/FilOzone/filecoin-services/pull/605)).

### Upgrade Notes

- FWSS storage moved into the shared `FWSSStorage` contract without layout changes. Slot 17 is renamed from `viewContractAddress` to `_viewContractAddress`; its position is unchanged ([#608](https://github.com/FilOzone/filecoin-services/pull/608), [#638](https://github.com/FilOzone/filecoin-services/pull/638)).
## [1.4.0] - FWSS Breaking Upgrade

This contract-stack release upgrades FilecoinWarmStorageService (FWSS) to v1.4.0 and updates the PDPVerifier integration baseline to v3.5.0.

| Component | Version | Upgrade classification |
|---|---|---|
| Stack (`filecoin-services`) | `v1.4.0` | Breaking |
| `FilecoinWarmStorageService` | `1.4.0` | Breaking implementation upgrade |
| `PDPVerifier` | `3.5.0` | Independent dependency upgrade |

### Deployment / Rollout Status

Rollout status, network-by-network implementation addresses, announcement and execution epochs, transaction links, and validation evidence are tracked on the [v1.4.0 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.4.0). The FWSS proxy addresses remain unchanged.

### Breaking Changes

- Newly added piece metadata is no longer persisted in FWSS contract storage and must instead be indexed from `PieceAdded` events. The `getPieceMetadata` and `getAllPieceMetadata` helpers have been removed from `FilecoinWarmStorageServiceStateView`, the state library, and their published ABIs. Existing on-chain piece metadata remains eligible for cleanup when pieces are removed ([#577](https://github.com/FilOzone/filecoin-services/pull/577)).
- Removed the deprecated FWSS `announcePlannedUpgrade` entry point and legacy absolute-epoch announcement tooling. Operators must use `announceUpgradePlan(nextImplementation, delayEpochs)` for future FWSS upgrades ([#554](https://github.com/FilOzone/filecoin-services/issues/554)).

- Recalibrated FWSS pricing because FIP-0115 increased the observed effective gas-price basis from roughly `250K` to `1.912M attoFIL/gas`, reducing the original 10× cost headroom to roughly 1.3–2×. The new prices also budget for the worst-case gas allowance of programmable data-set authorizers. The per-data-set proving fee increased from `0.024` to `0.12 USDFC/month`; add-pieces fees increased from `0.0005 + 0.0003 × pieces` to `0.008 + 0.003 × pieces`; removal scheduling increased from `0.002` to `0.007 USDFC`; termination increased from `0.00112` to `0.006 USDFC`; and the lifecycle reserve target and replenishment threshold increased from `0.10 / 0.005` to `0.50 / 0.025 USDFC`. The final proving fee accounts for the lower proving gas of the PDPVerifier changes shipping in the same upgrade window ([#583](https://github.com/FilOzone/filecoin-services/pull/583), [#592](https://github.com/FilOzone/filecoin-services/pull/592)).

### Added

- Added optional per-data-set programmable authorization through `IDataSetAuthorizer`. Payers can set, rotate, or clear an authorizer with `setDataSetAuthorizer`, and integrations can query it through `getDataSetAuthorizer`. Once configured, the authorizer becomes the sole authorization gate for adding pieces, scheduling removals, and signed service termination; data sets without an authorizer retain the existing payer and session-key behavior ([#536](https://github.com/FilOzone/filecoin-services/pull/536)).

- Allowed `addPieces` batches without piece metadata to encode both metadata outer arrays as empty, avoiding four calldata slots per piece ([#582](https://github.com/FilOzone/filecoin-services/pull/582)).

### Changed

- Increased FWSS `extraData` limits to support programmable ACL payloads: data-set creation increased from 4 KiB to 5 KiB, while removal scheduling and service termination increased from 256 bytes to 1 KiB ([#560](https://github.com/FilOzone/filecoin-services/pull/560)).

- Updated the PDPVerifier dependency and published ABI for the v3.5.0 integration surface ([#596](https://github.com/FilOzone/filecoin-services/pull/596)).

### Upgrade Notes

- The new one-time operation fees apply immediately to existing and new data sets. Existing data sets adopt the new proving rate on their next rate-touching operation: `piecesAdded`, `nextProvingPeriod` when processing removals or pending fees, or termination. The next fee-charging operation may also raise the lifecycle-reserve lockup toward `0.50 USDFC`; underfunded payers can therefore receive `InsufficientLockupFunds` until their FilecoinPay balance is topped up ([#583](https://github.com/FilOzone/filecoin-services/pull/583)).

## [1.3.1] - FWSS + ServiceProviderRegistry Upgrade

This contract-stack release upgrades FilecoinWarmStorageService (FWSS) to v1.3.1 and ServiceProviderRegistry to v1.2.0.

| Component | Version | Upgrade classification |
|---|---|---|
| Stack (`filecoin-services`) | `v1.3.1` | Routine |
| `FilecoinWarmStorageService` | `1.3.1` | Backward-compatible implementation upgrade |
| `ServiceProviderRegistry` | `1.2.0` | Backward-compatible implementation upgrade |

### Deployment / Rollout Status

Rollout status, network-by-network implementation addresses, announcement and execution epochs, transaction links, and validation evidence are tracked on the [v1.3.1 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.3.1). The FWSS and ServiceProviderRegistry proxy addresses remain unchanged.

### Added

- Added the `IFilecoinServiceMetadata` interface and implemented canonical `name()`, `description()`, and `homepage()` metadata on FWSS ([#551](https://github.com/FilOzone/filecoin-services/pull/551)).
- Added deployment bytecode metadata and verification tooling to detect configuration or artifact drift before rollout ([#530](https://github.com/FilOzone/filecoin-services/pull/530)).
- Published the FWSS library ABIs alongside the main contract ABI ([#522](https://github.com/FilOzone/filecoin-services/pull/522)).

### Changed

- Added `announceUpgradePlan(nextImplementation, delayEpochs)` to FWSS and ServiceProviderRegistry so an owner can schedule an upgrade relative to the current epoch. A zero delay is normalized to one epoch. The legacy `announcePlannedUpgrade` entry point remains available but is deprecated; current or past epochs are normalized to the next epoch instead of reverting ([#547](https://github.com/FilOzone/filecoin-services/pull/547)).
- Preserved the original proving-period timeline and proof history when a data set is reactivated, and bounded its challenge epoch to the canonical reactivation window ([9fde09c](https://github.com/FilOzone/filecoin-services/commit/9fde09c5ff2d7606338c1aaf5dfb34544f4e6a06), [#553](https://github.com/FilOzone/filecoin-services/pull/553)).

### Fixed

- Fixed a lifecycle reserve underflow in `Rails.updateStorageRates()` that could cause `nextProvingPeriod` to fail ([#521](https://github.com/FilOzone/filecoin-services/pull/521)).
- Allowed abandonment and consent-based termination to complete for underfunded payers. When a zero lockup period cannot be set, the lifecycle reserve is released while the PDP rail retains its default 30-day lockup period ([#520](https://github.com/FilOzone/filecoin-services/pull/520)).
- Settled pre-activation payment segments at zero payment so FilecoinPay can advance settlement through the proving-activation boundary ([8025fe3](https://github.com/FilOzone/filecoin-services/commit/8025fe300fc02d681a192d646484d7d217a12eda), [#545](https://github.com/FilOzone/filecoin-services/pull/545)).
- Cleared scheduled piece-metadata removals when a data set is deleted ([#543](https://github.com/FilOzone/filecoin-services/pull/543)).

### Operations and Documentation

- Added an operational event communications runbook ([#542](https://github.com/FilOzone/filecoin-services/pull/542)).
- Updated the FWSS upgrade checklist, documented the v1.3.0 pricing rationale and measurement harness, switched deployment verification to the maintained Filfox package, and removed stale service-contract helper scripts ([#508](https://github.com/FilOzone/filecoin-services/pull/508), [#537](https://github.com/FilOzone/filecoin-services/pull/537), [#532](https://github.com/FilOzone/filecoin-services/pull/532), [#538](https://github.com/FilOzone/filecoin-services/pull/538)).

### Upgrade Notes

- Existing FWSS and ServiceProviderRegistry integrations continue using the same proxy addresses.
- The first rollout of these implementations must use the legacy `announcePlannedUpgrade` entry point. After the proxies have been upgraded, operators should use `announceUpgradePlan` for future announcements.
- The legacy announcement entry point remains in the ABI for compatibility and rollback operations, but integrations should migrate to the relative-delay method.

## [1.3.0] - FWSS Upgrade

This FWSS contract upgrade coincides with Filecoin Onchain Cloud's General Availability. It includes breaking changes for integrations that depend on the old pricing model, removed pricing helpers or events, or updated termination behavior.

### Deployment / Rollout Status

The Calibnet and Mainnet rollout is complete. See the [v1.3.0 GitHub Release](https://github.com/FilOzone/filecoin-services/releases/tag/v1.3.0) for final implementation addresses, StateView addresses, epochs, transaction links, and validation evidence. The FWSS proxy addresses remain unchanged.

### Breaking Changes
- Removed `calculateRatePerEpoch()`, `updatePricing()`, and `updateServiceCommission()` from the FWSS ABI. Integrations must stop calling those methods; use `FilecoinWarmStorageServiceStateView.getPriceList()` for price discovery. Pricing changes are now delivered by contract upgrade instead of owner calls ([#478](https://github.com/FilOzone/filecoin-services/pull/478), [#488](https://github.com/FilOzone/filecoin-services/pull/488), [#501](https://github.com/FilOzone/filecoin-services/pull/501)).
- Removed the `PricingUpdated`, `RailRateUpdated`, `CDNPaymentRailsToppedUp`, and `CDNServiceTerminated` events from the FWSS ABI. Indexers, dashboards, SDKs, and alerting jobs that subscribe to those events need to update their event handling ([#488](https://github.com/FilOzone/filecoin-services/pull/488)).
- Replaced the previous minimum monthly storage-rate floor with a size-proportional storage rate plus a flat per-dataset fee of `0.024 USDFC/month`. Integrations that estimate required funds, lockup, or user-facing prices should not hard-code the old minimum-rate model; read the price list from `FilecoinWarmStorageServiceStateView.getPriceList()` ([#482](https://github.com/FilOzone/filecoin-services/pull/482), [#501](https://github.com/FilOzone/filecoin-services/pull/501)).
- Added lifecycle reserve and one-time operation fees for dataset lifecycle actions. Client funding and allowance checks now need to account for the lifecycle reserve, dataset creation fee, add-pieces fees, removal-scheduling fee, and consent-based termination fee ([#488](https://github.com/FilOzone/filecoin-services/pull/488), [#497](https://github.com/FilOzone/filecoin-services/pull/497)).
- Consent-based `terminateService(dataSetId, extraData)` now terminates the PDP rail immediately by setting its lockup period to zero. Integrations that assumed every service termination enters a 30-day PDP lockup window should update their settlement and deletion flow assumptions ([#506](https://github.com/FilOzone/filecoin-services/pull/506)).
- CDN rails now persist until data-set deletion instead of being terminated by `terminateService`. Integrations that assumed service termination immediately winds down CDN rails should update their state model ([#488](https://github.com/FilOzone/filecoin-services/pull/488)).

### Added
- Added `FilecoinWarmStorageServiceStateView.getPriceList()` as the canonical on-chain price discovery API for token, streaming rates, one-time fees, and lockup amounts ([#501](https://github.com/FilOzone/filecoin-services/pull/501)).
- Added lifecycle reserve accounting for FWSS operation fees, including one-time fees for dataset creation, add-pieces calls, removal scheduling, and consent-based service termination ([#488](https://github.com/FilOzone/filecoin-services/pull/488), [#497](https://github.com/FilOzone/filecoin-services/pull/497)).
- Added `topUpLifecycleReserve(dataSetId, amount)` so payers can pre-fund the reserve before termination or wind-down operations ([#488](https://github.com/FilOzone/filecoin-services/pull/488)).
- Added an abandonment cleanup path for inactive data sets that were never terminated through `terminateService` ([#500](https://github.com/FilOzone/filecoin-services/pull/500)).
- Added a `terminateService(dataSetId, bytes extraData)` overload for signed payer-consent metadata ([#485](https://github.com/FilOzone/filecoin-services/pull/485)).

### Changed
- Set the dataset creation operation fee to `0.025 USDFC` ([#497](https://github.com/FilOzone/filecoin-services/pull/497)).
- Priced PDP rails from raw data size rather than Fr32-expanded leaf size ([#471](https://github.com/FilOzone/filecoin-services/pull/471)).
- Allowed consent-based service termination, settlement, and data-set deletion to be batched in a single transaction ([#506](https://github.com/FilOzone/filecoin-services/pull/506)).
- Renamed payer validation language from "minimum" to "required" to reflect the new pricing model ([#498](https://github.com/FilOzone/filecoin-services/pull/498)).

### Fixed
- Fixed abandonment cleanup for activated data sets so `PDPVerifier.deleteDataSet` can complete final settlement after terminating rails, and cleared proving-period storage during data-set deletion ([#512](https://github.com/FilOzone/filecoin-services/pull/512)).
- Removed the `addPieces` `extraData` byte cap while preserving dedicated metadata limits for operations that parse signed payloads ([#499](https://github.com/FilOzone/filecoin-services/pull/499)).
- Updated warm-storage deployment scripts for current constructor arguments ([#472](https://github.com/FilOzone/filecoin-services/pull/472)).
- Added deployment checksum validation and sync documentation to reduce release drift ([#464](https://github.com/FilOzone/filecoin-services/pull/464), [#489](https://github.com/FilOzone/filecoin-services/pull/489)).

### Upgrade Notes
- Existing FWSS proxy integrations continue using the same proxy addresses.
- Integrations that call removed pricing helpers or consume removed pricing/CDN events must update before relying on this release.
- Use `FilecoinWarmStorageServiceStateView.getPriceList()` for price discovery. The old mutable owner-pricing API is no longer available.
- Payers can call `topUpLifecycleReserve(dataSetId, amount)` before termination if they expect many wind-down operations after the PDP rail has terminated.

## [1.2.1] - 2026-05-28 - FWSS Hotfix

This hotfix restores FWSS compatibility with PDPVerifier v3.4.0.

### Deployment Addresses

The FWSS proxy addresses remain unchanged. Implementation deployments were built from commit `a6dec30d61213c2eb9af2b5bbabb4ab36ec531b1`.

| Network | FWSS Proxy | New Implementation | Status |
| --- | --- | --- | --- |
| Calibnet | [`0x02925630df557F957f70E112bA06e50965417CA0`](https://filecoin-testnet.blockscout.com/address/0x02925630df557F957f70E112bA06e50965417CA0) | [`0xC196EFddF64C4c2605284Ab66bdbc24fC795dE9E`](https://filecoin-testnet.blockscout.com/address/0xC196EFddF64C4c2605284Ab66bdbc24fC795dE9E) | Upgraded on 2026-05-28 via [`announcePlannedUpgrade`](https://filecoin-testnet.blockscout.com/tx/0x59a6423086a0ee728b118441f074f677e35d25cd8bdd1029f934b5b6ed0a6cce) and [`upgradeToAndCall`](https://filecoin-testnet.blockscout.com/tx/0xb1f6feeb4e7d360203810d7a95f24fbcd13c9e8b278c3756136b7409aa762c81) |
| Mainnet | [`0x8408502033C418E1bbC97cE9ac48E5528F371A9f`](https://filecoin.blockscout.com/address/0x8408502033C418E1bbC97cE9ac48E5528F371A9f) | [`0xEBc8CD859d0D389235bDe59B97485936daA1aED5`](https://filecoin.blockscout.com/address/0xEBc8CD859d0D389235bDe59B97485936daA1aED5) | Upgraded on 2026-05-28 via [`announcePlannedUpgrade`](https://filecoin.blockscout.com/tx/0xe61059f8d764a2b4d664769c7eee7973a078fbbc0f7c2fd144e86ebba54d483e) and [`upgradeToAndCall`](https://filecoin.blockscout.com/tx/0x45c82cd462ae683e92636b158604bccec9c1dd65b95e45fb23ed7f53bf8a4a25) |

### Fixed
- Replaced the FWSS dependency on `IPDPVerifier.USDFC_SYBIL_FEE()` with a local `0.1 USDFC` sybil-fee constant during data-set creation and pre-flight lockup validation. This preserves the FWSS v1.2.0 sybil-fee burn rail while remaining compatible with PDPVerifier v3.4.0, which removed that getter.

### Upgrade Notes
- Existing FWSS proxy addresses remain unchanged.
- New data-set creation still requires enough USDFC funds and lockup allowance for the FWSS `0.1 USDFC` sybil fee.
- Curio/SP software also needs to send the 0.1 FIL cleanup deposit required by PDPVerifier v3.4.0 when creating new data sets.

## [1.2.0] - 2026-03-23 - FWSS Upgrade

This release improves data set creation and data set query behavior in FWSS, while fixing proving-period settlement logic and clarifying funding requirements for new data sets.

### Deployment Addresses

See [`service_contracts/deployments.json`](https://github.com/FilOzone/filecoin-services/blob/v1.2.0/service_contracts/deployments.json) for the latest Mainnet (chain 314) and Calibnet (chain 314159) contract addresses. The FWSS proxy addresses remain unchanged in this release; the upgrade only changes the implementation behind the existing proxies.

### Fixed
- Corrected FWSS proving-period boundary handling to use exclusive-inclusive ranges ([#419](https://github.com/FilOzone/filecoin-services/pull/419))
- Simplified and optimized validator-path settlement calculations in `_findProvenEpochs` ([#423](https://github.com/FilOzone/filecoin-services/pull/423), [#424](https://github.com/FilOzone/filecoin-services/pull/424))

### Upgrade Notes
- Existing FWSS proxy integrations continue using the same proxy addresses.
- No migration is required for existing data sets or existing integrations.
- No user action is required unless your integration depends on the exact pre-upgrade dataset-creation funding assumptions.

## [1.1.0] - 2026-01-30 - FWSS Upgrade

This release includes bug fixes, new features, and operational improvements for the Filecoin Warm Storage Service.

### Deployment Addresses

See [`service_contracts/deployments.json`](https://github.com/FilOzone/filecoin-services/blob/v1.1.0/service_contracts/deployments.json) for v1.1.0 Mainnet (chain 314) and Calibnet (chain 314159) contract addresses.

### Added
- `ProviderIdSet` contract for efficient provider ID management ([#386](https://github.com/FilOzone/filecoin-services/pull/386))
  - Space-efficient arrayset implementation for sparse provider IDs
  - Interface: `getProviderIds()`, `containsProviderId()`, `addProviderId()`, `removeProviderId()`
  - While the contract is generic and can store any set of provider IDs, one specific instance has been designated as the canonical "endorsed set of provider IDs" for FOC, supporting the GA durability requirements by identifying storage providers that meet quality and reliability standards ([#357](https://github.com/FilOzone/filecoin-services/issues/357))
- Two-step upgrade announcement flow for ServiceProviderRegistry ([#356](https://github.com/FilOzone/filecoin-services/pull/356))
- Automatic deployment address management via `deployments.json` ([#364](https://github.com/FilOzone/filecoin-services/pull/364))
- Devnet deployment support ([#373](https://github.com/FilOzone/filecoin-services/pull/373))
- CDN validation in `validatePayerOperatorApprovalAndFunds()` ([#342](https://github.com/FilOzone/filecoin-services/pull/342))

### Changed
- **BREAKING**: Renamed deployment keys in `deployments.json` for consistency ([#388](https://github.com/FilOzone/filecoin-services/pull/388))
  - `PAYMENTS_CONTRACT_ADDRESS` → `FILECOIN_PAY_ADDRESS`
  - `FWS_IMPLEMENTATION_ADDRESS` → `FWSS_IMPLEMENTATION_ADDRESS`
  - `WARM_STORAGE_PROXY_ADDRESS` → `FWSS_PROXY_ADDRESS`
  - `WARM_STORAGE_VIEW_ADDRESS` → `FWSS_VIEW_ADDRESS`
  - Added `SIGNATURE_VERIFICATION_LIB_ADDRESS`
- **BREAKING**: Rail settlement required before dataset deletion ([#377](https://github.com/FilOzone/filecoin-services/pull/377))
  - `dataSetDeleted()` now blocked until `settledUpTo >= endEpoch`
  - Prevents SPs from deleting datasets before clients can settle
  - Added `RailNotFullySettled` error
- **BREAKING**: Removed redundant PDP config getters from view contract ([#372](https://github.com/FilOzone/filecoin-services/pull/372))
  - Removed: `challengeWindow()`, `getChallengesPerProof()`, `getMaxProvingPeriod()`
  - Use `getPDPConfig()` instead (per `IPDPProvingSchedule` interface)
- Rail rate automatically modified when `piecesAdded()` is called ([#365](https://github.com/FilOzone/filecoin-services/pull/365))
- Deferred rate recalculation to piece operations for efficiency ([#381](https://github.com/FilOzone/filecoin-services/pull/381))
- Replaced Filfox with Blockscout as default block explorer ([#349](https://github.com/FilOzone/filecoin-services/pull/349))

### Fixed
- Piece metadata now properly cleaned up on scheduled removals ([#343](https://github.com/FilOzone/filecoin-services/pull/343))
- Ignore errors when CDN rails already terminated via FilecoinPay ([#385](https://github.com/FilOzone/filecoin-services/pull/385))
- Deploy warm storage only script fix ([#348](https://github.com/FilOzone/filecoin-services/pull/348))

### Documentation
- FWSS upgrade process documentation ([UPGRADE-CHECKLIST.md](./service_contracts/tools/UPGRADE-CHECKLIST.md))
- Pricing model specification document ([#366](https://github.com/FilOzone/filecoin-services/pull/366))
- Added precision loss documentation for minimum rate calculation ([#378](https://github.com/FilOzone/filecoin-services/pull/378))
- Clarified rate change semantics after termination
- Added v1.0.0 release links to README ([#344](https://github.com/FilOzone/filecoin-services/pull/344))

## [1.0.0] - 2025-10-27 - FWSS GA Release

This is the General Availability (GA) release of the Filecoin Warm Storage Service (FWSS) contracts.

## Core Contracts - Mainnet

1. Payments Contract: [0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa](https://filecoin.blockscout.com/address/0x23b1e018F08BB982348b15a86ee926eEBf7F4DAa)
  - From [Filecoin-Pay v1.0.0](https://github.com/FilOzone/filecoin-pay/releases/tag/v1.0.0)
2. PDPVerifier Implementation: [0xe2Dc211BffcA499761570E04e8143Be2BA66095f](https://filecoin.blockscout.com/address/0xe2Dc211BffcA499761570E04e8143Be2BA66095f)
  - From [PDP v3.1.0](https://github.com/FilOzone/pdp/releases/tag/v3.1.0)
3. PDPVerifier Proxy: [0xBADd0B92C1c71d02E7d520f64c0876538fa2557F](https://filecoin.blockscout.com/address/0xBADd0B92C1c71d02E7d520f64c0876538fa2557F)
  - From [PDP v3.1.0](https://github.com/FilOzone/pdp/releases/tag/v3.1.0)
4. SessionKeyRegistry: [0x74FD50525A958aF5d484601E252271f9625231aB](https://filecoin.blockscout.com/address/0x74FD50525A958aF5d484601E252271f9625231aB)
5. ServiceProviderRegistry Implementation: [0xe255D3a89D6B326b48bc0fC94a472A839471D6B0](https://filecoin.blockscout.com/address/0xe255D3a89D6B326b48bc0fC94a472A839471D6B0)
6. ServiceProviderRegistry Proxy: [0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB](https://filecoin.blockscout.com/address/0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB)
7. FilecoinWarmStorageService Implementation: [0xd60b90f6D3C42B26a246E141ec701a20Dde2fA61](https://filecoin.blockscout.com/address/0xd60b90f6D3C42B26a246E141ec701a20Dde2fA61)
8. FilecoinWarmStorageService Proxy: [0x8408502033C418E1bbC97cE9ac48E5528F371A9f](https://filecoin.blockscout.com/address/0x8408502033C418E1bbC97cE9ac48E5528F371A9f)
9. FilecoinWarmStorageServiceStateView: [0x9e4e6699d8F67dFc883d6b0A7344Bd56F7E80B46](https://filecoin.blockscout.com/address/0x9e4e6699d8F67dFc883d6b0A7344Bd56F7E80B46)

Configuration:
- USDFC Token: [0x80B98d3aa09ffff255c3ba4A241111Ff1262F045](https://filecoin.blockscout.com/address/0x80B98d3aa09ffff255c3ba4A241111Ff1262F045)
- FILBEAM_BENEFICIARY_ADDRESS: [0x1D60d2F5960Af6341e842C539985FA297E10d6eA](https://filecoin-testnet.blockscout.com/address/0x1D60d2F5960Af6341e842C539985FA297E10d6eA)
- FILBEAM_CONTROLLER_ADDRESS: [0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A](https://filecoin-testnet.blockscout.com/address/0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A)
- CHALLENGE_FINALITY: 150 epochs
- MAX_PROVING_PERIOD: 2880 epochs
- CHALLENGE_WINDOW_SIZE: 20 epochs
- Service Name: "Filecoin Warm Storage Service - Mainnet GA Release"
- Service Description: "Mainnet FWSS GA contracts"

## Core Contracts - Calibration Network

1. Payments Contract: [0x09a0fDc2723fAd1A7b8e3e00eE5DF73841df55a0](https://filecoin-testnet.blockscout.com/address/0x09a0fDc2723fAd1A7b8e3e00eE5DF73841df55a0)
  - From [Filecoin-Pay v1.0.0](https://github.com/FilOzone/filecoin-pay/releases/tag/v1.0.0)
2. PDPVerifier Implementation: [0x2355Cb19BA1eFF51673562E1a5fc5eE292AF9D42](https://filecoin-testnet.blockscout.com/address/0x2355Cb19BA1eFF51673562E1a5fc5eE292AF9D42)
  - From [PDP v3.1.0](https://github.com/FilOzone/pdp/releases/tag/v3.1.0)
3. PDPVerifier Proxy: [0x85e366Cf9DD2c0aE37E963d9556F5f4718d6417C](https://filecoin-testnet.blockscout.com/address/0x85e366Cf9DD2c0aE37E963d9556F5f4718d6417C)
  - From [PDP v3.1.0](https://github.com/FilOzone/pdp/releases/tag/v3.1.0)
4. SessionKeyRegistry: [0x518411c2062E119Aaf7A8B12A2eDf9a939347655](https://filecoin-testnet.blockscout.com/address/0x518411c2062E119Aaf7A8B12A2eDf9a939347655)
5. ServiceProviderRegistry Implementation: [0xb32Bb530638d20f1B59B40CDD2Ce4208430f7DE3](https://filecoin-testnet.blockscout.com/address/0xb32Bb530638d20f1B59B40CDD2Ce4208430f7DE3)
6. ServiceProviderRegistry Proxy: [0x839e5c9988e4e9977d40708d0094103c0839Ac9D](https://filecoin-testnet.blockscout.com/address/0x839e5c9988e4e9977d40708d0094103c0839Ac9D)
7. FilecoinWarmStorageService Implementation: [0x1cAeE5EfCfc3681C2bBF689Ccb30d70c6e45F49f](https://filecoin-testnet.blockscout.com/address/0x1cAeE5EfCfc3681C2bBF689Ccb30d70c6e45F49f)
8. FilecoinWarmStorageService Proxy: [0x02925630df557F957f70E112bA06e50965417CA0](https://filecoin-testnet.blockscout.com/address/0x02925630df557F957f70E112bA06e50965417CA0)
9. FilecoinWarmStorageServiceStateView: [0xA5D87b04086B1d591026cCE10255351B5AA4689B](https://filecoin-testnet.blockscout.com/address/0xA5D87b04086B1d591026cCE10255351B5AA4689B)

Configuration:
- USDFC Token: [0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0](https://filecoin-testnet.blockscout.com/address/0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0)
- FILBEAM_BENEFICIARY_ADDRESS: [0x1D60d2F5960Af6341e842C539985FA297E10d6eA](https://filecoin-testnet.blockscout.com/address/0x1D60d2F5960Af6341e842C539985FA297E10d6eA)
- FILBEAM_CONTROLLER_ADDRESS: [0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A](https://filecoin-testnet.blockscout.com/address/0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A)
- CHALLENGE_FINALITY: 10 epochs 
- MAX_PROVING_PERIOD: 240 epochs
- CHALLENGE_WINDOW_SIZE: 20 epochs
- Service Name: "Filecoin Warm Storage Service - Calibration GA Release"
- Service Description: "Calibration FWSS GA contracts"

### Added
- EXTRA_DATA size limits for enhanced security ([#313](https://github.com/FilOzone/filecoin-services/pull/313))
- Floor price set to 0.06 USDFC/month ([#320](https://github.com/FilOzone/filecoin-services/pull/320))
- Random nonces for AddPieces operations ([#317](https://github.com/FilOzone/filecoin-services/pull/317))
- Relaxed constraints on `setViewContract` ([#310](https://github.com/FilOzone/filecoin-services/pull/310))
- Auto-verify contracts after deployment ([#272](https://github.com/FilOzone/filecoin-services/pull/272))
- Regression tests for dataset cleanup ([#276](https://github.com/FilOzone/filecoin-services/pull/276))
- Export Errors ABI ([#329](https://github.com/FilOzone/filecoin-services/pull/329))

### Changed
- **BREAKING**: Simplified `DataSetStatus` enum from 3 states to 2 states ([#314](https://github.com/FilOzone/filecoin-services/pull/314))
  - **Old values**: `NotFound (0)`, `Active (1)`, `Terminating (2)`
  - **New values**: `Inactive (0)`, `Active (1)`
  - **Migration**: 
    - `NotFound` → `Inactive` (non-existent datasets)
    - `Terminating` → `Active` (terminated datasets with pieces are still Active)
    - Use `pdpEndEpoch` to check if a dataset is terminated
  - **Details**: `Inactive` represents non-existent datasets or datasets with no pieces yet. `Active` represents all datasets with pieces, including terminated ones.
  - Use `getDataSetStatusDetails()` to check termination status separately from Active/Inactive status
- **BREAKING**: ServiceProviderRegistry Bloom Schema refactor ([#308](https://github.com/FilOzone/filecoin-services/pull/308))
  - **Removed** encoded `productData`; all product attributes now use capability key-value store
  - **Keys** are `string`, **values** are `bytes`
  - **Migration for synapse and curio**:
    1. All `productInfo` previously ABI-encoded is removed. Use capability key-value store instead. Encode unsigned integers as big-endian, addresses as `bytes[20]`, strings as UTF-8.
    2. Replace `getPDPOffering()` with `getAllProductCapabilities()` to retrieve product info
    3. `getActiveProvidersByProductType()` and `getProvidersByProductType()` now return `productCapabilityValues` in `ProviderWithProduct[]`
    4. `getProductCapabilities()` no longer returns `exists` bool array
    5. `getProductCapability()` is removed; use `productCapabilities` mapping instead
    6. `updatePDPServiceWithCapabilities()` is removed; use `updateProduct()` instead
    7. Capability values cannot be empty; exclude the key if product lacks the capability
  - Contract size reduced from 21,290 to 17,751 bytes (-3,539 bytes)
- **BREAKING**: Non-sequential `clientDataSetId` ([#265](https://github.com/FilOzone/filecoin-services/pull/265))
  - **Changed** from sequential counter to mapping-based non-sequential IDs
  - **Migration**: Clients can now create datasets with any unique `clientDataSetId` value, removing the sequential bottleneck
  - Added `DataSetIdAlreadyExists` error for duplicate IDs
- **BREAKING**: Renamed Payments contract to FilecoinPayV1 ([#293](https://github.com/FilOzone/filecoin-services/pull/293))
  - **Migration**: Update all contract references from `Payments` to `FilecoinPayV1`
  - ABI file renamed: `Payments.abi.json` → `FilecoinPayV1.abi.json`
  - Deployment scripts and documentation updated
- **BREAKING**: ServiceProviderRegistry events now emit raw productData ([#294](https://github.com/FilOzone/filecoin-services/pull/294))
  - **Removed** `serviceUrl` argument from Product events
  - **Migration**: Parse `serviceUrl` from raw `productData` if needed
  - Events now more portable and forward-compatible with future product types
- **BREAKING**: ServiceProviderRegistry deletes removed product data ([#295](https://github.com/FilOzone/filecoin-services/pull/295))
  - **Changed** behavior: Product data is now properly cleaned up when removed
  - **Migration**: Use `isActive` to detect if product exists, not presence of data fields
- **Calibnet**: Reduced `DEFAULT_CHALLENGE_WINDOW_SIZE` from 30 epochs to 20 epochs for faster testing iteration ([#327](https://github.com/FilOzone/filecoin-services/pull/327))
- Made storage pricing and minimum rate mutable storage variables instead of immutable constants ([#325](https://github.com/FilOzone/filecoin-services/pull/325))
- Made FWSS permissionless by removing provider approval checks ([#302](https://github.com/FilOzone/filecoin-services/pull/302))
- CDN pricing changed from monthly to usage-based egress model ([#324](https://github.com/FilOzone/filecoin-services/pull/324))
- Use constant typehash instead of rehashing for EIP-712 signatures ([#315](https://github.com/FilOzone/filecoin-services/pull/315))
- Burn mechanism now uses FVMPay ([#296](https://github.com/FilOzone/filecoin-services/pull/296))
- SignatureVerificationLib refactored to use delegate pattern ([#282](https://github.com/FilOzone/filecoin-services/pull/282))
- Subgraph now uses productData from events directly ([#298](https://github.com/FilOzone/filecoin-services/pull/298))
- Subgraph decodes PDP offering using ethereum.decode ([#290](https://github.com/FilOzone/filecoin-services/pull/290))
- CDNPaymentRailsToppedUp event refactored ([#284](https://github.com/FilOzone/filecoin-services/pull/284))
- Updated lib/pdp to v3.1.0 with improved validator support for forward progress despite missing proofs ([#321](https://github.com/FilOzone/filecoin-services/pull/321))

### Removed
- **BREAKING**: `PaymentArbitrated` event removed from contract and subgraph ([#301](https://github.com/FilOzone/filecoin-services/pull/301))

### Performance Improvements
- Optimized payment validation to loop over proving periods ([#267](https://github.com/FilOzone/filecoin-services/pull/267))
- Removed railToDataSet mapping for CDN rails ([#278](https://github.com/FilOzone/filecoin-services/pull/278))
- Optimized withCDN metadata key handling ([#271](https://github.com/FilOzone/filecoin-services/pull/271))
- Added dataSetHasCDNMetadataKey optimization ([#274](https://github.com/FilOzone/filecoin-services/pull/274))
- Replaced error strings with custom errors ([#270](https://github.com/FilOzone/filecoin-services/pull/270))

## [0.3.0] - 2025-10-08 - M3.1 Calibration Network Deployment

## Core Contracts

1. Payments Contract: [0x6dB198201F900c17e86D267d7Df82567FB03df5E](https://filecoin-testnet.blockscout.com/address/0x6dB198201F900c17e86D267d7Df82567FB03df5E)
  - From [Filecoin-Pay v0.6.0](https://github.com/FilOzone/filecoin-pay/releases/tag/v0.6.0)
2. PDPVerifier Implementation: [0x4EC9a8ae6e6A419056b6C332509deEA371b182EF](https://filecoin-testnet.blockscout.com/address/0x4EC9a8ae6e6A419056b6C332509deEA371b182EF)
  - From [PDP v2.2.1](https://github.com/FilOzone/pdp/releases/tag/v2.2.1)
3. PDPVerifier Proxy: [0x579dD9E561D4Cd1776CF3e52E598616E77D5FBcb](https://filecoin-testnet.blockscout.com/address/0x579dD9E561D4Cd1776CF3e52E598616E77D5FBcb)
  - From [PDP v2.2.1](https://github.com/FilOzone/pdp/releases/tag/v2.2.1)
4. SessionKeyRegistry: [0x97Dd879F5a97A8c761B94746d7F5cfF50AAd4452](https://filecoin-testnet.blockscout.com/address/0x97Dd879F5a97A8c761B94746d7F5cfF50AAd4452)
5. ServiceProviderRegistry Implementation: [0x5672fE3B5366819B4Bd2F538A2CAEA11f0b2Aff5](https://filecoin-testnet.blockscout.com/address/0x5672fE3B5366819B4Bd2F538A2CAEA11f0b2Aff5)
6. ServiceProviderRegistry Proxy: [0x1096ba1e7BB912136DA8524A22bF71091dc4FDd9](https://filecoin-testnet.blockscout.com/address/0x1096ba1e7BB912136DA8524A22bF71091dc4FDd9)
7. FilecoinWarmStorageService Implementation: [0x6B78a026309bc2659c5891559D412FA1BA6529A5](https://filecoin-testnet.blockscout.com/address/0x6B78a026309bc2659c5891559D412FA1BA6529A5)
8. FilecoinWarmStorageService Proxy: [0x468342072e0dc86AFFBe15519bc5B1A1aa86e4dc](https://filecoin-testnet.blockscout.com/address/0x468342072e0dc86AFFBe15519bc5B1A1aa86e4dc)
9. FilecoinWarmStorageServiceStateView: [0xE4587AAdB97d7B8197aa08E432bAD0D9Cfe3a17F](https://filecoin-testnet.blockscout.com/address/0xE4587AAdB97d7B8197aa08E432bAD0D9Cfe3a17F)

Configuration:
- USDFC Token: [0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0](https://filecoin-testnet.blockscout.com/address/0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0)
- FILBEAM_BENEFICIARY_ADDRESS: [0x1D60d2F5960Af6341e842C539985FA297E10d6eA](https://filecoin-testnet.blockscout.com/address/0x1D60d2F5960Af6341e842C539985FA297E10d6eA)
- FILBEAM_CONTROLLER_ADDRESS: [0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A](https://filecoin-testnet.blockscout.com/address/0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A)
- CHALLENGE_FINALITY: 10 epochs 
- MAX_PROVING_PERIOD: 240 epochs
- CHALLENGE_WINDOW_SIZE: 30 epochs
- Service Name: "Filecoin Warm Storage Service - Calibration M3.1"
- Service Description: "Calibration FWSS contracts for M3.1"

### Changed
- **ServiceProviderRegistry full redeploy** - Required due to state compatibility issues with FilecoinWarmStorageService
  - Previous FWSS release (0.2.0) used an old ServiceProviderRegistry; upgrading existing ServiceProviderRegistry would cause state mismatch with FWSS
- **ServiceProviderRegistry VERSION updated to 0.3.0** to properly reflect inclusion of providerId struct fix from PR #247
- **FilecoinWarmStorageService VERSION string updated to 0.3.0**.
- **Changed PDPVerifier to v2.2.1** ([PDP v2.2.1 release notes](https://github.com/FilOzone/pdp/releases/tag/v2.2.1))
  - Restored `createDataSet()` function for enhanced flexibility in dataset initialization, enabling empty "bucket" creation, smoother Curio and synapse-sdk integration ([#219](https://github.com/FilOzone/pdp/pull/219))

## [0.2.0] - 2025-10-07 - M3 Calibration Network Deployment

## Core Contracts

### Calibration Network:
1. Payments Contract: [0x6dB198201F900c17e86D267d7Df82567FB03df5E](https://filecoin-testnet.blockscout.com/address/0x6dB198201F900c17e86D267d7Df82567FB03df5E)
  - From [Filecoin-Pay v0.6.0](https://github.com/FilOzone/filecoin-pay/releases/tag/v0.6.0)
2. PDPVerifier Implementation: [0xCa92b746a7af215e0AaC7D0F956d74B522b295b6](https://filecoin-testnet.blockscout.com/address/0xCa92b746a7af215e0AaC7D0F956d74B522b295b6)
  - From [PDP v2.2.0](https://github.com/FilOzone/pdp/releases/tag/v2.2.0)
3. PDPVerifier Proxy: [0x9ecb84bB617a6Fd9911553bE12502a1B091CdfD8](https://filecoin-testnet.blockscout.com/address/0x9ecb84bB617a6Fd9911553bE12502a1B091CdfD8)
  - From [PDP v2.2.0](https://github.com/FilOzone/pdp/releases/tag/v2.2.0)
4. SessionKeyRegistry: [0x97Dd879F5a97A8c761B94746d7F5cfF50AAd4452](https://filecoin-testnet.blockscout.com/address/0x97Dd879F5a97A8c761B94746d7F5cfF50AAd4452)
5. ServiceProviderRegistry Implementation: [0xEdc9A41371d69a736bEfBa7678007BDBA61425E5](https://filecoin-testnet.blockscout.com/address/0xEdc9A41371d69a736bEfBa7678007BDBA61425E5)
6. ServiceProviderRegistry Proxy: [0xA8a7e2130C27e4f39D1aEBb3D538D5937bCf8ddb](https://filecoin-testnet.blockscout.com/address/0xA8a7e2130C27e4f39D1aEBb3D538D5937bCf8ddb)
7. FilecoinWarmStorageService Implementation: [0x2d76e3A41fa4614D1840CEB73aa07c5d0af6a023](https://filecoin-testnet.blockscout.com/address/0x2d76e3A41fa4614D1840CEB73aa07c5d0af6a023)
8. FilecoinWarmStorageService Proxy: [0x9ef4cAb0aD0D19b8Df28791Df80b29bC784bE91b](https://filecoin-testnet.blockscout.com/address/0x9ef4cAb0aD0D19b8Df28791Df80b29bC784bE91b)
9. FilecoinWarmStorageServiceStateView: [0x7175a72479e2B0050ed310f1a49a517C03573547](https://filecoin-testnet.blockscout.com/address/0x7175a72479e2B0050ed310f1a49a517C03573547)

Configuration:
- USDFC Token: [0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0](https://filecoin-testnet.blockscout.com/address/0xb3042734b608a1B16e9e86B374A3f3e389B4cDf0)
- FILBEAM_BENEFICIARY_ADDRESS: [0x1D60d2F5960Af6341e842C539985FA297E10d6eA](https://filecoin-testnet.blockscout.com/address/0x1D60d2F5960Af6341e842C539985FA297E10d6eA)
- FILBEAM_CONTROLLER_ADDRESS: [0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A](https://filecoin-testnet.blockscout.com/address/0x5f7E5E2A756430EdeE781FF6e6F7954254Ef629A)
- CHALLENGE_FINALITY: 10 epochs 
- MAX_PROVING_PERIOD: 240 epochs
- CHALLENGE_WINDOW_SIZE: 30 epochs
- Service Name: "Filecoin Warm Storage Service - Calibration M3"
- Service Description: "Calibration FWSS contracts for M3"

### Added
- feat: announcePlannedUpgrade ([#260](https://github.com/FilOzone/filecoin-services/pull/260))
- feat: Allow deletion of terminated dataset, Add getDataSetStatus ([#255](https://github.com/FilOzone/filecoin-services/pull/255))
- feat(ServiceProviderRegistry): add getProvidersByIds batch lookup function ([251](https://github.com/FilOzone/filecoin-services/pull/251))
- perf(ServiceProviderRegistry): getProviderPayee helper for dataSetCreated ([#249](https://github.com/FilOzone/filecoin-services/pull/249))
- Added ERC-3009 support with new deposit authorization functions ([#225](https://github.com/FilOzone/filecoin-services/pull/225))
  - `depositWithAuthorization()` for ERC-3009 compliant deposits
  - `depositWithAuthorizationAndApproveOperator()` for combined deposit and operator approval
  - `depositWithAuthorizationAndIncreaseOperatorApproval()` for combined deposit and operator allowance increase
- feat: service registry: add providerId to ServiceInfo ([#209](https://github.com/FilOzone/filecoin-services/pull/209))
- feat: owner beneficairy seperation without transfer ([#191](https://github.com/FilOzone/filecoin-services/pull/191))
- feat: Add dataset termination and deletion status tracking for SDK usability ([#146](https://github.com/FilOzone/filecoin-services/pull/146))
- Switch from PieceCIDv2 to v2 ([#123](https://github.com/FilOzone/filecoin-services/pull/123))
- perf(provenPeriods): bitmap ([#258](https://github.com/FilOzone/filecoin-services/pull/258))

### Changed
- Modify CDN payment rails and add methods for usage-based payments ([#237](https://github.com/FilOzone/filecoin-services/pull/237))
- **BREAKING**: Updated Payments contract ABI with breaking changes ([#223](https://github.com/FilOzone/filecoin-services/pull/223))
  - `DepositRecorded` event removes `usedPermit` parameter - event listeners must be updated
  - `railCancel` function state mutability changed from `nonpayable` to `payable` - callers may need to handle potential token transfers
  - `PermitRecipientMustBeMsgSender` error replaced with `SignerMustBeMsgSender` error - error handling code must be updated
- feat: remove provierId from ServiceProviderInfo struct ([#247](https://github.com/FilOzone/filecoin-services/pull/247))
  - Adds a `ServiceProviderInfoView` struct with `providerId` field for external consumption.
- **Breaking**: feat!: FilCDN now is FilBeam ([#236](https://github.com/FilOzone/filecoin-services/pull/236))
- **Breaking**: feat!: update service parameters ([#239](https://github.com/FilOzone/filecoin-services/pull/239))
  - The price changes was [temporiarily reverted for this release](https://github.com/FilOzone/filecoin-services/pull/261) until a upcoming feature is landed that warranted this change.
- feat: remove dataset creation fee ([#245](https://github.com/FilOzone/filecoin-services/pull/245))
- feat: update getClientDataSets to return dataSetId ([#242](https://github.com/FilOzone/filecoin-services/pull/242))
- fix: update FilCDN Controller & Beneficiary addresses ([#230](https://github.com/FilOzone/filecoin-services/pull/230))
- feat(subgraph): updates based on KV metadata and service provider registry ([#189](https://github.com/FilOzone/filecoin-services/pull/189))
- Add emit pieceCid in PieceAdded event ([#207](https://github.com/FilOzone/filecoin-services/pull/207))
- fix: Clear withCDN flag when terminating service ([#208](https://github.com/FilOzone/filecoin-services/pull/208))
- fix: remove serviceName and serviceDescription properties ([#199](https://github.com/FilOzone/filecoin-services/pull/199))
- feat: rename datset termination and emit events for dataset termination and add extradata ([#129](https://github.com/FilOzone/filecoin-services/pull/129))
- feat: remove service provider registry as we're moving it to it's own contract ([#135](https://github.com/FilOzone/filecoin-services/pull/135))

## [0.1.0] - 2025-01-24

### Changed
- **BREAKING**: Renamed PandoraService to FilecoinWarmStorageService throughout the codebase
  - Contract name changed from `PandoraService` to `FilecoinWarmStorageService`
  - EIP-712 domain name updated to "FilecoinWarmStorageService"
  - All file names, deployment scripts, and documentation updated accordingly
  - This change requires regenerating all EIP-712 signatures for client applications
- **BREAKING**: Renamed core terminology throughout the codebase for better clarity, matching PDPVerifier version 2.0.0.
  - **Core Terminology Changes:**
    - `proofSet` → `dataSet` (all functions, events, variables, mappings; "proof set" becomes "data set")
    - `root` → `piece` (all references to stored data units)
    - `rootId` → `pieceId`
    - `owner` → `serviceProvider` (in ApprovedProviderInfo struct)
  - **Function Renames:**
    - `proofSetCreated()` → `dataSetCreated()`
    - `proofSetDeleted()` → `dataSetDeleted()`
    - `rootsAdded()` → `piecesAdded()`
    - `rootsScheduledRemove()` → `piecesScheduledRemove()`
    - `ownerChanged()` → `serviceProviderChanged()`
    - `getProofSetIdByRail()` → `getDataSetIdByRail()`
    - `getProofSetInfo()` → `getDataSetInfo()`
    - `isProofSetChargeable()` → `isDataSetChargeable()`
    - `updateProofSetExpectedMaxSize()` → `updateDataSetExpectedMaxSize()`
    - `pauseProofSetPayments()` → `pauseDataSetPayments()`
    - `resumeProofSetPayments()` → `resumeDataSetPayments()`
  - **Event Renames:**
    - `ProofSetCreated` → `DataSetCreated`
    - `ProofSetDeleted` → `DataSetDeleted`
    - `ProofSetOwnershipChanged` → `DataSetServiceProviderChanged`
    - `ProofSetRailCreated` → `DataSetRailCreated`
    - `RootMetadataAdded` → `PieceMetadataAdded`
  - **State Variable and Mapping Renames:**
    - `proofSetInfo` → `dataSetInfo`
    - `proofSetIdByRail` → `dataSetIdByRail`
    - `proofSetRail` → `dataSetRail`
    - `proofSetExpectedMaxSize` → `dataSetExpectedMaxSize`
    - `proofSetZeroCostsEpoch` → `dataSetZeroCostsEpoch`
    - `proofSetRootMetadata` → `dataSetPieceMetadata`
    - `railToProofSet` → `railToDataSet`
    - `clientProofSets` → `clientDataSets`
    - `PROOFSET_CREATION_FEE` → `DATA_SET_CREATION_FEE`
  - **Struct Updates:**
    - `ProofSetInfo` → `DataSetInfo` (with field `proofSetId` → `dataSetId`, `rootMetadata` → `pieceMetadata`)
    - `ProofSetCreateData` → `DataSetCreateData`
    - `ApprovedProviderInfo.owner` → `ApprovedProviderInfo.serviceProvider`
  - **EIP-712 Type Hash Updates:**
    - `CREATE_PROOFSET_TYPEHASH` → `CREATE_DATA_SET_TYPEHASH`
      - Type string: `"CreateProofSet(uint256 clientDataSetId,bool withCDN,address payee)"` → `"CreateDataSet(uint256 clientDataSetId,bool withCDN,address payee)"`
    - `CID_TYPEHASH` → `PIECE_CID_TYPEHASH`
      - Type string: `"Cid(bytes data)"` → `"PieceCid(bytes data)"`
    - `ROOTDATA_TYPEHASH` → `PIECE_DATA_TYPEHASH`
      - Type string: `"RootData(Cid root,uint256 rawSize)Cid(bytes data)"` → `"PieceData(PieceCid piece,uint256 rawSize)PieceCid(bytes data)"`
    - `ADD_ROOTS_TYPEHASH` → `ADD_PIECES_TYPEHASH`
      - Type string: `"AddRoots(uint256 clientDataSetId,uint256 firstAdded,RootData[] rootData)..."` → `"AddPieces(uint256 clientDataSetId,uint256 firstAdded,PieceData[] pieceData)..."`
    - `SCHEDULE_REMOVALS_TYPEHASH` → `SCHEDULE_PIECE_REMOVALS_TYPEHASH`
      - Type string: `"ScheduleRemovals(uint256 clientDataSetId,uint256[] rootIds)"` → `"SchedulePieceRemovals(uint256 clientDataSetId,uint256[] pieceIds)"`
    - `DELETE_PROOFSET_TYPEHASH` → `DELETE_DATA_SET_TYPEHASH`
      - Type string: `"DeleteProofSet(uint256 clientDataSetId)"` → `"DeleteDataSet(uint256 clientDataSetId)"`
  - **Signature Verification Method Renames:**
    - `verifyCreateProofSetSignature()` → `verifyCreateDataSetSignature()`
    - `verifyAddRootsSignature()` → `verifyAddPiecesSignature()`
    - `verifyScheduleRemovalsSignature()` → `verifySchedulePieceRemovalsSignature()`
    - `verifyDeleteProofSetSignature()` → `verifyDeleteDataSetSignature()`
  - **Type Updates:**
    - `PDPVerifier.RootData` → `IPDPTypes.PieceData` throughout
    - Added import: `import {IPDPTypes} from "@pdp/interfaces/IPDPTypes.sol";`
  - **Documentation and Script Updates:**
    - `create_proofset_with_payments.sh` → `create_data_set_with_payments.sh`
    - Updated README files to reflect new terminology

### Technical Updates
- Updated FilecoinWarmStorageService `VERSION` constant to "0.1.0"
- Added `ContractUpgraded` event and `migrate()` function for future upgrade support
- Added import for `ERC1967Utils` from OpenZeppelin
- Updated submodule `service_contracts/lib/pdp` to version 2.0.0

### Migration Notes
This release contains breaking changes that rename core concepts throughout the codebase. Developers will need to update:
- All function calls from `proofSet*` to `dataSet*` and `root*` to `piece*`
- Event listeners for the renamed events
- Struct field references (especially `owner` → `serviceProvider`)
- EIP-712 signature generation code to use new type strings
- Type imports from `PDPVerifier.RootData` to `IPDPTypes.PieceData`

The underlying functionality remains unchanged; this release only updates terminology for consistency.

[Unreleased]: https://github.com/FilOzone/filecoin-services/compare/v1.4.0...HEAD
[1.4.0]: https://github.com/FilOzone/filecoin-services/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/FilOzone/filecoin-services/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/FilOzone/filecoin-services/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/FilOzone/filecoin-services/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/FilOzone/filecoin-services/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/FilOzone/filecoin-services/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/FilOzone/filecoin-services/compare/v0.3.0...v1.0.0
[0.3.0]: https://github.com/FilOzone/filecoin-services/releases/tag/v0.3.0
[0.2.0]: https://github.com/FilOzone/filecoin-services/releases/tag/v0.2.0
[0.1.0]: https://github.com/FilOzone/filecoin-services/releases/tag/v0.1.0
