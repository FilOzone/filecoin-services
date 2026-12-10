// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Cids} from "@pdp/Cids.sol";
import {StoragePricing} from "../src/lib/StoragePricing.sol";
import {LibStorageTerms} from "../src/lib/LibStorageTerms.sol";
import {StorageTerms, StorageTermsFees, StorageTermsRecord, StorageTermsV2} from "../src/lib/StorageTerms.sol";
import {EPOCHS_PER_MONTH, STORAGE_PRICE_PER_TIB_PER_MONTH, TIB_IN_BYTES} from "../src/lib/PriceListUSDFC.sol";

contract StoragePricingTest is Test {
    bytes32 private constant STORAGE_TERMS_LOCATION =
        0xffe2107a587f9a58b0aaa87110a43c1dc6de9e3d39b63f9be37b80538b60ff00;

    function test_zeroAndHashedEquivalentTermsCombineMonthlyChargesBeforeEpochFloor() public {
        address token = address(0xBEEF);
        LibStorageTerms.initialize(token);

        bytes32 termsId = keccak256(
            abi.encode(
                keccak256("filecoin.FWSS.StorageTerms.v1"),
                token,
                uint8(18),
                bytes32(0),
                STORAGE_PRICE_PER_TIB_PER_MONTH
            )
        );
        bytes32 recordSlot = keccak256(abi.encode(termsId, STORAGE_TERMS_LOCATION));
        uint256 flags = uint256(uint160(token)) | (uint256(18) << 160) | (uint256(1) << 168) | (uint256(1) << 176);
        vm.store(address(this), recordSlot, bytes32(flags));
        vm.store(address(this), bytes32(uint256(recordSlot) + 1), bytes32(0));
        vm.store(address(this), bytes32(uint256(recordSlot) + 2), bytes32(STORAGE_PRICE_PER_TIB_PER_MONTH));

        // 1 << 35 leaves represent 127/128 TiB of raw data after Fr32 expansion is removed.
        uint256 oneTiBPaddedLeafCount = 1 << 35;
        assertEq(StoragePricing.calculateStorageRate(oneTiBPaddedLeafCount, bytes32(0)), 30_098_017_939_814);
        assertEq(StoragePricing.calculateStorageRate(oneTiBPaddedLeafCount, termsId), 30_098_017_939_814);
    }

    function test_sixDecimalTermsCombineMonthlyChargesBeforeEpochFloor() public {
        bytes32 termsId = keccak256("six-decimal");
        bytes32 recordSlot = keccak256(abi.encode(termsId, STORAGE_TERMS_LOCATION));
        uint256 flags =
            uint256(uint160(address(0xBEEF))) | (uint256(6) << 160) | (uint256(1) << 168) | (uint256(1) << 176);
        vm.store(address(this), recordSlot, bytes32(flags));
        vm.store(address(this), bytes32(uint256(recordSlot) + 1), bytes32(0));
        vm.store(address(this), bytes32(uint256(recordSlot) + 2), bytes32(uint256(2_500_000)));

        assertEq(StoragePricing.calculateStorageRate(1 << 35, termsId), 30);
    }

    function test_zeroLeavesHaveNoRate() public view {
        assertEq(StoragePricing.calculateStorageRate(0, bytes32(0)), 0);
    }

    function registerV1(StorageTerms calldata terms) external returns (bytes32) {
        return LibStorageTerms.register(terms);
    }

    function registerV2(StorageTermsV2 calldata terms) external returns (bytes32) {
        return LibStorageTerms.registerV2(terms);
    }

    function _termsV2(uint96 datasetFeePerMonth) private pure returns (StorageTermsV2 memory) {
        return StorageTermsV2({
            token: address(0xBEEF),
            tokenDecimals: 6,
            salt: bytes32(0),
            pricePerTiBPerMonth: 2_500_000,
            fees: StorageTermsFees({
                datasetFeePerMonth: datasetFeePerMonth,
                createDataSetFee: 0,
                addPiecesBaseFee: 0,
                addPiecesPerPieceFee: 0,
                schedulePieceRemovalsFee: 0,
                terminateFee: 0
            })
        });
    }

    function test_v1DatasetFeeMatchesFeeSchedule() public {
        uint8[4] memory decimals = [0, 2, 6, 18];
        for (uint256 i = 0; i < decimals.length; i++) {
            bytes32 id = this.registerV1(
                StorageTerms({
                    token: address(0xBEEF), tokenDecimals: decimals[i], salt: bytes32(0), pricePerTiBPerMonth: 1
                })
            );
            StorageTermsRecord storage record = LibStorageTerms.getRecord(id);
            (StorageTermsFees memory fees, uint256 divisor) = StoragePricing.feeSchedule(record);
            assertEq(divisor, 10 ** (18 - decimals[i]));
            assertEq(StoragePricing.datasetFeePerMonth(record), fees.datasetFeePerMonth / divisor);
        }
    }

    function test_v2TermsUseTheirDatasetFeeWithoutRescaling() public {
        // 1 << 35 leaves at 2.5 six-decimal units per TiB is 2_480_468 units per month.
        uint256 monthlyStorage = Math.mulDiv(Cids.leafCountToRawSize(1 << 35), 2_500_000, TIB_IN_BYTES);
        bytes32 withFee = this.registerV2(_termsV2(864_000));
        assertEq(StoragePricing.datasetFeePerMonth(LibStorageTerms.getRecord(withFee)), 864_000);
        assertEq(StoragePricing.calculateStorageRate(1 << 35, withFee), (monthlyStorage + 864_000) / EPOCHS_PER_MONTH);

        bytes32 withoutFee = this.registerV2(_termsV2(0));
        assertEq(StoragePricing.calculateStorageRate(1 << 35, withoutFee), monthlyStorage / EPOCHS_PER_MONTH);
        assertEq(StoragePricing.calculateStorageRate(0, withoutFee), 0);
    }

    function test_v2RecordLayoutMatchesStorageReadme() public {
        StorageTermsV2 memory terms = StorageTermsV2({
            token: address(0xBEEF),
            tokenDecimals: 6,
            salt: bytes32("salt"),
            pricePerTiBPerMonth: 0x0a0a0a0a0a0a0a0a0a0a0a0a,
            fees: StorageTermsFees({
                datasetFeePerMonth: 0x111111111111111111111111,
                createDataSetFee: 0x222222222222222222222222,
                addPiecesBaseFee: 0x333333333333333333333333,
                addPiecesPerPieceFee: 0x444444444444444444444444,
                schedulePieceRemovalsFee: 0x555555555555555555555555,
                terminateFee: 0x666666666666666666666666
            })
        });
        bytes32 id = this.registerV2(terms);
        uint256 recordSlot = uint256(keccak256(abi.encode(id, STORAGE_TERMS_LOCATION)));

        uint256 flags =
            uint256(uint160(address(0xBEEF))) | (uint256(6) << 160) | (uint256(2) << 168) | (uint256(1) << 176);
        assertEq(vm.load(address(this), bytes32(recordSlot)), bytes32(flags));
        assertEq(vm.load(address(this), bytes32(recordSlot + 1)), bytes32("salt"));
        assertEq(
            vm.load(address(this), bytes32(recordSlot + 2)),
            bytes32(uint256(0x0a0a0a0a0a0a0a0a0a0a0a0a) | (uint256(0x111111111111111111111111) << 96))
        );
        assertEq(
            vm.load(address(this), bytes32(recordSlot + 3)),
            bytes32(uint256(0x333333333333333333333333) | (uint256(0x444444444444444444444444) << 96))
        );
        assertEq(
            vm.load(address(this), bytes32(recordSlot + 4)),
            bytes32(uint256(0x222222222222222222222222) | (uint256(0x555555555555555555555555) << 96))
        );
        assertEq(vm.load(address(this), bytes32(recordSlot + 5)), bytes32(uint256(0x666666666666666666666666)));
    }
}
