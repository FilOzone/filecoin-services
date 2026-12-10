// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.37;

import {FilecoinWarmStorageServiceFixture} from "../helpers/FilecoinWarmStorageServiceFixture.sol";
import {FWSSStorageTermsModule} from "../../src/modules/FWSSStorageTermsModule.sol";
import {FWSSOwnable} from "../../src/lib/FWSSOwnable.sol";
import {LibStorageTerms} from "../../src/lib/LibStorageTerms.sol";
import {StorageTerms, StorageTermsFees, StorageTermsV2} from "../../src/lib/StorageTerms.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DATASET_FEE_PER_MONTH,
    SCHEDULE_PIECE_REMOVALS_FEE,
    TERMINATE_FEE
} from "../../src/lib/PriceListUSDFC.sol";

contract StorageTermsDecimalsToken {
    uint8 private immutable tokenDecimals;

    constructor(uint8 tokenDecimals_) {
        tokenDecimals = tokenDecimals_;
    }

    function decimals() external view returns (uint8) {
        return tokenDecimals;
    }
}

contract FWSSStorageTermsModuleTest is FilecoinWarmStorageServiceFixture {
    function _terms() private view returns (StorageTerms memory) {
        return StorageTerms({
            token: address(mockUSDFC), tokenDecimals: 18, salt: bytes32("terms"), pricePerTiBPerMonth: 2.5 ether
        });
    }

    function _termsV2() private view returns (StorageTermsV2 memory) {
        return StorageTermsV2({
            token: address(mockUSDFC),
            tokenDecimals: 18,
            salt: bytes32("terms"),
            pricePerTiBPerMonth: 2.5 ether,
            fees: StorageTermsFees({
                datasetFeePerMonth: 1,
                createDataSetFee: 2,
                addPiecesBaseFee: 3,
                addPiecesPerPieceFee: 4,
                schedulePieceRemovalsFee: 5,
                terminateFee: 6
            })
        });
    }

    function _assertFees(StorageTermsFees memory actual, StorageTermsFees memory expected) private pure {
        assertEq(actual.datasetFeePerMonth, expected.datasetFeePerMonth, "datasetFeePerMonth");
        assertEq(actual.createDataSetFee, expected.createDataSetFee, "createDataSetFee");
        assertEq(actual.addPiecesBaseFee, expected.addPiecesBaseFee, "addPiecesBaseFee");
        assertEq(actual.addPiecesPerPieceFee, expected.addPiecesPerPieceFee, "addPiecesPerPieceFee");
        assertEq(actual.schedulePieceRemovalsFee, expected.schedulePieceRemovalsFee, "schedulePieceRemovalsFee");
        assertEq(actual.terminateFee, expected.terminateFee, "terminateFee");
    }

    function _module() private view returns (FWSSStorageTermsModule) {
        return FWSSStorageTermsModule(address(pdpServiceWithPayments));
    }

    function testFreshDeploymentInitializesLegacyTerms() public view {
        (StorageTerms memory terms, bool enabled) = _module().getStorageTerms(bytes32(0));
        assertEq(terms.token, address(mockUSDFC));
        assertEq(terms.tokenDecimals, 18);
        assertEq(terms.salt, bytes32(0));
        assertEq(terms.pricePerTiBPerMonth, 2.5 ether);
        assertTrue(enabled);
    }

    function testRegisterDisableAndReregisterTerms() public {
        StorageTerms memory terms = _terms();
        bytes32 id = _module().registerStorageTerms(terms);
        assertEq(id, _module().getStorageTermsId(terms));

        (StorageTerms memory stored, bool enabled) = _module().getStorageTerms(id);
        assertEq(stored.token, terms.token);
        assertEq(stored.tokenDecimals, terms.tokenDecimals);
        assertEq(stored.salt, terms.salt);
        assertEq(stored.pricePerTiBPerMonth, terms.pricePerTiBPerMonth);
        assertTrue(enabled);

        _module().disableStorageTerms(id);
        (, enabled) = _module().getStorageTerms(id);
        assertFalse(enabled);
        _module().registerStorageTerms(terms);
        (, enabled) = _module().getStorageTerms(id);
        assertTrue(enabled);
    }

    function testDistinctSaltsHaveIndependentEnabledStateAndMaxPriceRoundTrips() public {
        StorageTerms memory first = _terms();
        StorageTerms memory second = _terms();
        second.salt = bytes32("other");
        second.pricePerTiBPerMonth = type(uint96).max;

        bytes32 firstId = _module().registerStorageTerms(first);
        bytes32 secondId = _module().registerStorageTerms(second);
        assertTrue(firstId != secondId);

        _module().disableStorageTerms(firstId);
        (, bool firstEnabled) = _module().getStorageTerms(firstId);
        (StorageTerms memory storedSecond, bool secondEnabled) = _module().getStorageTerms(secondId);
        assertFalse(firstEnabled);
        assertTrue(secondEnabled);
        assertEq(storedSecond.pricePerTiBPerMonth, type(uint96).max);
    }

    function testLegacyDefinitionRegistersIndependentHashedRecord() public {
        StorageTerms memory legacy = StorageTerms({
            token: address(mockUSDFC), tokenDecimals: 18, salt: bytes32(0), pricePerTiBPerMonth: 2.5 ether
        });
        bytes32 id = _module().registerStorageTerms(legacy);
        assertEq(
            id,
            keccak256(
                abi.encode(
                    keccak256("filecoin.FWSS.StorageTerms.v1"),
                    legacy.token,
                    legacy.tokenDecimals,
                    legacy.salt,
                    legacy.pricePerTiBPerMonth
                )
            )
        );
        _module().disableStorageTerms(id);
        (, bool hashedEnabled) = _module().getStorageTerms(id);
        (, bool legacyEnabled) = _module().getStorageTerms(bytes32(0));
        assertFalse(hashedEnabled);
        assertTrue(legacyEnabled);
    }

    function testCannotDisableLegacyStorageTerms() public {
        vm.expectRevert(LibStorageTerms.CannotDisableLegacyStorageTerms.selector);
        _module().disableStorageTerms(bytes32(0));
    }

    function testFuzzStorageTermsIdMatchesAbiEncoding(
        address token,
        uint8 tokenDecimals,
        bytes32 salt,
        uint96 pricePerTiBPerMonth
    ) public view {
        StorageTerms memory terms = StorageTerms({
            token: token, tokenDecimals: tokenDecimals, salt: salt, pricePerTiBPerMonth: pricePerTiBPerMonth
        });
        bytes32 expected = keccak256(
            abi.encode(keccak256("filecoin.FWSS.StorageTerms.v1"), token, tokenDecimals, salt, pricePerTiBPerMonth)
        );
        assertEq(_module().getStorageTermsId(terms), expected);
    }

    function testOnlyOwnerMayRegisterOrDisable() public {
        StorageTerms memory terms = _terms();
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(FWSSOwnable.OwnableUnauthorizedAccount.selector, client));
        _module().registerStorageTerms(terms);
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(FWSSOwnable.OwnableUnauthorizedAccount.selector, client));
        _module().disableStorageTerms(bytes32(0));
    }

    function testRejectsUnknownTermsAndInvalidDecimalsOrPrice() public {
        vm.expectRevert(abi.encodeWithSelector(LibStorageTerms.UnknownStorageTerms.selector, bytes32(uint256(1))));
        _module().getStorageTerms(bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(LibStorageTerms.UnknownStorageTerms.selector, bytes32(uint256(1))));
        _module().disableStorageTerms(bytes32(uint256(1)));

        StorageTerms memory invalidDecimals = _terms();
        invalidDecimals.tokenDecimals = 17;
        vm.expectRevert(abi.encodeWithSelector(FWSSStorageTermsModule.InvalidTokenDecimals.selector, uint8(17)));
        _module().registerStorageTerms(invalidDecimals);

        StorageTerms memory lowPrice = _terms();
        lowPrice.pricePerTiBPerMonth = 2.5 ether - 1;
        vm.expectPartialRevert(FWSSStorageTermsModule.PriceBelowMinimum.selector);
        _module().registerStorageTerms(lowPrice);
    }

    function testRejectsTokenDecimalsAboveEighteen() public {
        StorageTerms memory terms = StorageTerms({
            token: address(new StorageTermsDecimalsToken(19)),
            tokenDecimals: 19,
            salt: bytes32("nineteen"),
            pricePerTiBPerMonth: 1
        });
        vm.expectRevert(abi.encodeWithSelector(FWSSStorageTermsModule.InvalidTokenDecimals.selector, uint8(19)));
        _module().registerStorageTerms(terms);
    }

    function testRoundsMinimumPriceUpForZeroDecimalTokens() public {
        address token = address(new StorageTermsDecimalsToken(0));
        StorageTerms memory low =
            StorageTerms({token: token, tokenDecimals: 0, salt: bytes32("zero-low"), pricePerTiBPerMonth: 2});
        vm.expectRevert(
            abi.encodeWithSelector(FWSSStorageTermsModule.PriceBelowMinimum.selector, uint96(2), uint256(3))
        );
        _module().registerStorageTerms(low);

        StorageTerms memory minimum = low;
        minimum.salt = bytes32("zero-minimum");
        minimum.pricePerTiBPerMonth = 3;
        _module().registerStorageTerms(minimum);
    }

    function testRegistersNativeTermsAtEighteenDecimals() public {
        StorageTerms memory nativeTerms = StorageTerms({
            token: address(0), tokenDecimals: 18, salt: bytes32("native"), pricePerTiBPerMonth: 2.5 ether
        });
        bytes32 id = _module().registerStorageTerms(nativeTerms);
        (StorageTerms memory stored, bool enabled) = _module().getStorageTerms(id);
        assertEq(stored.token, address(0));
        assertTrue(enabled);
    }

    function testRegisterDisableAndReregisterTermsV2() public {
        StorageTermsV2 memory terms = _termsV2();
        bytes32 expectedId = _module().getStorageTermsIdV2(terms);
        vm.expectEmit(address(pdpServiceWithPayments));
        emit FWSSStorageTermsModule.StorageTermsV2Registered(expectedId, terms);
        bytes32 id = _module().registerStorageTermsV2(terms);
        assertEq(id, expectedId);

        (StorageTerms memory stored, bool enabled) = _module().getStorageTerms(id);
        assertEq(stored.token, terms.token);
        assertEq(stored.tokenDecimals, terms.tokenDecimals);
        assertEq(stored.salt, terms.salt);
        assertEq(stored.pricePerTiBPerMonth, terms.pricePerTiBPerMonth);
        assertTrue(enabled);
        (uint8 version, StorageTermsFees memory fees, uint256 feeDivisor) = _module().getStorageTermsFees(id);
        assertEq(version, 2);
        _assertFees(fees, terms.fees);
        assertEq(feeDivisor, 1);

        _module().disableStorageTerms(id);
        (, enabled) = _module().getStorageTerms(id);
        assertFalse(enabled);

        // Re-registering re-enables the record and cannot change it.
        assertEq(_module().registerStorageTermsV2(terms), id);
        (, enabled) = _module().getStorageTerms(id);
        assertTrue(enabled);
        (, fees,) = _module().getStorageTermsFees(id);
        _assertFees(fees, terms.fees);
    }

    function testFuzzStorageTermsV2IdMatchesAbiEncoding(StorageTermsV2 memory terms) public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("filecoin.FWSS.StorageTerms.v2"),
                terms.token,
                terms.tokenDecimals,
                terms.salt,
                terms.pricePerTiBPerMonth,
                terms.fees.datasetFeePerMonth,
                terms.fees.createDataSetFee,
                terms.fees.addPiecesBaseFee,
                terms.fees.addPiecesPerPieceFee,
                terms.fees.schedulePieceRemovalsFee,
                terms.fees.terminateFee
            )
        );
        assertEq(_module().getStorageTermsIdV2(terms), expected);
    }

    function testV2RecordWithConstantFeesIsIndependentOfV1Record() public {
        StorageTerms memory v1 = _terms();
        StorageTermsV2 memory v2 = _termsV2();
        v2.fees = StorageTermsFees({
            datasetFeePerMonth: uint96(DATASET_FEE_PER_MONTH),
            createDataSetFee: uint96(CREATE_DATA_SET_FEE),
            addPiecesBaseFee: uint96(ADD_PIECES_BASE_FEE),
            addPiecesPerPieceFee: uint96(ADD_PIECES_PER_PIECE_FEE),
            schedulePieceRemovalsFee: uint96(SCHEDULE_PIECE_REMOVALS_FEE),
            terminateFee: uint96(TERMINATE_FEE)
        });
        bytes32 v1Id = _module().registerStorageTerms(v1);
        bytes32 v2Id = _module().registerStorageTermsV2(v2);
        assertNotEq(v1Id, v2Id);

        _module().disableStorageTerms(v1Id);
        (, bool v1Enabled) = _module().getStorageTerms(v1Id);
        (, bool v2Enabled) = _module().getStorageTerms(v2Id);
        assertFalse(v1Enabled);
        assertTrue(v2Enabled);
        (uint8 v1Version,,) = _module().getStorageTermsFees(v1Id);
        (uint8 v2Version,,) = _module().getStorageTermsFees(v2Id);
        assertEq(v1Version, 1);
        assertEq(v2Version, 2);
    }

    function testV2MaxAndDistinctFeesRoundTrip() public {
        StorageTermsV2 memory maxTerms = _termsV2();
        maxTerms.salt = bytes32("max");
        maxTerms.pricePerTiBPerMonth = type(uint96).max;
        maxTerms.fees = StorageTermsFees({
            datasetFeePerMonth: type(uint96).max,
            createDataSetFee: type(uint96).max,
            addPiecesBaseFee: type(uint96).max,
            addPiecesPerPieceFee: type(uint96).max,
            schedulePieceRemovalsFee: type(uint96).max,
            terminateFee: type(uint96).max
        });
        bytes32 maxId = _module().registerStorageTermsV2(maxTerms);
        // Neighbouring fields differ in every byte so a packing mistake shows up as a wrong value.
        StorageTermsV2 memory distinct = _termsV2();
        distinct.fees = StorageTermsFees({
            datasetFeePerMonth: 0x111111111111111111111111,
            createDataSetFee: 0x222222222222222222222222,
            addPiecesBaseFee: 0x333333333333333333333333,
            addPiecesPerPieceFee: 0x444444444444444444444444,
            schedulePieceRemovalsFee: 0x555555555555555555555555,
            terminateFee: 0x666666666666666666666666
        });
        bytes32 distinctId = _module().registerStorageTermsV2(distinct);

        (StorageTerms memory stored,) = _module().getStorageTerms(maxId);
        assertEq(stored.pricePerTiBPerMonth, type(uint96).max);
        (, StorageTermsFees memory fees,) = _module().getStorageTermsFees(maxId);
        _assertFees(fees, maxTerms.fees);
        (stored,) = _module().getStorageTerms(distinctId);
        assertEq(stored.pricePerTiBPerMonth, distinct.pricePerTiBPerMonth);
        assertEq(stored.salt, distinct.salt);
        (, fees,) = _module().getStorageTermsFees(distinctId);
        _assertFees(fees, distinct.fees);
    }

    function testOnlyOwnerMayRegisterV2() public {
        StorageTermsV2 memory terms = _termsV2();
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(FWSSOwnable.OwnableUnauthorizedAccount.selector, client));
        _module().registerStorageTermsV2(terms);
    }

    function testV2RejectsInvalidDecimalsOrPrice() public {
        StorageTermsV2 memory invalidDecimals = _termsV2();
        invalidDecimals.tokenDecimals = 17;
        vm.expectRevert(abi.encodeWithSelector(FWSSStorageTermsModule.InvalidTokenDecimals.selector, uint8(17)));
        _module().registerStorageTermsV2(invalidDecimals);

        StorageTermsV2 memory lowPrice = _termsV2();
        lowPrice.pricePerTiBPerMonth = 2.5 ether - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                FWSSStorageTermsModule.PriceBelowMinimum.selector, uint96(2.5 ether - 1), uint256(2.5 ether)
            )
        );
        _module().registerStorageTermsV2(lowPrice);
    }

    function testV1FeesReportConstantsAndDivisor() public {
        StorageTermsFees memory constants = StorageTermsFees({
            datasetFeePerMonth: uint96(DATASET_FEE_PER_MONTH),
            createDataSetFee: uint96(CREATE_DATA_SET_FEE),
            addPiecesBaseFee: uint96(ADD_PIECES_BASE_FEE),
            addPiecesPerPieceFee: uint96(ADD_PIECES_PER_PIECE_FEE),
            schedulePieceRemovalsFee: uint96(SCHEDULE_PIECE_REMOVALS_FEE),
            terminateFee: uint96(TERMINATE_FEE)
        });
        (uint8 version, StorageTermsFees memory fees, uint256 feeDivisor) = _module().getStorageTermsFees(bytes32(0));
        assertEq(version, 1);
        _assertFees(fees, constants);
        assertEq(feeDivisor, 1);

        StorageTerms memory sixDecimal = StorageTerms({
            token: address(new StorageTermsDecimalsToken(6)),
            tokenDecimals: 6,
            salt: bytes32("six"),
            pricePerTiBPerMonth: 2_500_000
        });
        bytes32 sixDecimalId = _module().registerStorageTerms(sixDecimal);
        (version, fees, feeDivisor) = _module().getStorageTermsFees(sixDecimalId);
        assertEq(version, 1);
        _assertFees(fees, constants);
        assertEq(feeDivisor, 1e12);

        vm.expectRevert(abi.encodeWithSelector(LibStorageTerms.UnknownStorageTerms.selector, bytes32(uint256(1))));
        _module().getStorageTermsFees(bytes32(uint256(1)));
    }
}
