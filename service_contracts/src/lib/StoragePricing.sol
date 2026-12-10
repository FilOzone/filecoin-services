// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {Cids} from "@pdp/Cids.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibStorageTerms} from "./LibStorageTerms.sol";
import {StorageTermsFees, StorageTermsRecord} from "./StorageTerms.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DATASET_FEE_PER_MONTH,
    EPOCHS_PER_MONTH,
    SCHEDULE_PIECE_REMOVALS_FEE,
    TERMINATE_FEE,
    TIB_IN_BYTES
} from "./PriceListUSDFC.sol";

/// @notice Prices storage and lifecycle charges in the selected token's smallest unit.
library StoragePricing {
    /// @notice Converts an amount denominated at 18 decimals to the token's precision.
    function scaleAmount(uint256 amount, uint8 decimals) internal pure returns (uint256) {
        return amount / (10 ** (18 - decimals));
    }

    /// @notice Returns a record's fee schedule. Each charge is its amount divided by `divisor`; adding n pieces
    ///         charges (addPiecesBaseFee + n * addPiecesPerPieceFee) / divisor.
    /// @dev Version 1 records return the 18-decimal PriceListUSDFC constants with divisor 10**(18 - tokenDecimals),
    ///      which reproduces scaleAmount exactly, including the single floor over the add-pieces sum. Later versions
    ///      return their own amounts with divisor 1.
    function feeSchedule(StorageTermsRecord storage terms)
        internal
        view
        returns (StorageTermsFees memory fees, uint256 divisor)
    {
        if (terms.version == 1) {
            fees = StorageTermsFees({
                datasetFeePerMonth: uint96(DATASET_FEE_PER_MONTH),
                createDataSetFee: uint96(CREATE_DATA_SET_FEE),
                addPiecesBaseFee: uint96(ADD_PIECES_BASE_FEE),
                addPiecesPerPieceFee: uint96(ADD_PIECES_PER_PIECE_FEE),
                schedulePieceRemovalsFee: uint96(SCHEDULE_PIECE_REMOVALS_FEE),
                terminateFee: uint96(TERMINATE_FEE)
            });
            divisor = 10 ** (18 - terms.tokenDecimals);
        } else {
            fees = StorageTermsFees({
                datasetFeePerMonth: terms.datasetFeePerMonth,
                createDataSetFee: terms.createDataSetFee,
                addPiecesBaseFee: terms.addPiecesBaseFee,
                addPiecesPerPieceFee: terms.addPiecesPerPieceFee,
                schedulePieceRemovalsFee: terms.schedulePieceRemovalsFee,
                terminateFee: terms.terminateFee
            });
            divisor = 1;
        }
    }

    /// @notice Monthly per-data-set fee in the token's smallest unit.
    /// @dev Equals feeSchedule(terms).datasetFeePerMonth / divisor without reading the other fee slots.
    function datasetFeePerMonth(StorageTermsRecord storage terms) internal view returns (uint256) {
        return terms.version == 1 ? scaleAmount(DATASET_FEE_PER_MONTH, terms.tokenDecimals) : terms.datasetFeePerMonth;
    }

    function calculateStorageRate(uint256 leafCount, bytes32 storageTermsId) internal view returns (uint256) {
        if (leafCount == 0) return 0;
        StorageTermsRecord storage terms = LibStorageTerms.getRecord(storageTermsId);
        uint256 monthlyStorage =
            Math.mulDiv(Cids.leafCountToRawSize(leafCount), terms.pricePerTiBPerMonth, TIB_IN_BYTES);
        return (monthlyStorage + datasetFeePerMonth(terms)) / EPOCHS_PER_MONTH;
    }
}
