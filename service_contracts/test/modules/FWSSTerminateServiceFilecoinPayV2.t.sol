// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {EXTSLOAD} from "@filecoin-pay-v2/lib/Script.sol";
import {NONE} from "@filecoin-pay-v2/lib/Permissions.sol";
import {FWSSDataSetModule} from "../../src/modules/FWSSDataSetModule.sol";
import {Vm} from "forge-std/Test.sol";
import {Cids} from "@pdp/Cids.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {OperatorLibrary} from "@filecoin-pay-v2/lib/Operator.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {RailId, RailIdLibrary, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {Errors} from "../../src/Errors.sol";
import {CHALLENGES_PER_PROOF} from "../../src/lib/FWSSConstants.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DEFAULT_LOCKUP_PERIOD,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TERMINATE_FEE
} from "../../src/lib/PriceListUSDFC.sol";
import {DATA_SET_INFO_SLOT} from "../../src/lib/FilecoinWarmStorageServiceLayout.sol";
import {LibRailsV2} from "../../src/lib/LibRailsV2.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTerms} from "../../src/lib/StorageTerms.sol";
import {FWSSAuthorizationModule} from "../../src/modules/FWSSAuthorizationModule.sol";
import {FWSSFilBeamModule} from "../../src/modules/FWSSFilBeamModule.sol";
import {FWSSProvingModule} from "../../src/modules/FWSSProvingModule.sol";
import {FWSSStorageTermsModule} from "../../src/modules/FWSSStorageTermsModule.sol";
import {afterPayV2Fee} from "../helpers/FilecoinPayV2Fee.sol";
import {FilecoinWarmStorageServiceFixture} from "../helpers/FilecoinWarmStorageServiceFixture.sol";

