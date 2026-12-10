// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {FWSSOwnable} from "../lib/FWSSOwnable.sol";
import {STORAGE_PRICE_PER_TIB_PER_MONTH, TOKEN_DECIMALS} from "../lib/PriceListUSDFC.sol";
import {LibStorageTerms} from "../lib/LibStorageTerms.sol";
import {StoragePricing} from "../lib/StoragePricing.sol";
import {StorageTerms, StorageTermsFees, StorageTermsRecord, StorageTermsV2} from "../lib/StorageTerms.sol";

/// @notice Owns the immutable storage-terms catalogue used by newly created data sets.
contract FWSSStorageTermsModule is FWSSOwnable {
    event StorageTermsRegistered(bytes32 indexed storageTermsId, StorageTerms terms);
    event StorageTermsV2Registered(bytes32 indexed storageTermsId, StorageTermsV2 terms);
    event StorageTermsDisabled(bytes32 indexed storageTermsId);

    error InvalidTokenDecimals(uint8 tokenDecimals);
    error PriceBelowMinimum(uint96 pricePerTiBPerMonth, uint256 minimumPricePerTiBPerMonth);

    function registerStorageTerms(StorageTerms calldata terms) external onlyOwner returns (bytes32 storageTermsId) {
        _validate(terms.token, terms.tokenDecimals, terms.pricePerTiBPerMonth);
        storageTermsId = LibStorageTerms.register(terms);
        emit StorageTermsRegistered(storageTermsId, terms);
    }

    /// @notice Registers or re-enables terms that carry their own fee schedule.
    /// @dev Fees are in the token's smallest unit, are not rescaled, and may be zero.
    function registerStorageTermsV2(StorageTermsV2 calldata terms) external onlyOwner returns (bytes32 storageTermsId) {
        _validate(terms.token, terms.tokenDecimals, terms.pricePerTiBPerMonth);
        storageTermsId = LibStorageTerms.registerV2(terms);
        emit StorageTermsV2Registered(storageTermsId, terms);
    }

    function disableStorageTerms(bytes32 storageTermsId) external onlyOwner {
        LibStorageTerms.disable(storageTermsId);
        emit StorageTermsDisabled(storageTermsId);
    }

    function getStorageTermsId(StorageTerms calldata terms) external pure returns (bytes32) {
        return LibStorageTerms.getStorageTermsId(terms);
    }

    function getStorageTermsIdV2(StorageTermsV2 calldata terms) external pure returns (bytes32) {
        return LibStorageTerms.getStorageTermsIdV2(terms);
    }

    /// @notice Returns the version 1 fields of any registered terms and whether they are enabled.
    /// @dev The result has no fee schedule or version, so a version 2 ID cannot be recomputed from it. Use
    ///      getStorageTermsFees for the version and the fees data sets under these terms are charged.
    function getStorageTerms(bytes32 storageTermsId) external view returns (StorageTerms memory terms, bool enabled) {
        return LibStorageTerms.get(storageTermsId);
    }

    /// @notice Returns the fee schedule data sets under these terms are charged.
    /// @dev Each charge is its amount divided by `feeDivisor`, rounding down. Adding n pieces charges
    ///      (addPiecesBaseFee + n * addPiecesPerPieceFee) / feeDivisor.
    /// @return version 1 for fees from the 18-decimal USDFC constants, 2 for a schedule the record holds
    /// @return fees The fee amounts
    /// @return feeDivisor 10**(18 - tokenDecimals) for version 1, 1 for version 2
    function getStorageTermsFees(bytes32 storageTermsId)
        external
        view
        returns (uint8 version, StorageTermsFees memory fees, uint256 feeDivisor)
    {
        StorageTermsRecord storage record = LibStorageTerms.getRecord(storageTermsId);
        version = record.version;
        (fees, feeDivisor) = StoragePricing.feeSchedule(record);
    }

    function _validate(address token, uint8 expectedDecimals, uint96 pricePerTiBPerMonth) private view {
        uint8 tokenDecimals = token == address(0) ? uint8(TOKEN_DECIMALS) : IERC20Metadata(token).decimals();
        if (tokenDecimals != expectedDecimals || tokenDecimals > TOKEN_DECIMALS) {
            revert InvalidTokenDecimals(expectedDecimals);
        }
        uint256 minimumPrice =
            (STORAGE_PRICE_PER_TIB_PER_MONTH * 10 ** tokenDecimals + 10 ** TOKEN_DECIMALS - 1) / 10 ** TOKEN_DECIMALS;
        if (pricePerTiBPerMonth < minimumPrice) {
            revert PriceBelowMinimum(pricePerTiBPerMonth, minimumPrice);
        }
    }
}
