// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {StorageTerms, StorageTermsRecord, StorageTermsV2} from "./StorageTerms.sol";
import {STORAGE_PRICE_PER_TIB_PER_MONTH, TOKEN_DECIMALS} from "./PriceListUSDFC.sol";

library LibStorageTerms {
    // ERC-7201 namespace: filecoin.FWSS.StorageTerms
    // keccak256(abi.encode(uint256(keccak256("filecoin.FWSS.StorageTerms")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant STORAGE_LOCATION = 0xffe2107a587f9a58b0aaa87110a43c1dc6de9e3d39b63f9be37b80538b60ff00;
    bytes32 internal constant STORAGE_TERMS_TYPEHASH = keccak256("filecoin.FWSS.StorageTerms.v1");
    bytes32 internal constant STORAGE_TERMS_V2_TYPEHASH = keccak256("filecoin.FWSS.StorageTerms.v2");

    /// @custom:storage-location erc7201:filecoin.FWSS.StorageTerms
    struct Storage {
        mapping(bytes32 id => StorageTermsRecord) records;
    }

    error UnknownStorageTerms(bytes32 id);
    error CannotDisableLegacyStorageTerms();

    function initialize(address usdfc) internal {
        StorageTermsRecord storage record = _storage().records[bytes32(0)];
        if (record.version != 0) return;

        record.token = usdfc;
        record.tokenDecimals = uint8(TOKEN_DECIMALS);
        record.version = 1;
        record.enabled = true;
        record.pricePerTiBPerMonth = uint96(STORAGE_PRICE_PER_TIB_PER_MONTH);
    }

    function getStorageTermsId(StorageTerms calldata terms) internal pure returns (bytes32 id) {
        bytes32 typeHash = STORAGE_TERMS_TYPEHASH;
        // Hash the same five ABI words without allocating an encoded bytes array.
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, typeHash)
            mstore(add(ptr, 0x20), and(calldataload(terms), 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 0x40), and(calldataload(add(terms, 0x20)), 0xff))
            mstore(add(ptr, 0x60), calldataload(add(terms, 0x40)))
            mstore(add(ptr, 0x80), and(calldataload(add(terms, 0x60)), 0xffffffffffffffffffffffff))
            id := keccak256(ptr, 0xa0)
        }
    }

    /// @dev Hashes the type hash followed by the ten static words of `terms` (eleven words in all), fees last in
    ///      declaration order.
    function getStorageTermsIdV2(StorageTermsV2 calldata terms) internal pure returns (bytes32) {
        return keccak256(abi.encode(STORAGE_TERMS_V2_TYPEHASH, terms));
    }

    function get(bytes32 id) internal view returns (StorageTerms memory terms, bool enabled) {
        StorageTermsRecord storage record = getRecord(id);
        terms = StorageTerms({
            token: record.token,
            tokenDecimals: record.tokenDecimals,
            salt: record.salt,
            pricePerTiBPerMonth: record.pricePerTiBPerMonth
        });
        enabled = record.enabled;
    }

    function getRecord(bytes32 id) internal view returns (StorageTermsRecord storage record) {
        record = _storage().records[id];
        if (record.version == 0) revert UnknownStorageTerms(id);
    }

    function register(StorageTerms calldata terms) internal returns (bytes32 id) {
        id = getStorageTermsId(terms);
        StorageTermsRecord storage record = _storage().records[id];
        if (record.version == 0) {
            record.token = terms.token;
            record.tokenDecimals = terms.tokenDecimals;
            record.version = 1;
            record.salt = terms.salt;
            record.pricePerTiBPerMonth = terms.pricePerTiBPerMonth;
        }
        record.enabled = true;
    }

    function registerV2(StorageTermsV2 calldata terms) internal returns (bytes32 id) {
        id = getStorageTermsIdV2(terms);
        StorageTermsRecord storage record = _storage().records[id];
        if (record.version == 0) {
            record.token = terms.token;
            record.tokenDecimals = terms.tokenDecimals;
            record.version = 2;
            record.salt = terms.salt;
            record.pricePerTiBPerMonth = terms.pricePerTiBPerMonth;
            record.datasetFeePerMonth = terms.fees.datasetFeePerMonth;
            record.addPiecesBaseFee = terms.fees.addPiecesBaseFee;
            record.addPiecesPerPieceFee = terms.fees.addPiecesPerPieceFee;
            record.createDataSetFee = terms.fees.createDataSetFee;
            record.schedulePieceRemovalsFee = terms.fees.schedulePieceRemovalsFee;
            record.terminateFee = terms.fees.terminateFee;
        }
        record.enabled = true;
    }

    function disable(bytes32 id) internal {
        // A future upgrade migration can disable record zero by writing its enabled flag directly.
        if (id == bytes32(0)) revert CannotDisableLegacyStorageTerms();
        StorageTermsRecord storage record = getRecord(id);
        record.enabled = false;
    }

    function _storage() private pure returns (Storage storage $) {
        assembly ("memory-safe") {
            $.slot := STORAGE_LOCATION
        }
    }
}
