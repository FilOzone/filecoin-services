// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

struct StorageTerms {
    address token;
    uint8 tokenDecimals;
    bytes32 salt;
    uint96 pricePerTiBPerMonth;
}

/// @notice One-time and per-data-set fees a version 2 record carries, in the token's smallest unit.
/// @dev Values are charged as stored. They are not rescaled by tokenDecimals and may be zero.
struct StorageTermsFees {
    uint96 datasetFeePerMonth;
    uint96 createDataSetFee;
    uint96 addPiecesBaseFee;
    uint96 addPiecesPerPieceFee;
    uint96 schedulePieceRemovalsFee;
    uint96 terminateFee;
}

/// @notice Storage terms with their own fee schedule.
struct StorageTermsV2 {
    address token;
    uint8 tokenDecimals;
    bytes32 salt;
    uint96 pricePerTiBPerMonth;
    StorageTermsFees fees;
}

struct StorageTermsRecord {
    address token;
    uint8 tokenDecimals;
    uint8 version;
    bool enabled;
    bytes32 salt;
    uint96 pricePerTiBPerMonth;
    // Version 2 fee schedule in the token's smallest unit. Zero and unread for version 1, which charges the
    // PriceListUSDFC constants. datasetFeePerMonth shares a slot with the price, so a rate update reads one slot.
    uint96 datasetFeePerMonth;
    uint96 addPiecesBaseFee;
    uint96 addPiecesPerPieceFee;
    uint96 createDataSetFee;
    uint96 schedulePieceRemovalsFee;
    uint96 terminateFee;
}
