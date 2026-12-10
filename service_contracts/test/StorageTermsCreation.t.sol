// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.37;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Cids} from "@pdp/Cids.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinWarmStorageServiceFixture} from "./helpers/FilecoinWarmStorageServiceFixture.sol";
import {FWSSDataSetModule} from "../src/modules/FWSSDataSetModule.sol";
import {FWSSStorageTermsModule} from "../src/modules/FWSSStorageTermsModule.sol";
import {StorageTerms, StorageTermsFees, StorageTermsV2} from "../src/lib/StorageTerms.sol";
import {
    DATASET_FEE_PER_MONTH,
    DEFAULT_LOCKUP_PERIOD,
    EPOCHS_PER_MONTH,
    TIB_IN_BYTES
} from "../src/lib/PriceListUSDFC.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {DataSetInfoView} from "../src/lib/FWSSViewTypes.sol";
import {Errors} from "../src/Errors.sol";

contract CreationSixDecimalToken is ERC20 {
    constructor() ERC20("Creation USD", "CUSD") {
        _mint(msg.sender, 1_000_000e6);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract CreationTwoDecimalToken is ERC20 {
    constructor() ERC20("Low Precision USD", "LPUSD") {
        _mint(msg.sender, 1_000_000e2);
    }

    function decimals() public pure override returns (uint8) {
        return 2;
    }
}

contract StorageTermsCreationTest is FilecoinWarmStorageServiceFixture {
    uint256 private constant PAYER_KEY = 0x627;
    uint256 private constant SESSION_KEY = 0x614;
    address private payer;
    CreationSixDecimalToken private token;
    FWSSStorageTermsModule private termsModule;
    bytes32 private termsId;

    function setUp() public override {
        super.setUp();
        payer = vm.addr(PAYER_KEY);
        termsModule = FWSSStorageTermsModule(address(pdpServiceWithPayments));
        token = new CreationSixDecimalToken();
        termsId = termsModule.registerStorageTerms(
            StorageTerms({token: address(token), tokenDecimals: 6, salt: bytes32(0), pricePerTiBPerMonth: 2_500_000})
        );
        _fund(IERC20(address(token)), 100e6);
        _fund(IERC20(address(mockUSDFC)), 100e18);
    }

    function _fund(IERC20 currency, uint256 amount) private {
        require(currency.transfer(payer, amount));
        vm.startPrank(payer);
        currency.approve(address(payments), amount);
        payments.deposit(currency, payer, amount);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, amount, amount, 86400);
        vm.stopPrank();
    }

    function _payload(bytes32 id, uint256 nonce, uint256 signerKey, bool explicitTerms, bool cdn)
        private
        view
        returns (bytes memory)
    {
        string[] memory keys = new string[](cdn ? 1 : 0);
        string[] memory values = new string[](cdn ? 1 : 0);
        bytes32 metadataHash = keccak256("");
        if (cdn) {
            keys[0] = "withCDN";
            values[0] = "true";
            metadataHash = keccak256(
                abi.encodePacked(
                    keccak256(
                        abi.encode(
                            keccak256("MetadataEntry(string key,string value)"), keccak256("withCDN"), keccak256("true")
                        )
                    )
                )
            );
        }
        bytes32 structHash;
        if (explicitTerms) {
            structHash = keccak256(
                abi.encode(
                    keccak256(
                        "CreateDataSetWithStorageTerms(uint256 clientDataSetId,address payee,MetadataEntry[] metadata,bytes32 storageTermsId)MetadataEntry(string key,string value)"
                    ),
                    nonce,
                    serviceProvider,
                    metadataHash,
                    id
                )
            );
        } else {
            structHash = keccak256(abi.encode(CREATE_DATA_SET_TYPEHASH, nonce, serviceProvider, metadataHash));
        }
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("FilecoinWarmStorageService"),
                keccak256("1"),
                block.chainid,
                address(pdpServiceWithPayments)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, keccak256(abi.encodePacked(hex"1901", domain, structHash)));
        bytes memory signature = abi.encodePacked(r, s, v);
        if (explicitTerms) return abi.encode(payer, nonce, keys, values, signature, id);
        return abi.encode(payer, nonce, keys, values, signature);
    }

    function _create(bytes memory payload) private returns (uint256) {
        vm.prank(serviceProvider);
        return mockPDPVerifier.createDataSet(pdpServiceWithPayments, payload);
    }

    function testSignedTermsSelectCurrencyAndScaleInitialFees() public {
        uint256 id = _create(_payload(termsId, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertEq(address(rail.token), address(token));
        assertEq(rail.from, payer);
        assertEq(rail.lockupFixed, 500_000);
        assertEq(info.lifecycleReserveBalance, 500_000);
        assertEq(info.pendingOneTimePayments, 25_000);
        assertEq(pdpServiceWithPayments.getDataSetV2(id).storageTermsId, termsId);
    }

    function testDisabledSixDecimalTermsContinueChargingAddPiecesAndReplenish() public {
        uint256 id = _create(_payload(termsId, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        termsModule.disableStorageTerms(termsId);

        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 4, keccak256("six-decimal-piece"));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), id, 0, pieces, 2, FAKE_SIGNATURE, keys, values
        );

        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 464_000, "25k + 8k + 3k charged");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 464_000);

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        for (uint256 i = 0; i < 63; i++) {
            makeSignaturePass(payer);
            mockPDPVerifier.piecesScheduledRemove(
                id, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
            );
        }

        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 441_000, "63 scaled removal fees remain pending");
        assertEq(info.lifecycleReserveBalance, 941_000, "reserve replenishes in six-decimal units");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 941_000);
    }

    function testDisabledSixDecimalTermsChargeSignedTermination() public {
        uint256 id = _create(_payload(termsId, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        termsModule.disableStorageTerms(termsId);
        (, uint256 payeeBefore,,) = payments.getAccountInfoIfSettled(IERC20(address(token)), serviceProvider);

        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(id, abi.encode(FAKE_SIGNATURE));

        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 0);
        uint256 networkFee = (31_000 * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
            / payments.NETWORK_FEE_DENOMINATOR();
        (, uint256 payeeAfter,,) = payments.getAccountInfoIfSettled(IERC20(address(token)), serviceProvider);
        assertEq(payeeAfter - payeeBefore, 31_000 - networkFee, "scaled create and termination fees paid");
    }

    function testZeroFeeSignedTerminationEndsImmediatelyAndReleasesLockup() public {
        CreationTwoDecimalToken lowPrecisionToken = new CreationTwoDecimalToken();
        IERC20 currency = IERC20(address(lowPrecisionToken));
        bytes32 lowPrecisionTerms = termsModule.registerStorageTerms(
            StorageTerms({token: address(currency), tokenDecimals: 2, salt: bytes32(0), pricePerTiBPerMonth: 1_000e2})
        );
        _fund(currency, 10_000e2);
        uint256 id = _create(_payload(lowPrecisionTerms, 1, PAYER_KEY, true, false));
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 35, keccak256("low-precision-piece"));
        string[] memory empty = new string[](0);
        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), id, 0, pieces, 2, FAKE_SIGNATURE, empty, empty
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertEq(info.pendingOneTimePayments, 0, "earlier fees flushed");
        assertEq(info.lifecycleReserveBalance, 47, "scaled create and add fees charged");
        assertEq(rail.paymentRate, 1, "nonzero streaming lockup");
        (, uint256 fundsBefore, uint256 availableBefore,) = payments.getAccountInfoIfSettled(currency, payer);
        assertLt(availableBefore, fundsBefore, "funds locked before termination");

        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(id, abi.encode(FAKE_SIGNATURE));

        rail = payments.getRail(info.pdpRailId);
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(rail.endEpoch, block.number, "consent must end payment immediately");
        assertEq(info.pdpEndEpoch, block.number);
        assertEq(rail.lockupPeriod, 0);
        assertEq(rail.lockupFixed, 0);
        assertEq(info.lifecycleReserveBalance, 0);
        (, uint256 fundsAfter, uint256 availableAfter,) = payments.getAccountInfoIfSettled(currency, payer);
        assertEq(fundsAfter, fundsBefore, "zero termination fee");
        assertEq(availableAfter, fundsAfter, "all lockup released");
    }

    function testTermsIdIsBoundBySignature() public {
        bytes memory payload = _payload(termsId, 1, PAYER_KEY, true, false);
        // Replace the signed terms ID with another enabled ID (the legacy zero record).
        assembly ("memory-safe") {
            mstore(add(payload, 192), 0)
        }
        vm.expectPartialRevert(Errors.InvalidSignature.selector);
        _create(payload);
    }

    function testExplicitZeroUsesNewSignatureType() public {
        uint256 id = _create(_payload(bytes32(0), 1, PAYER_KEY, true, false));
        assertEq(pdpServiceWithPayments.getDataSetV2(id).storageTermsId, bytes32(0));
        assertEq(address(payments.getRail(pdpServiceWithPayments.getDataSet(id).pdpRailId).token), address(mockUSDFC));
    }

    function testLegacySignatureCannotAuthorizeNewPayload() public {
        bytes memory legacy = _payload(bytes32(0), 1, PAYER_KEY, false, false);
        (address p, uint256 nonce, string[] memory keys, string[] memory values, bytes memory signature) =
            abi.decode(legacy, (address, uint256, string[], string[], bytes));
        vm.expectPartialRevert(Errors.InvalidSignature.selector);
        _create(abi.encode(p, nonce, keys, values, signature, bytes32(0)));
    }

    function testExistingSessionScopeAuthorizesTermsAndRevocationApplies() public {
        bytes32[] memory scopes = new bytes32[](1);
        scopes[0] = CREATE_DATA_SET_TYPEHASH;
        vm.prank(payer);
        sessionKeyRegistry.login(vm.addr(SESSION_KEY), block.timestamp + 100, scopes, "terms");
        uint256 id = _create(_payload(termsId, 1, SESSION_KEY, true, false));
        assertEq(pdpServiceWithPayments.getDataSet(id).payer, payer);
        vm.prank(payer);
        sessionKeyRegistry.revoke(vm.addr(SESSION_KEY), scopes, "terms");
        vm.expectPartialRevert(Errors.InvalidSignature.selector);
        _create(_payload(termsId, 2, SESSION_KEY, true, false));
    }

    function testDisablingExactLegacyDefinitionLeavesBothZeroPayloadVariantsEnabled() public {
        bytes32 hashedLegacyId = termsModule.registerStorageTerms(
            StorageTerms({
                token: address(mockUSDFC), tokenDecimals: 18, salt: bytes32(0), pricePerTiBPerMonth: 2.5 ether
            })
        );
        assertNotEq(hashedLegacyId, bytes32(0));
        termsModule.disableStorageTerms(hashedLegacyId);
        vm.expectRevert(abi.encodeWithSelector(FWSSDataSetModule.StorageTermsNotEnabled.selector, hashedLegacyId));
        _create(_payload(hashedLegacyId, 1, PAYER_KEY, true, false));

        uint256 legacyId = _create(_payload(bytes32(0), 1, PAYER_KEY, false, false));
        uint256 explicitZeroId = _create(_payload(bytes32(0), 2, PAYER_KEY, true, false));
        assertEq(pdpServiceWithPayments.getDataSetV2(legacyId).storageTermsId, bytes32(0));
        assertEq(pdpServiceWithPayments.getDataSetV2(explicitZeroId).storageTermsId, bytes32(0));
    }

    function testReplayProtectionIsSharedAcrossPayloadVariants() public {
        _create(_payload(bytes32(0), 1, PAYER_KEY, false, false));
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 1));
        _create(_payload(termsId, 1, PAYER_KEY, true, false));
    }

    function testDisabledTermsBlockCreation() public {
        termsModule.disableStorageTerms(termsId);
        bytes memory payload = _payload(termsId, 1, PAYER_KEY, true, false);
        vm.expectRevert(abi.encodeWithSelector(FWSSDataSetModule.StorageTermsNotEnabled.selector, termsId));
        _create(payload);
    }

    function testUnknownTermsCannotCreateDataSet() public {
        bytes32 unknownId = keccak256("unregistered");
        bytes memory payload = _payload(unknownId, 1, PAYER_KEY, true, false);
        vm.expectRevert(abi.encodeWithSignature("UnknownStorageTerms(bytes32)", unknownId));
        _create(payload);
    }

    function testUnsupportedPayloadHeadIsRejected() public {
        bytes memory payload = _payload(termsId, 1, PAYER_KEY, true, false);
        assembly ("memory-safe") {
            mstore(add(payload, 96), 224)
        }
        vm.expectRevert(abi.encodeWithSelector(FWSSDataSetModule.UnsupportedExtraDataVariant.selector, 224));
        _create(payload);
    }

    function testTruncatedTermsHeadIsRejected() public {
        bytes memory payload = _payload(termsId, 1, PAYER_KEY, true, false);
        assembly ("memory-safe") {
            mstore(payload, 160)
        }
        vm.expectRevert();
        _create(payload);
    }

    function testFilBeamRejectsNonUSDFCAndAcceptsSaltedUSDFCTerms() public {
        vm.expectRevert(abi.encodeWithSelector(FWSSDataSetModule.CDNUnsupportedCurrency.selector, address(token)));
        _create(_payload(termsId, 1, PAYER_KEY, true, true));
        bytes32 usdfcTerms = termsModule.registerStorageTerms(
            StorageTerms({
                token: address(mockUSDFC), tokenDecimals: 18, salt: bytes32(uint256(1)), pricePerTiBPerMonth: 3e18
            })
        );
        uint256 id = _create(_payload(usdfcTerms, 1, PAYER_KEY, true, true));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(address(payments.getRail(info.cacheMissRailId).token), address(mockUSDFC));
        assertEq(address(payments.getRail(info.cdnRailId).token), address(mockUSDFC));
        assertEq(pdpServiceWithPayments.getDataSetV2(id).storageTermsId, usdfcTerms);
    }

    function _registerV2(address currency, uint8 decimals, uint96 price, StorageTermsFees memory fees)
        private
        returns (bytes32)
    {
        return termsModule.registerStorageTermsV2(
            StorageTermsV2({
                token: currency, tokenDecimals: decimals, salt: bytes32(0), pricePerTiBPerMonth: price, fees: fees
            })
        );
    }

    function _fees(uint96 dataset, uint96 create, uint96 base, uint96 perPiece, uint96 removals, uint96 terminate)
        private
        pure
        returns (StorageTermsFees memory)
    {
        return StorageTermsFees({
            datasetFeePerMonth: dataset,
            createDataSetFee: create,
            addPiecesBaseFee: base,
            addPiecesPerPieceFee: perPiece,
            schedulePieceRemovalsFee: removals,
            terminateFee: terminate
        });
    }

    function _addPieces(uint256 id, uint256 firstAdded, uint256 count, uint8 height) private {
        Cids.Cid[] memory pieces = new Cids.Cid[](count);
        for (uint256 i = 0; i < count; i++) {
            pieces[i] = Cids.CommPv2FromDigest(0, height, keccak256(abi.encode(id, firstAdded + i)));
        }
        string[] memory empty = new string[](0);
        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), id, firstAdded, pieces, 2, FAKE_SIGNATURE, empty, empty
        );
    }

    function _scheduleRemoval(uint256 id) private {
        uint256[] memory pieceIds = new uint256[](1);
        makeSignaturePass(payer);
        mockPDPVerifier.piecesScheduledRemove(id, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE));
    }

    function _payeeFunds(IERC20 currency) private view returns (uint256 funds) {
        (, funds,,) = payments.getAccountInfoIfSettled(currency, serviceProvider);
    }

    function _afterNetworkFee(uint256 amount) private view returns (uint256) {
        return amount - (amount * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
            / payments.NETWORK_FEE_DENOMINATOR();
    }

    function testZeroFeeTermsChargeNoOneTimeFees() public {
        IERC20 currency = IERC20(address(mockUSDFC));
        bytes32 zeroFees = _registerV2(address(currency), 18, 2.5e18, _fees(0, 0, 0, 0, 0, 0));
        uint256 id = _create(_payload(zeroFees, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0, "no create fee");
        assertEq(info.lifecycleReserveBalance, 0.5e18, "reserve seeded at the scaled target");
        uint256 payeeBefore = _payeeFunds(currency);

        _addPieces(id, 0, 1, 35);
        info = pdpServiceWithPayments.getDataSet(id);
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 0.5e18, "no add-pieces fee");
        assertEq(rail.lockupFixed, 0.5e18);
        assertEq(
            rail.paymentRate,
            Math.mulDiv(Cids.leafCountToRawSize(1 << 35), 2.5e18, TIB_IN_BYTES) / EPOCHS_PER_MONTH,
            "storage only, no dataset fee"
        );
        assertEq(_payeeFunds(currency), payeeBefore, "no one-time payment");

        (uint256 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 deadline = block.number + maxPeriod;
        _nextProvingPeriod(id, deadline - challengeWindow / 2, 1 << 35);
        _scheduleRemoval(id);
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0, "no removal fee");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 0.5e18, "no replenishment");

        vm.roll(deadline + 1);
        _nextProvingPeriod(id, deadline + maxPeriod - challengeWindow / 2, 0);
        assertEq(payments.getRail(info.pdpRailId).paymentRate, 0, "removal reprices without a pending fee");

        (, uint256 fundsBefore, uint256 availableBefore,) = payments.getAccountInfoIfSettled(currency, payer);
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(id, abi.encode(FAKE_SIGNATURE));
        rail = payments.getRail(info.pdpRailId);
        assertEq(rail.endEpoch, block.number, "consent ends payment immediately");
        assertEq(rail.lockupPeriod, 0);
        assertEq(rail.lockupFixed, 0);
        (, uint256 fundsAfter, uint256 availableAfter,) = payments.getAccountInfoIfSettled(currency, payer);
        assertEq(fundsAfter, fundsBefore, "no termination fee");
        assertEq(availableAfter - availableBefore, 0.5e18, "whole reserve released");
    }

    function testZeroDatasetFeeCreateNeedsNoRateHeadroom() public {
        IERC20 currency = IERC20(address(mockUSDFC));
        bytes32 zeroFees = _registerV2(address(currency), 18, 2.5e18, _fees(0, 0, 0, 0, 0, 0));
        // No rate allowance, and lockup allowance for exactly the lifecycle reserve.
        vm.prank(payer);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, 0, 0.5e18, 86400);

        bytes memory legacyTerms = _payload(bytes32(0), 1, PAYER_KEY, true, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientRateAllowance.selector,
                payer,
                address(pdpServiceWithPayments),
                0,
                0,
                DATASET_FEE_PER_MONTH / EPOCHS_PER_MONTH
            )
        );
        _create(legacyTerms);

        uint256 id = _create(_payload(zeroFees, 1, PAYER_KEY, true, false));
        assertEq(payments.getRail(pdpServiceWithPayments.getDataSet(id).pdpRailId).lockupFixed, 0.5e18);
    }

    function testDisabledCustomFeeTermsChargeTheirScheduleInTokenUnits() public {
        IERC20 currency = IERC20(address(token));
        bytes32 custom = _registerV2(address(currency), 6, 2_500_000, _fees(864_000, 12_345, 11, 7, 13, 17));
        uint256 id = _create(_payload(custom, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 12_345, "create fee is not rescaled");
        assertEq(info.lifecycleReserveBalance, 500_000);
        termsModule.disableStorageTerms(custom);
        uint256 payeeBefore = _payeeFunds(currency);

        // Two 16-leaf pieces store almost nothing, so the rate is the dataset fee alone.
        _addPieces(id, 0, 2, 4);
        info = pdpServiceWithPayments.getDataSet(id);
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 500_000 - 12_370, "12,345 + 11 + 2 x 7 charged");
        assertEq(rail.lockupFixed, 500_000 - 12_370);
        assertEq(rail.paymentRate, 864_000 / EPOCHS_PER_MONTH);
        assertEq(_payeeFunds(currency) - payeeBefore, _afterNetworkFee(12_370));

        _scheduleRemoval(id);
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 13);
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 500_000 - 12_370, "no replenishment");

        payeeBefore = _payeeFunds(currency);
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(id, abi.encode(FAKE_SIGNATURE));
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(_payeeFunds(currency) - payeeBefore, _afterNetworkFee(13 + 17), "removal and terminate fees");
    }

    function testLargeCreateFeeIsCoveredBySeededReserve() public {
        IERC20 currency = IERC20(address(token));
        bytes32 custom = _registerV2(address(currency), 6, 2_500_000, _fees(0, 600_000, 0, 0, 0, 0));
        uint256 id = _create(_payload(custom, 1, PAYER_KEY, true, false));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 600_000);
        assertEq(info.lifecycleReserveBalance, 1_100_000, "seeded at target plus the create fee");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 1_100_000);
        uint256 payeeBefore = _payeeFunds(currency);

        _addPieces(id, 0, 1, 4);
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 500_000, "create fee paid from the seeded reserve");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 500_000);
        assertEq(_payeeFunds(currency) - payeeBefore, _afterNetworkFee(600_000));

        // A create fee the payer cannot fund reverts at creation.
        bytes32 unaffordable = _registerV2(address(currency), 6, 2_500_000, _fees(0, 150e6, 0, 0, 0, 0));
        vm.prank(payer);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, 1_000e6, 1_000e6, 86400);
        (,, uint256 available,) = payments.getAccountInfoIfSettled(currency, payer);
        // Client data set IDs and add-pieces nonces share one namespace; the first data set used 1 and 2.
        bytes memory payload = _payload(unaffordable, 3, PAYER_KEY, true, false);
        vm.expectRevert(abi.encodeWithSelector(Errors.InsufficientLockupFunds.selector, payer, 150_500_000, available));
        _create(payload);
    }

    function testPayerExitsEmptyDataSetWithLargeCreateFee() public {
        IERC20 currency = IERC20(address(token));
        // 480,000 leaves the 500,000 reserve below the 25,000 replenish threshold once paid.
        bytes32 custom = _registerV2(address(currency), 6, 2_500_000, _fees(0, 480_000, 0, 0, 0, 0));
        vm.prank(payer);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, 0, 500_000, 86400);
        bytes memory payload = _payload(custom, 1, PAYER_KEY, true, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientLockupAllowance.selector, payer, address(pdpServiceWithPayments), 500_000, 0, 980_000
            )
        );
        _create(payload);

        // Approve exactly what creation checks. Terminating without consent then pays the create fee from the
        // seeded reserve and needs no further lockup.
        vm.prank(payer);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, 0, 980_000, 86400);
        uint256 id = _create(payload);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.lifecycleReserveBalance, 980_000);
        uint256 payeeBefore = _payeeFunds(currency);
        vm.prank(payer);
        pdpServiceWithPayments.terminateService(id);
        info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, 500_000);
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, 500_000, "no replenishment");
        assertEq(_payeeFunds(currency) - payeeBefore, _afterNetworkFee(480_000));
    }

    function testDefaultSizedCreateFeeSeedsTheTarget() public {
        IERC20 currency = IERC20(address(token));
        // 475,000 plus the 25,000 threshold equals the 500,000 target, so no extra reserve is seeded.
        bytes32 custom = _registerV2(address(currency), 6, 2_500_000, _fees(0, 475_000, 0, 0, 0, 0));
        uint256 id = _create(_payload(custom, 1, PAYER_KEY, true, false));
        assertEq(pdpServiceWithPayments.getDataSet(id).lifecycleReserveBalance, 500_000);
    }

    function testCustomDatasetFeeSetsCreationHeadroom() public {
        IERC20 currency = IERC20(address(mockUSDFC));
        uint96 datasetFee = uint96(10 * DATASET_FEE_PER_MONTH);
        bytes32 custom = _registerV2(address(currency), 18, 2.5e18, _fees(datasetFee, 0, 0, 0, 0, 0));
        bytes memory payload = _payload(custom, 1, PAYER_KEY, true, false);

        // A rate allowance sized for the default dataset fee is not enough.
        uint256 defaultRate = DATASET_FEE_PER_MONTH / EPOCHS_PER_MONTH;
        vm.prank(payer);
        payments.setOperatorApproval(currency, address(pdpServiceWithPayments), true, defaultRate, 100e18, 86400);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientRateAllowance.selector,
                payer,
                address(pdpServiceWithPayments),
                defaultRate,
                0,
                datasetFee / EPOCHS_PER_MONTH
            )
        );
        _create(payload);

        // Nor is a lockup allowance sized for the default dataset fee.
        uint256 defaultLockup = DATASET_FEE_PER_MONTH * DEFAULT_LOCKUP_PERIOD / EPOCHS_PER_MONTH + 0.5e18;
        uint256 requiredLockup = uint256(datasetFee) * DEFAULT_LOCKUP_PERIOD / EPOCHS_PER_MONTH + 0.5e18;
        vm.prank(payer);
        payments.setOperatorApproval(
            currency, address(pdpServiceWithPayments), true, datasetFee / EPOCHS_PER_MONTH, defaultLockup, 86400
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientLockupAllowance.selector,
                payer,
                address(pdpServiceWithPayments),
                defaultLockup,
                0,
                requiredLockup
            )
        );
        _create(payload);

        vm.prank(payer);
        payments.setOperatorApproval(
            currency, address(pdpServiceWithPayments), true, datasetFee / EPOCHS_PER_MONTH, requiredLockup, 86400
        );
        _create(payload);
    }

    function testPendingFeeAboveUint96Reverts() public {
        IERC20 currency = IERC20(address(token));
        uint96 perPiece = type(uint96).max / 2 + 1;
        bytes32 custom = _registerV2(address(currency), 6, 2_500_000, _fees(0, 0, 0, perPiece, 0, 0));
        uint256 id = _create(_payload(custom, 1, PAYER_KEY, true, false));
        Cids.Cid[] memory pieces = new Cids.Cid[](2);
        pieces[0] = Cids.CommPv2FromDigest(0, 4, keccak256("first"));
        pieces[1] = Cids.CommPv2FromDigest(0, 4, keccak256("second"));
        string[] memory empty = new string[](0);
        makeSignaturePass(payer);
        vm.expectRevert(bytes(""));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), id, 0, pieces, 2, FAKE_SIGNATURE, empty, empty
        );
    }

    function testTwoDecimalCustomFeesAreNotDivided() public {
        CreationTwoDecimalToken lowPrecisionToken = new CreationTwoDecimalToken();
        IERC20 currency = IERC20(address(lowPrecisionToken));
        bytes32 custom = _registerV2(address(currency), 2, 1_000e2, _fees(0, 3, 1, 1, 0, 0));
        _fund(currency, 10_000e2);
        uint256 id = _create(_payload(custom, 1, PAYER_KEY, true, false));
        assertEq(pdpServiceWithPayments.getDataSet(id).pendingOneTimePayments, 3);

        _addPieces(id, 0, 1, 35);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(id);
        assertEq(info.lifecycleReserveBalance, 50 - 3 - 2, "fees charged in whole token units");
        assertEq(
            payments.getRail(info.pdpRailId).paymentRate,
            Math.mulDiv(Cids.leafCountToRawSize(1 << 35), 1_000e2, TIB_IN_BYTES) / EPOCHS_PER_MONTH
        );
    }
}
