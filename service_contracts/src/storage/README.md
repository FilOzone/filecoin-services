# FWSS shared storage

`FWSSStorage` declares the complete legacy application layout,
including retired fields and stored structs. FWSS inherits it and uses the same field
names. Previously private fields become internal to allow inherited access.

Preserve the 24 root slots (0–23), field order, types, struct members and packing.
Retired fields must remain in place. Constants and constructor immutables stay in
FWSS; OpenZeppelin state remains in its existing bases and namespaces.

The legacy piece metadata mappings `dataSetPieceMetadata`, `dataSetPieceMetadataKeys` and `scheduledPieceMetadataRemovals` keep their declarations, but FWSS no longer writes them.
The only read left outside the cleanup is the length of `scheduledPieceMetadataRemovals`, which `nextProvingPeriod` checks to refresh the rate.
`FWSSPieceMetadataCleanupModule` lets anyone zero their contents.

Future modules must inherit the shared declarations. Independently appending fields
in different modules can make them write to the same proxy slots. Their actual
compiled layouts and any new storage must be reviewed when modules are introduced.

## Storage terms

`DataSetInfo.storageTermsId` is appended at relative slot 11. Existing datasets
read zero, the independent immutable legacy terms record. No legacy root slot moves.

The catalogue is a mapping from `bytes32` IDs to `StorageTermsRecord` in the
ERC-7201 namespace `filecoin.FWSS.StorageTerms`, rooted at
`0xffe2107a587f9a58b0aaa87110a43c1dc6de9e3d39b63f9be37b80538b60ff00`.
Each mapping entry occupies six slots:

| Relative slot | Contents (byte offsets from least-significant byte) |
|---|---|
| 0 | `address token` 0–19; `uint8 tokenDecimals` 20; `uint8 version` 21; `bool enabled` 22; unused 23–31 |
| 1 | `bytes32 salt` |
| 2 | `uint96 pricePerTiBPerMonth` 0–11; `uint96 datasetFeePerMonth` 12–23; unused 24–31 |
| 3 | `uint96 addPiecesBaseFee` 0–11; `uint96 addPiecesPerPieceFee` 12–23; unused 24–31 |
| 4 | `uint96 createDataSetFee` 0–11; `uint96 schedulePieceRemovalsFee` 12–23; unused 24–31 |
| 5 | `uint96 terminateFee` 0–11; unused 12–31 |

Unused bytes are not declared as reserved fields. Future fields may occupy them
only if existing offsets and widths remain unchanged. Version zero means
unregistered. Version one records charge the `PriceListUSDFC` fee constants
scaled to the token's decimals; their fee fields are zero and never read.
Version two records charge the fee fields as stored, in the token's smallest
unit. Records written before the fee fields existed are version one and read
zero there.
`datasetFeePerMonth` shares slot 2 with the price, so a rate update reads one
slot.

Record zero is initialized from the deployment's legacy currency and is not an
alias or pointer to an ordinary record. Every ordinary definition, including the
exact legacy tuple, occupies its own normally hashed mapping entry. Management
cannot disable record zero; a future explicit migration may write its enabled
flag directly. Initialization is idempotent and never re-enables it afterward.

Fresh proxy initialization writes record zero using the legacy currency passed in
`initialize` calldata. An upgrade from the already-modular system uses
`FWSSStorageTermsMigration` to install routes and initialize that record atomically.


## Verification

Run from `service_contracts/`:

```sh
make gen
make check-josuke
forge test
make update-abi
```

`make check-josuke` compares the storage every module declares with each deployment
`josuke.json` records, including `legacy`: the v1.4.0 monolith at the commit both
networks run. A variable that moves, changes type or shape, or is overlapped by a
different declaration fails; a rename or a dropped variable warns. It also fails when
two modules declare different variables over the same storage bytes. The ABI's
`PlannedUpgrade.internalType` changes its declaring-contract name; tuple encoding is
unchanged.

Fields are internal so that modules inheriting `FWSSStorage` do not export getters.

Layout checks do not execute an upgrade or prove migration behavior. The dispatcher
tests exercise the storage-terms migration through the pre-feature modular upgrade
entry point; view tests separately verify legacy array decoding and V2 term IDs.