contract FWSSTerminateServiceFilecoinPayV2Test is FilecoinWarmStorageServiceFixture {
    using RailIdLibrary for StreamState;

    uint8 private constant PIECE_HEIGHT = 30;
    uint256 private constant FUNDED = 10e18;
    uint256 private constant FEES = CREATE_DATA_SET_FEE + ADD_PIECES_BASE_FEE + 4 * ADD_PIECES_PER_PIECE_FEE;

    address private payer;
    bytes32 private termsId;
    uint256 private dataSetId;
    uint256 private pdpRailId;
    uint256 private createdAt;
    uint256 private maxProvingPeriod;
    uint256 private challengeWindow;
    uint256 private leavesPerPiece;
    uint256 private piecesAdded;
    uint256 private addNonce = 1;
    // clientDataSetId and the piece-add nonce share the payer's nonce space
    uint256 private clientDataSetId = 1000;

    function setUp() public override {
        super.setUp();
        payer = makeAddr("v2Payer");
        _fundV2Payer(payer, FUNDED);
        (maxProvingPeriod, challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        leavesPerPiece = Cids.leafCount(0, PIECE_HEIGHT);

        termsId = FWSSStorageTermsModule(address(pdpServiceWithPayments))
            .registerStorageTerms(
                StorageTerms({
                token: address(mockUSDFC),
                tokenDecimals: 18,
                salt: bytes32(0),
                pricePerTiBPerMonth: uint96(STORAGE_PRICE_PER_TIB_PER_MONTH),
                payVersion: PAY_VERSION_FILECOIN_PAY_V2
            })
            );
        dataSetId = _create(false);
        pdpRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        _addPieces(dataSetId, 4);
        createdAt = vm.getBlockNumber();
    }

    function _create(bool cdn) private returns (uint256) {
        string[] memory keys = new string[](cdn ? 1 : 0);
        string[] memory values = new string[](cdn ? 1 : 0);
        if (cdn) {
            keys[0] = "withCDN";
            values[0] = "true";
        }
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        return mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)),
            abi.encode(payer, clientDataSetId++, keys, values, FAKE_SIGNATURE, termsId)
        );
    }

    function _addPieces(uint256 id, uint256 count) private {
        Cids.Cid[] memory pieceData = new Cids.Cid[](count);
        for (uint256 i = 0; i < count; i++) {
            pieceData[i] = Cids.CommPv2FromDigest(0, PIECE_HEIGHT, keccak256(abi.encode(id, piecesAdded + i)));
        }
        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            id,
            piecesAdded,
            pieceData,
            addNonce++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
        piecesAdded += count;
    }

    function _scheduleRemoval() private {
        makeSignaturePass(payer);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, new uint256[](1), address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
    }

    function _terminateByConsent(uint256 id) private {
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(id, abi.encode(FAKE_SIGNATURE));
    }

    function _deadline(uint256 period) private view returns (uint256) {
        return createdAt + (period + 1) * maxProvingPeriod;
    }

    function _startAndProveFirstPeriod() private {
        _nextProvingPeriod(dataSetId, _deadline(0) - challengeWindow / 2, 4 * leavesPerPiece);
        vm.roll(_deadline(0) - challengeWindow / 2);
        vm.prank(address(mockPDPVerifier));
        FWSSProvingModule(address(pdpServiceWithPayments))
            .possessionProven(dataSetId, 4 * leavesPerPiece, 12345, CHALLENGES_PER_PROOF);
    }

    function _startProving() private {
        _nextProvingPeriod(dataSetId, _deadline(0) - challengeWindow / 2, 4 * leavesPerPiece);
    }

    function _prove(uint256 id) private {
        vm.prank(address(mockPDPVerifier));
        FWSSProvingModule(address(pdpServiceWithPayments))
            .possessionProven(id, 4 * leavesPerPiece, 12345, CHALLENGES_PER_PROOF);
    }

    function _settle() private {
        filecoinPayV2.settleRail(
            address(pdpServiceWithPayments),
            payer,
            serviceProvider,
            LibRailsV2.pdpRailNonce(dataSetId),
            uint256(uint160(address(mockUSDFC)))
        );
    }

    function _payerEndsRail(uint256 id) private {
        vm.prank(payer);
        OperatorLibrary.terminateRailBy(
            filecoinPayV2,
            address(pdpServiceWithPayments),
            serviceProvider,
            LibRailsV2.pdpRailNonce(id),
            address(mockUSDFC)
        );
    }

    function _payerTerminatesService() private {
        vm.prank(payer);
        pdpServiceWithPayments.terminateService(dataSetId, "");
    }

    function _withdrawAll() private returns (uint256 amount) {
        amount = _balance(payer);
        vm.prank(payer);
        filecoinPayV2.withdraw(address(mockUSDFC), amount);
    }

    function _railExists(uint256 id) private view returns (bool) {
        return RailIdLibrary.getRail(IExtsload(address(filecoinPayV2)), RailId.wrap(id)).exists();
    }

    function _rail() private view returns (StreamState memory) {
        return RailIdLibrary.getRail(IExtsload(address(filecoinPayV2)), RailId.wrap(pdpRailId));
    }

    function _pdpRateLockup() private view returns (uint256) {
        // relative slot 12 holds pdpRateLockup, which the view does not expose
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(dataSetId, DATA_SET_INFO_SLOT))) + 12);
        return uint256(vm.load(address(pdpServiceWithPayments), slot));
    }

    function _balance(address account) private view returns (uint256) {
        return filecoinPayV2.balanceOf(account, uint256(uint160(address(mockUSDFC))));
    }

    /// @dev What the payee keeps of the creation and add fees; FilecoinPayV2 takes its fee from each payout
    function _feesReceived() private pure returns (uint256) {
        return afterPayV2Fee(CREATE_DATA_SET_FEE) + afterPayV2Fee(ADD_PIECES_BASE_FEE + 4 * ADD_PIECES_PER_PIECE_FEE);
    }

    function _auctionBalance() private view returns (uint256) {
        return _balance(vm.computeCreateAddress(address(filecoinPayV2), 1));
    }

    function _expectPdpCalls(uint64 scripts) private {
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(IExtsload.extsload.selector), 1);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), scripts);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(bytes)"), 0);
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(FilecoinPayV2.settleRail.selector), 0);
        vm.recordLogs();
    }

    function _assertNoV1TerminationEvent() private view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], FWSSProvingModule.PDPPaymentTerminated.selector);
        }
    }

    function testImmediateCloseCallsPayOnceAfterReadingTheRail() public {
        _startAndProveFirstPeriod();
        _expectPdpCalls(1);
        _terminateByConsent(dataSetId);
        _assertNoV1TerminationEvent();
    }

    function testPayerExitCallsPayOnceAfterReadingTheRail() public {
        _expectPdpCalls(1);
        _payerTerminatesService();
        _assertNoV1TerminationEvent();
    }

    function testDirectExitOnlyReadsTheMissingRail() public {
        _payerEndsRail(dataSetId);
        _expectPdpCalls(0);
        _payerTerminatesService();
        _assertNoV1TerminationEvent();
    }

    function testConsentPaysProvenEpochsAndFeeAndRefundsTheRest() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        assertGt(_pdpRateLockup(), 0, "adding pieces locked the rate");
        _startAndProveFirstPeriod();
        // the open period is not proven yet, so its payment goes back to the payer
        vm.roll(_deadline(0) + 100);

        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.ServiceTerminated(payer, dataSetId, pdpRailId, 0, 0);
        _terminateByConsent(dataSetId);

        uint256 earned = (_deadline(0) - createdAt) * rate;
        assertEq(_rail().available, 0, "rail emptied");
        assertEq(_rail().incomingRate, 0, "rail terminated");
        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(earned) + afterPayV2Fee(TERMINATE_FEE),
            "payee paid the proven period and the fee"
        );
        assertEq(
            _balance(payer), FUNDED - FEES - earned - TERMINATE_FEE, "payer gets the lock and the open period back"
        );
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        assertEq(_pdpRateLockup(), 0, "rate lockup cleared");
    }

    function testConsentBeforeProvingChargesOnlyTheFee() public {
        vm.roll(vm.getBlockNumber() + 100);

        _terminateByConsent(dataSetId);

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE));
        assertEq(_balance(payer), FUNDED - FEES - TERMINATE_FEE);
    }

    function testConsentPaysDebtFromTheRateLockAfterTheFee() public {
        vm.startPrank(payer);
        filecoinPayV2.withdraw(address(mockUSDFC), _balance(payer));
        vm.stopPrank();
        uint256 locked = _rail().available;
        vm.roll(vm.getBlockNumber() + 100);

        _terminateByConsent(dataSetId);

        uint256 debt = _rateForLeaves(4 * leavesPerPiece) * 100;
        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE) + afterPayV2Fee(debt));
        assertEq(_balance(payer), locked - TERMINATE_FEE - debt);
    }

    function _giveNotice() private returns (uint256 end) {
        end = vm.getBlockNumber() + DEFAULT_LOCKUP_PERIOD;
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(dataSetId, "");
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, end);
    }

    function _finalize() private {
        vm.prank(address(0x1234));
        pdpServiceWithPayments.terminateService(dataSetId, "");
    }

    function testProviderNoticeReadsTheRailOnceWithoutChangingIt() public {
        _expectPdpCalls(0);
        _giveNotice();
        _assertNoV1TerminationEvent();
    }

    function testProviderFinalizationUsesOneReadAndOneScript() public {
        uint256 end = _giveNotice();
        vm.roll(end);
        _expectPdpCalls(1);
        _finalize();
        _assertNoV1TerminationEvent();
    }

    function testProviderNoticeLateDirectExitClearsLocksOnce() public {
        uint256 end = _giveNotice();
        _payerEndsRail(dataSetId);
        vm.roll(end + 1);
        _finalize();
        assertEq(_pdpRateLockup(), 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, end);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _finalize();
    }

    function testProviderNoticeStopsProofAtDeadlineBeforeOrAfterClose() public {
        _startProving();
        uint256 end = _giveNotice();
        vm.roll(end - maxProvingPeriod / 2);
        _nextProvingPeriod(dataSetId, end, 4 * leavesPerPiece);
        vm.roll(end);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
        _finalize();
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
    }

    function testProviderNoticeDoesNotPayOrExtendAndOnlyFinalizesOnce() public {
        uint256 before = _balance(payer);
        uint256 end = _giveNotice();
        assertEq(_balance(payer), before);
        assertEq(_balance(serviceProvider), _feesReceived());
        assertTrue(_rail().exists());
        vm.roll(end - 1);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(dataSetId);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.CallerNotPayerOrPayee.selector, dataSetId, payer, serviceProvider, address(0x1234)
            )
        );
        _finalize();

        vm.roll(end);
        _finalize();
        assertFalse(_rail().exists());
        assertEq(_balance(payer), FUNDED - FEES);
        assertEq(_balance(serviceProvider), _feesReceived());
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _finalize();
    }

    function testProviderNoticeAllowsProofBeforeEndButNotAtEnd() public {
        _startProving();
        uint256 end = _giveNotice();
        uint256 period = DEFAULT_LOCKUP_PERIOD / maxProvingPeriod - 1;
        assertEq(_deadline(period), end);
        vm.roll(end - maxProvingPeriod / 2);
        _nextProvingPeriod(dataSetId, end - 1, 4 * leavesPerPiece);
        vm.roll(end - 1);
        _prove(dataSetId);
        vm.roll(end);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
        _finalize();
        uint256 earned = maxProvingPeriod * _rateForLeaves(4 * leavesPerPiece);
        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(earned));
        assertEq(_balance(payer), FUNDED - FEES - earned);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
    }

    function testProviderNoticeLateCloseRefundsEvenProvenEpochsBeyondEnd() public {
        _startProving();
        vm.roll(createdAt + maxProvingPeriod - challengeWindow / 2);
        uint256 end = _giveNotice();
        vm.roll(end - maxProvingPeriod / 2);
        _nextProvingPeriod(dataSetId, end - 1, 4 * leavesPerPiece);
        vm.roll(end - 1);
        _prove(dataSetId);
        vm.roll(end + 1);
        _finalize();
        uint256 earned = (maxProvingPeriod - challengeWindow / 2) * _rateForLeaves(4 * leavesPerPiece);
        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(earned));
        assertEq(_balance(payer), FUNDED - FEES - earned);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, end);
    }

    function testProviderNoticeCannotDeleteLiveRailEvenAfterEnd() public {
        uint256 end = _giveNotice();
        vm.roll(end + 1);
        vm.expectRevert(abi.encodeWithSelector(Errors.PaymentRailsNotFinalized.selector, dataSetId, end));
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), dataSetId);
        _finalize();
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testPayerCanLeaveDuringProviderNoticeWithoutAnotherNoticePayment() public {
        uint256 end = _giveNotice();
        vm.roll(end - 1);
        _payerTerminatesService();
        assertEq(_balance(payer), FUNDED - FEES);
        assertEq(_balance(serviceProvider), _feesReceived());
        assertFalse(_rail().exists());
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, end - 1);
    }

    function testDirectPayerExitDuringProviderNoticeStopsProofs() public {
        _startProving();
        _giveNotice();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _payerEndsRail(dataSetId);
        uint256 paid = _balance(serviceProvider);
        _prove(dataSetId);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(_pdpRateLockup(), 0);
        assertEq(_balance(serviceProvider), paid);
    }

    function testProviderNoticeRepricesRemovalsAndRejectsAdditions() public {
        _scheduleRemoval();
        _giveNotice();
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _addPieces(dataSetId, 1);
        _nextProvingPeriod(dataSetId, _deadline(0), 3 * leavesPerPiece);
        assertEq(_rail().incomingRate, _rateForLeaves(3 * leavesPerPiece));
        assertEq(_pdpRateLockup(), _rateForLeaves(3 * leavesPerPiece) * DEFAULT_LOCKUP_PERIOD);
    }

    function testPendingRemovalsDoNotRepriceAtNoticeEnd() public {
        _scheduleRemoval();
        uint256 end = _giveNotice();
        vm.roll(end);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 0);
        _nextProvingPeriod(dataSetId, end + maxProvingPeriod, 3 * leavesPerPiece);
    }

    function testNextProvingPeriodAtNoticeEndClearsLocksAfterDirectExit() public {
        uint256 end = _giveNotice();
        _payerEndsRail(dataSetId);
        vm.roll(end);

        _expectPdpCalls(0);
        _nextProvingPeriod(dataSetId, end + maxProvingPeriod, 4 * leavesPerPiece);
        assertEq(_pdpRateLockup(), 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
    }

    function testNextProvingPeriodAfterNoticeEndRevertsWithoutCallingPay() public {
        uint256 end = _giveNotice();
        vm.roll(end + 1);

        vm.expectCall(address(filecoinPayV2), bytes(""), 0);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentBeyondEndEpoch.selector, dataSetId, end, end + 1));
        _nextProvingPeriod(dataSetId, end + maxProvingPeriod, 4 * leavesPerPiece);
    }

    function testProviderNoticeUnchangedRateAllowsAnUnfundedPayer() public {
        _scheduleRemoval();
        _giveNotice();
        _withdrawAll();
        vm.roll(createdAt + 1);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 0);
        _nextProvingPeriod(dataSetId, _deadline(0), 4 * leavesPerPiece);
    }

    function testProviderNoticeChangedRateStillRequiresFundedSettlement() public {
        _scheduleRemoval();
        _giveNotice();
        _withdrawAll();
        vm.roll(createdAt + 1);
        vm.expectRevert(FilecoinPayV2.Behind.selector);
        _nextProvingPeriod(dataSetId, _deadline(0), 3 * leavesPerPiece);
    }

    function testLateProviderCloseWithEmptyAccountPaysDefaultDebtThroughCloseBlock() public {
        uint256 end = _giveNotice();
        vm.roll(end);
        _settle();
        _withdrawAll();
        vm.roll(end + 100);
        _finalize();
        uint256 debt = _rateForLeaves(4 * leavesPerPiece) * 100;
        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(debt));
        assertEq(_balance(payer), TERMINATE_FEE + _rateForLeaves(4 * leavesPerPiece) * DEFAULT_LOCKUP_PERIOD - debt);
    }

    function testAddAfterTerminationReverts() public {
        _terminateByConsent(dataSetId);

        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _addPieces(dataSetId, 1);
    }

    function testRemovalInTerminationBlockReverts() public {
        _terminateByConsent(dataSetId);

        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _scheduleRemoval();
    }

    function testNextProvingPeriodInTerminationBlockSkipsTheClosedRail() public {
        _startAndProveFirstPeriod();
        _scheduleRemoval();
        _terminateByConsent(dataSetId);

        vm.expectCall(address(filecoinPayV2), bytes(""), 0);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);
    }

    function testDeleteAfterConsentInActivationBlock() public {
        _startProving();
        _terminateByConsent(dataSetId);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testDeleteAfterConsentClearsTheDataSet() public {
        _terminateByConsent(dataSetId);

        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testConsentLeavesCDNRailsAndDeleteWaitsForTheirTermination() public {
        uint256 cdnDataSetId = _create(true);
        _terminateByConsent(cdnDataSetId);

        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertTrue(_railExists(pdpServiceWithPayments.getDataSet(cdnDataSetId).cdnRailId), "CDN rail stays");
        assertTrue(
            _railExists(pdpServiceWithPayments.getDataSet(cdnDataSetId).cacheMissRailId), "cache-miss rail stays"
        );

        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        vm.prank(filBeamController);
        FWSSFilBeamModule(address(pdpServiceWithPayments)).terminateCDNService(cdnDataSetId);
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(IExtsload.extsload.selector), 0);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 1);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpRailId, 0);
    }

    function testAbandonmentReverts() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");
    }

    function testConsentCapsDebtAtTheRemainingLock() public {
        _startProving();
        uint256 withdrawn = _withdrawAll();
        uint256 rateLock = _pdpRateLockup();
        vm.roll(createdAt + DEFAULT_LOCKUP_PERIOD + 1);

        _terminateByConsent(dataSetId);

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE) + afterPayV2Fee(rateLock));
        assertEq(_balance(payer), 0);
        assertEq(withdrawn + _balance(serviceProvider) + _auctionBalance(), FUNDED);
    }

    function testPartialFundingRefundsUnprovenAccrualAndPaysOnlyTheShortfallFromTheLock() public {
        _startProving();
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        uint256 withdrawn = _balance(payer) - 70 * rate;
        vm.prank(payer);
        filecoinPayV2.withdraw(address(mockUSDFC), withdrawn);
        vm.roll(createdAt + 100);

        _terminateByConsent(dataSetId);

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE) + afterPayV2Fee(30 * rate));
        assertEq(withdrawn + _balance(payer), FUNDED - FEES - TERMINATE_FEE - 30 * rate);
    }

    function testConsentPaysHeldPaymentWhosePeriodIsProvenWhenSettlementCannotAdvance() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        uint256 held = (vm.getBlockNumber() - createdAt) * rate;
        _prove(dataSetId);

        // In the same block the close settles no epoch, so FilecoinPayV2 runs no callback to release the held payment.
        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentSettled(
            dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), held, 0, 0
        );
        _terminateByConsent(dataSetId);

        // the close pays the fee and the held payment in one disburse
        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(TERMINATE_FEE + held),
            "payee gets the proven held payment"
        );
        assertEq(_balance(payer), FUNDED - FEES - TERMINATE_FEE - held, "payer gets the lock back");
    }

    function testConsentRefundsHeldPaymentWhosePeriodIsNotProvenWhenSettlementCannotAdvance() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        uint256 held = (vm.getBlockNumber() - createdAt) * rate;

        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentSettled(
            dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), 0, held, 0
        );
        _terminateByConsent(dataSetId);

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE));
        assertEq(_balance(payer), FUNDED - FEES - TERMINATE_FEE);
    }

    function testProofInTerminationBlockReverts() public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _terminateByConsent(dataSetId);

        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
    }

    function testTerminateServiceRecordsARailThePayerEnded() public {
        uint256 reserve = pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance;
        uint256 rateLockup = _pdpRateLockup();
        _payerEndsRail(dataSetId);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, 0, "the payer's terminate leaves FWSS as is");
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, reserve);
        assertEq(_pdpRateLockup(), rateLockup);
        vm.roll(vm.getBlockNumber() + 10);

        vm.prank(payer);
        pdpServiceWithPayments.terminateService(dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        assertEq(_pdpRateLockup(), 0, "rate lockup cleared");

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        pdpServiceWithPayments.terminateService(dataSetId, "");
    }

    function testDirectExitStillRejectsAnUndersizedProof() public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _payerEndsRail(dataSetId);
        vm.expectRevert(
            abi.encodeWithSelector(Errors.InvalidChallengeCount.selector, dataSetId, CHALLENGES_PER_PROOF, 1)
        );
        vm.prank(address(mockPDPVerifier));
        FWSSProvingModule(address(pdpServiceWithPayments)).possessionProven(dataSetId, 4 * leavesPerPiece, 12345, 1);
        _prove(dataSetId);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
    }

    function testDirectExitStillRejectsAProofAfterTheDeadline() public {
        _startProving();
        _payerEndsRail(dataSetId);
        vm.roll(_deadline(0) + 1);
        vm.expectRevert(
            abi.encodeWithSelector(Errors.ProvingPeriodPassed.selector, dataSetId, _deadline(0), vm.getBlockNumber())
        );
        _prove(dataSetId);
    }

    function testProofRecordsARailThePayerEndedAndEarnsNothing() public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _payerEndsRail(dataSetId);
        uint256 payeeBalance = _balance(serviceProvider);

        _prove(dataSetId);

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(_balance(serviceProvider), payeeBalance, "the proof pays nothing");

        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _prove(dataSetId);
    }

    function testNextProvingPeriodRecordsARailThePayerEnded() public {
        _startAndProveFirstPeriod();
        _scheduleRemoval();
        _payerEndsRail(dataSetId);

        vm.expectCall(address(filecoinPayV2), bytes(""), 1);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 0);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        _sweep();
    }

    function testDeleteRecordsARailThePayerEndedAndClearsTheDataSet() public {
        _payerEndsRail(dataSetId);

        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testDeleteOfACDNDataSetWhoseRailThePayerEndedReverts() public {
        uint256 cdnDataSetId = _create(true);
        _payerEndsRail(cdnDataSetId);

        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");
    }

    function testAddAfterThePayerEndedTheRailReverts() public {
        _payerEndsRail(dataSetId);

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        _addPieces(dataSetId, 1);
    }

    function testConsentPaysProvenHeldOnceBeforeSettlingNewEpochs() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        uint256 held = (vm.getBlockNumber() - createdAt) * rate;
        _prove(dataSetId);
        vm.roll(_deadline(1));

        _terminateByConsent(dataSetId);

        uint256 earned = maxProvingPeriod * rate;
        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(TERMINATE_FEE + held) + afterPayV2Fee(earned - held)
        );
        assertEq(_balance(payer), FUNDED - FEES - TERMINATE_FEE - earned);
    }

    function testRemovalAfterThePayerEndedTheRailReverts() public {
        _payerEndsRail(dataSetId);

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        _scheduleRemoval();
    }

    function testPayerAlonePaysNoticeAndProvenEpochsAndRefundsTheRest() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        uint256 notice = _pdpRateLockup();
        assertGt(notice, 0);
        assertEq(notice, rate * DEFAULT_LOCKUP_PERIOD, "notice is a month at the rate");
        _startAndProveFirstPeriod();
        // the open period is not proven yet, so its payment goes back to the payer
        vm.roll(_deadline(0) + 100);

        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.ServiceTerminated(payer, dataSetId, pdpRailId, 0, 0);
        _payerTerminatesService();

        uint256 earned = (_deadline(0) - createdAt) * rate;
        assertFalse(_rail().exists(), "rail terminated");
        assertEq(_rail().available, 0, "rail emptied");
        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(earned) + afterPayV2Fee(notice),
            "payee paid the proven period and the notice"
        );
        assertEq(_balance(payer), FUNDED - FEES - earned - notice, "payer gets the reserve and the open period back");
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        assertEq(_pdpRateLockup(), 0, "rate lockup cleared");
    }

    function testPayerAloneRefundsHeldPaymentWhosePeriodIsNotProven() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        uint256 notice = _pdpRateLockup();
        assertGt(notice, 0);
        assertEq(notice, rate * DEFAULT_LOCKUP_PERIOD, "notice is a month at the rate");
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        uint256 held = (vm.getBlockNumber() - createdAt) * rate;

        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentSettled(
            dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), 0, held, 0
        );
        _payerTerminatesService();

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(notice), "payee gets only the notice");
        assertEq(_balance(payer), FUNDED - FEES - notice, "payer gets the reserve and the held payment back");
    }

    function testPayerAloneBehindPaysNoticeThenDebtFromReserve() public {
        uint256 notice = _pdpRateLockup();
        assertEq(notice, _rateForLeaves(4 * leavesPerPiece) * DEFAULT_LOCKUP_PERIOD, "notice is a month at the rate");
        uint256 withdrawn = _withdrawAll();
        uint256 locked = _rail().available;
        vm.roll(vm.getBlockNumber() + 100);

        _payerTerminatesService();

        uint256 debt = 100 * _rateForLeaves(4 * leavesPerPiece);
        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(notice) + afterPayV2Fee(debt));
        assertEq(_balance(payer), locked - notice - debt);
        assertEq(_balance(payer) + withdrawn + _balance(serviceProvider) + _auctionBalance(), FUNDED);
    }

    function testPayerAloneWithCDNRailsEndsOnlyThePdpRail() public {
        uint256 cdnDataSetId = _create(true);

        vm.prank(payer);
        pdpServiceWithPayments.terminateService(cdnDataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertFalse(_railExists(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpRailId), "PDP rail gone");
        assertTrue(_railExists(pdpServiceWithPayments.getDataSet(cdnDataSetId).cdnRailId), "CDN rail stays");
    }

    function testSweepBeforeExitLeavesProofAndRepricingReadsIntact() public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _sweep();
        _scheduleRemoval();

        // One read for the proof, then one read and one rate change for the new period.
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(IExtsload.extsload.selector), 2);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 1);
        _prove(dataSetId);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);
        assertEq(_pdpRateLockup(), _rateForLeaves(3 * leavesPerPiece) * DEFAULT_LOCKUP_PERIOD);
    }

    function testSweepThenDirectExitInActivationBlock() public {
        _startProving();
        _sweep();
        _payerEndsRail(dataSetId);
        _sweep();
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, createdAt);
        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), createdAt);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testSweepMixedBatchReadsEachPdpRailOnce() public {
        uint256 v1 = createDataSetForClient(serviceProvider, client, new string[](0), new string[](0));
        uint256 live = _create(false);
        uint256 deleted = _create(false);
        uint256 last = _create(true);
        uint256 liveRail = pdpServiceWithPayments.getDataSet(live).pdpRailId;
        uint256 lastRail = pdpServiceWithPayments.getDataSet(last).pdpRailId;
        uint256 cdn = pdpServiceWithPayments.getDataSet(last).cdnRailId;
        _payerEndsRail(dataSetId);
        vm.roll(vm.getBlockNumber() + 10);
        _payerEndsRail(deleted);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), deleted, "");
        _payerEndsRail(last);

        uint256[] memory ids = new uint256[](5);
        ids[0] = dataSetId;
        ids[1] = v1;
        ids[2] = live;
        ids[3] = deleted;
        ids[4] = last;

        bytes memory script =
            abi.encodePacked(uint8(EXTSLOAD), pdpRailId, uint8(EXTSLOAD), liveRail, uint8(EXTSLOAD), lastRail);
        vm.expectCall(address(filecoinPayV2), bytes(""), 1);
        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)", NONE, script), 1);
        vm.recordLogs();
        vm.prank(makeAddr("keeper"));
        pdpServiceWithPayments.sweepTerminatedRails(ids);

        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(_pdpRateLockup(), 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        assertEq(pdpServiceWithPayments.getDataSet(v1).pdpEndEpoch, 0);
        assertEq(pdpServiceWithPayments.getDataSet(live).pdpEndEpoch, 0);
        assertEq(pdpServiceWithPayments.getDataSet(live).lifecycleReserveBalance, TERMINATE_FEE);
        assertEq(pdpServiceWithPayments.getDataSet(deleted).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.getDataSet(last).pdpEndEpoch, vm.getBlockNumber());
        assertEq(pdpServiceWithPayments.getDataSet(last).cdnRailId, cdn);
        assertEq(pdpServiceWithPayments.railToDataSet(lastRail), last);
    }

    function _sweep() private {
        uint256[] memory ids = new uint256[](1);
        ids[0] = dataSetId;
        pdpServiceWithPayments.sweepTerminatedRails(ids);
    }

    function testSweepSkipsEmptyUnknownV1AndAlreadyReconciled() public {
        uint256 v1 = createDataSetForClient(serviceProvider, client, new string[](0), new string[](0));
        _payerEndsRail(dataSetId);
        _sweep();
        vm.roll(createdAt + 1);

        uint256[] memory ids = new uint256[](3);
        ids[0] = dataSetId;
        ids[1] = v1;
        ids[2] = type(uint256).max;
        vm.expectCall(address(filecoinPayV2), bytes(""), 0);
        pdpServiceWithPayments.sweepTerminatedRails(new uint256[](0));
        pdpServiceWithPayments.sweepTerminatedRails(ids);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, createdAt);
    }

    function testSweepRejectsZeroIdBeforeCallingPay() public {
        _expectInvalidSweepIds(new uint256[](1));
    }

    function testSweepRejectsDuplicateIdsBeforeCallingPay() public {
        uint256[] memory ids = new uint256[](2);
        ids[0] = dataSetId;
        ids[1] = dataSetId;
        _expectInvalidSweepIds(ids);
    }

    function testSweepRejectsDescendingIdsBeforeCallingPay() public {
        uint256[] memory ids = new uint256[](2);
        ids[0] = dataSetId + 1;
        ids[1] = dataSetId;
        _expectInvalidSweepIds(ids);
    }

    function _expectInvalidSweepIds(uint256[] memory ids) private {
        vm.expectCall(address(filecoinPayV2), bytes(""), 0);
        vm.expectRevert(FWSSDataSetModule.UnsortedDataSetIds.selector);
        pdpServiceWithPayments.sweepTerminatedRails(ids);
    }

    function testSweepRejectsFailedOrMisalignedReads() public {
        uint256 locked = _pdpRateLockup();
        bytes memory callData =
            abi.encodeWithSignature("executeScript(uint256,bytes)", NONE, abi.encodePacked(uint8(EXTSLOAD), pdpRailId));
        vm.mockCallRevert(address(filecoinPayV2), callData, abi.encodeWithSelector(FilecoinPayV2.Truncated.selector));
        vm.expectRevert(FilecoinPayV2.Truncated.selector);
        _sweep();

        for (uint256 length; length <= 2; length += 2) {
            vm.mockCall(address(filecoinPayV2), callData, abi.encode(new bytes32[](length)));
            vm.expectRevert(abi.encodeWithSelector(FWSSDataSetModule.UnexpectedRailCount.selector, 1, length));
            _sweep();
        }
        assertEq(_pdpRateLockup(), locked);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, 0);
    }

    function testSweepKeepsLiveRailWithZeroRateAndBalance() public {
        vm.store(address(filecoinPayV2), bytes32(pdpRailId), bytes32(createdAt << 88));
        _sweep();
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, TERMINATE_FEE);
    }

    function testSweepLeavesLiveNoticeForFinalization() public {
        uint256 end = _giveNotice();
        uint256 locked = _pdpRateLockup();
        for (uint256 epoch = end - 1; epoch <= end + 1; ++epoch) {
            vm.roll(epoch);
            _sweep();
            assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, end);
            assertEq(_pdpRateLockup(), locked);
            assertTrue(_railExists(pdpRailId));
        }
        _finalize();
        _sweep();
        assertFalse(_railExists(pdpRailId));
    }

    function testFuzzSweepOnlyShortensNoticeAfterDirectExit(uint256 delay, bool sameBlock) public {
        uint256 end = _giveNotice();
        uint256 detected = end - 1 + bound(delay, 0, 2);
        if (sameBlock) vm.roll(detected);
        _payerEndsRail(dataSetId);
        vm.roll(detected);
        _sweep();

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, detected < end ? detected : end);
        assertEq(_pdpRateLockup(), 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        _finalize();
    }

    function testSweepDoesNotAllowDeletionWithLiveCDNRails() public {
        uint256 id = _create(true);
        _payerEndsRail(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        pdpServiceWithPayments.sweepTerminatedRails(ids);

        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), id, "");
        assertTrue(_railExists(pdpServiceWithPayments.getDataSet(id).cdnRailId));
        assertTrue(_railExists(pdpServiceWithPayments.getDataSet(id).cacheMissRailId));
    }

    function testSweepBeforePeriodSkipsRepricingAfterRemoval() public {
        _startAndProveFirstPeriod();
        _scheduleRemoval();
        _payerEndsRail(dataSetId);
        _sweep();

        // pieceRemovalsPending sits above the two uint96 balances.
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(dataSetId, DATA_SET_INFO_SLOT))) + 10);
        assertEq(uint256(vm.load(address(pdpServiceWithPayments), slot)) >> 192, 1);
        vm.expectCall(address(filecoinPayV2), bytes(""), 0);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);
        assertEq(uint256(vm.load(address(pdpServiceWithPayments), slot)) >> 192, 0);
        assertEq(_pdpRateLockup(), 0);
    }

    function testFuzzSweepNeverPaysAgain(bool proven, uint8 fundedEpochs, uint8 elapsed) public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        if (proven) _prove(dataSetId);

        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        uint256 heldAndLocked = _rail().available;
        uint256 withdrawn = _balance(payer) - fundedEpochs * rate;
        vm.prank(payer);
        filecoinPayV2.withdraw(address(mockUSDFC), withdrawn);
        vm.roll(vm.getBlockNumber() + elapsed);
        uint256 earned = (elapsed < fundedEpochs ? elapsed : fundedEpochs) * rate;
        uint256 net = afterPayV2Fee(heldAndLocked) + afterPayV2Fee(earned);
        uint256 feesBefore = _auctionBalance();
        _payerEndsRail(dataSetId);

        for (uint256 i; i <= 2; ++i) {
            if (i != 0) _sweep();
            assertEq(_balance(payer), fundedEpochs * rate - earned);
            assertEq(_balance(serviceProvider), _feesReceived() + net);
            assertEq(_auctionBalance(), feesBefore + heldAndLocked + earned - net);
        }
        assertEq(_pdpRateLockup(), 0);
    }
}
