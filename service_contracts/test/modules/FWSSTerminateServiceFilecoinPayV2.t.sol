// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {Cids} from "@pdp/Cids.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {IPDPVerifier} from "@pdp/interfaces/IPDPVerifier.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {RailId, RailIdLibrary, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {Errors} from "../../src/Errors.sol";
import {CHALLENGES_PER_PROOF, PDP_INACTIVITY_WINDOW} from "../../src/lib/FWSSConstants.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
    DEFAULT_CDN_LOCKUP_AMOUNT,
    DEFAULT_LOCKUP_PERIOD,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TERMINATE_FEE
} from "../../src/lib/PriceListUSDFC.sol";
import {DATA_SET_INFO_SLOT} from "../../src/lib/FilecoinWarmStorageServiceLayout.sol";
import {DataSetInfoView} from "../../src/lib/FWSSViewTypes.sol";
import {CDNServiceTerminated, DataSetAbandoned} from "../../src/lib/LibRails.sol";
import {LibRailsV2, PDPPaymentSettled} from "../../src/lib/LibRailsV2.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTerms} from "../../src/lib/StorageTerms.sol";
import {FWSSAuthorizationModule} from "../../src/modules/FWSSAuthorizationModule.sol";
import {FWSSDataSetModule} from "../../src/modules/FWSSDataSetModule.sol";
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
        filecoinPayV2.terminateRail(
            address(pdpServiceWithPayments),
            payer,
            serviceProvider,
            LibRailsV2.pdpRailNonce(id),
            uint256(uint160(address(mockUSDFC)))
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

    function _mockLastProvenEpoch(uint256 epoch) private {
        vm.mockCall(
            address(mockPDPVerifier),
            abi.encodeCall(IPDPVerifier.getDataSetLastProvenEpoch, (dataSetId)),
            abi.encode(epoch)
        );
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

    function testConsentPaysProvenEpochsAndFeeAndRefundsTheRest() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        assertGt(_pdpRateLockup(), 0, "adding pieces locked the rate");
        _startAndProveFirstPeriod();
        // the open period is not proven yet, so its payment goes back to the payer
        vm.roll(_deadline(0) + 100);

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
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

    function testConsentPaysNothingForEpochsThePayerDidNotFund() public {
        vm.startPrank(payer);
        filecoinPayV2.withdraw(address(mockUSDFC), _balance(payer));
        vm.stopPrank();
        uint256 locked = _rail().available;
        vm.roll(vm.getBlockNumber() + 100);

        _terminateByConsent(dataSetId);

        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(TERMINATE_FEE),
            "unfunded epochs are not paid from the lock"
        );
        assertEq(_balance(payer), locked - TERMINATE_FEE, "payer gets the lock back");
    }

    function testServiceProviderAloneReverts() public {
        vm.prank(serviceProvider);
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        pdpServiceWithPayments.terminateService(dataSetId, "");

        vm.prank(serviceProvider);
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        pdpServiceWithPayments.terminateService(dataSetId);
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

        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 0);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);
    }

    function testDeleteAfterConsentClearsTheDataSet() public {
        _startProving();
        vm.roll(vm.getBlockNumber() + 1);
        _terminateByConsent(dataSetId);

        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), 0, "proving activation epoch cleared");
    }

    function testConsentLeavesCDNRailsAndDeleteEndsThem() public {
        uint256 cdnDataSetId = _create(true);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(cdnDataSetId);
        _terminateByConsent(cdnDataSetId);

        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertTrue(_railExists(info.cdnRailId), "CDN rail stays");
        assertTrue(_railExists(info.cacheMissRailId), "cache-miss rail stays");

        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        assertFalse(_railExists(info.cdnRailId), "CDN rail ended");
        assertFalse(_railExists(info.cacheMissRailId), "cache-miss rail ended");
        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpRailId, 0);
    }

    function testAbandonmentBeforeProvingReturnsTheLockToThePayer() public {
        vm.roll(vm.getBlockNumber() + 100);

        // without CDN rails the PDP rail is the only one to terminate
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(filecoinPayV2.terminateRail.selector), 1);
        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSDataSetModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit DataSetAbandoned(dataSetId, pdpRailId, 0, 0);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertFalse(_rail().exists(), "rail terminated");
        assertEq(_balance(serviceProvider), _feesReceived(), "the payee forfeits the termination fee");
        assertEq(_balance(payer), FUNDED - FEES, "the payer gets the whole lock back");
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0, "data set cleared");
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0, "rail mapping cleared");
    }

    function testAbandonmentPaysOnlyProvenEpochs() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        _startAndProveFirstPeriod();
        uint256 lastProven = vm.getBlockNumber();
        _mockLastProvenEpoch(lastProven);
        vm.roll(lastProven + PDP_INACTIVITY_WINDOW + 1);

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit DataSetAbandoned(dataSetId, pdpRailId, 0, 0);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        uint256 earned = (_deadline(0) - createdAt) * rate;
        assertFalse(_rail().exists(), "rail terminated");
        assertEq(
            _balance(serviceProvider), _feesReceived() + afterPayV2Fee(earned), "the payee gets the proven period only"
        );
        assertEq(_balance(payer), FUNDED - FEES - earned, "the payer gets the unproven epochs and the lock back");
        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), 0, "proving activation epoch cleared");
    }

    function testAbandonmentRefundsWhatTheCloseWouldHoldWhenTheUnlockLetsSettlementAdvance() public {
        _startProving();
        vm.roll(createdAt + 100);
        _settle();
        uint256 withdrawn = _withdrawAll();
        _mockLastProvenEpoch(createdAt);
        // As in the consent test, but the whole reserve returns too and funds more of the open period 30.
        vm.roll(_deadline(29) + 2500);

        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertFalse(_rail().exists(), "rail terminated");
        assertEq(_balance(serviceProvider), _feesReceived(), "no unproven epoch is paid");
        assertEq(_balance(payer) + withdrawn, FUNDED - FEES, "the payer gets every unproven epoch and the lock back");
    }

    function testAbandonmentAtInactivityWindowBoundaryReverts() public {
        _startAndProveFirstPeriod();
        uint256 lastProven = vm.getBlockNumber();
        _mockLastProvenEpoch(lastProven);
        vm.roll(lastProven + PDP_INACTIVITY_WINDOW);

        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.DataSetNotAbandoned.selector, dataSetId, lastProven + PDP_INACTIVITY_WINDOW, vm.getBlockNumber()
            )
        );
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");
    }

    function testAbandonmentEndsCDNRails() public {
        uint256 cdnDataSetId = _create(true);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(cdnDataSetId);
        uint256 payerBefore = _balance(payer);
        uint256 payeeBefore = _balance(serviceProvider);

        // the PDP rail and both CDN rails, once each
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(filecoinPayV2.terminateRail.selector), 3);
        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit DataSetAbandoned(cdnDataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId);
        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit CDNServiceTerminated(address(mockPDPVerifier), cdnDataSetId, info.cacheMissRailId, info.cdnRailId);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        assertFalse(_railExists(info.cacheMissRailId), "cache-miss rail deleted");
        assertFalse(_railExists(info.cdnRailId), "CDN rail deleted");
        assertEq(
            _balance(payer),
            payerBefore + TERMINATE_FEE + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + DEFAULT_CDN_LOCKUP_AMOUNT,
            "every lock returns to the payer"
        );
        assertEq(_balance(serviceProvider), payeeBefore, "the payee forfeits the termination fee");
    }

    function testAbandonmentEndsCDNRailAfterPayerEndedCacheMissRail() public {
        uint256 cdnDataSetId = _create(true);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(cdnDataSetId);
        address fwss = address(pdpServiceWithPayments);
        uint256 token = uint256(uint160(address(mockUSDFC)));
        vm.prank(payer);
        filecoinPayV2.terminateRail(fwss, payer, serviceProvider, uint64(cdnDataSetId), token);
        uint256 payerBefore = _balance(payer);

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit DataSetAbandoned(cdnDataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        assertFalse(_railExists(info.cdnRailId), "CDN rail deleted");
        assertEq(
            _balance(payer),
            payerBefore + TERMINATE_FEE + DEFAULT_CDN_LOCKUP_AMOUNT,
            "PDP reserve and CDN lock returned"
        );
        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpRailId, 0, "data set cleared");
    }

    function testConsentRefundsWhatTheCloseWouldHoldWhenTheUnlockLetsSettlementAdvance() public {
        _startProving();
        vm.roll(createdAt + 100);
        _settle();
        uint256 withdrawn = _withdrawAll();
        // The unlocked rate lockup funds settlement into the open period 30, short of this block, so terminateRail
        // finds epochs owed. Whatever the callback held there it would pay out as debt.
        vm.roll(_deadline(29) + 300);

        _terminateByConsent(dataSetId);

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(TERMINATE_FEE), "no unproven epoch is paid");
        assertEq(_balance(payer) + withdrawn, FUNDED - FEES - TERMINATE_FEE, "payer gets every unproven epoch back");
        assertEq(_rail().available, 0, "rail emptied");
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
        emit PDPPaymentSettled(dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), held, 0, 0);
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
        emit PDPPaymentSettled(dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), 0, held, 0);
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

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
        vm.prank(payer);
        pdpServiceWithPayments.terminateService(dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0);
        assertEq(_pdpRateLockup(), 0, "rate lockup cleared");

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        pdpServiceWithPayments.terminateService(dataSetId, "");
    }

    function testProofRecordsARailThePayerEndedAndEarnsNothing() public {
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _payerEndsRail(dataSetId);
        uint256 payeeBalance = _balance(serviceProvider);

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSProvingModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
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

        vm.expectCall(address(filecoinPayV2), abi.encodeWithSignature("executeScript(uint256,bytes)"), 0);
        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSProvingModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
        _nextProvingPeriod(dataSetId, _deadline(1) - challengeWindow / 2, 3 * leavesPerPiece);

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpEndEpoch, vm.getBlockNumber());
    }

    function testDeleteRecordsARailThePayerEndedAndClearsTheDataSet() public {
        _payerEndsRail(dataSetId);

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSDataSetModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, "");

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
    }

    function testDeleteOfACDNDataSetWhoseRailThePayerEndedEndsCDNRails() public {
        uint256 cdnDataSetId = _create(true);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(cdnDataSetId);
        _payerEndsRail(cdnDataSetId);
        uint256 payerBefore = _balance(payer);
        uint256 payeeBefore = _balance(serviceProvider);

        // both CDN rails, once each
        vm.expectCall(address(filecoinPayV2), abi.encodePacked(filecoinPayV2.terminateRail.selector), 2);
        vm.expectEmit(true, true, false, true, address(pdpServiceWithPayments));
        emit CDNServiceTerminated(address(mockPDPVerifier), cdnDataSetId, info.cacheMissRailId, info.cdnRailId);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), cdnDataSetId, "");

        assertFalse(_railExists(info.cacheMissRailId), "cache-miss rail deleted");
        assertFalse(_railExists(info.cdnRailId), "CDN rail deleted");
        assertEq(
            _balance(payer),
            payerBefore + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + DEFAULT_CDN_LOCKUP_AMOUNT,
            "CDN locks return to the payer"
        );
        assertEq(_balance(serviceProvider), payeeBefore, "payee gets nothing from the CDN rails");
        assertEq(_balance(filBeamBeneficiary), 0, "FilBeam gets nothing from the CDN rails");
        assertEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).pdpRailId, 0, "data set cleared");
    }

    function testAddAfterThePayerEndedTheRailReverts() public {
        _payerEndsRail(dataSetId);

        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        _addPieces(dataSetId, 1);
    }

    function testConsentPaysProvenHeldPaymentAndRefundsTheRestWhenTheUnlockLetsSettlementAdvance() public {
        uint256 rate = _rateForLeaves(4 * leavesPerPiece);
        _startProving();
        vm.roll(_deadline(0) - challengeWindow / 2);
        _settle();
        uint256 held = (vm.getBlockNumber() - createdAt) * rate;
        _prove(dataSetId);
        uint256 withdrawn = _withdrawAll();
        // The close settles no epoch, so it resolves the held payment of the proven period 0 itself. The unlock then
        // funds settlement through period 0, the faulted periods 1-4 and the open period 5.
        vm.roll(_deadline(5));

        _terminateByConsent(dataSetId);

        uint256 earned = (_deadline(0) - createdAt) * rate;
        // the close disburses the fee with the held payment, and the settlement after the unlock pays the rest of period 0
        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(TERMINATE_FEE + held) + afterPayV2Fee(earned - held),
            "payee gets only the proven period"
        );
        assertEq(_balance(payer) + withdrawn, FUNDED - FEES - TERMINATE_FEE - earned, "payer gets the rest back");
        assertEq(_rail().available, 0, "rail emptied");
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

        vm.expectEmit(true, false, false, true, address(pdpServiceWithPayments));
        emit FWSSAuthorizationModule.PDPPaymentTerminated(dataSetId, vm.getBlockNumber(), pdpRailId);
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
        emit PDPPaymentSettled(dataSetId, pdpRailId, vm.getBlockNumber(), vm.getBlockNumber(), 0, held, 0);
        _payerTerminatesService();

        assertEq(_balance(serviceProvider), _feesReceived() + afterPayV2Fee(notice), "payee gets only the notice");
        assertEq(_balance(payer), FUNDED - FEES - notice, "payer gets the reserve and the held payment back");
    }

    function testPayerAloneBehindPaysTheNoticeButNoUnfundedEpoch() public {
        uint256 notice = _pdpRateLockup();
        assertEq(notice, _rateForLeaves(4 * leavesPerPiece) * DEFAULT_LOCKUP_PERIOD, "notice is a month at the rate");
        uint256 withdrawn = _withdrawAll();
        uint256 locked = _rail().available;
        vm.roll(vm.getBlockNumber() + 100);

        _payerTerminatesService();

        assertEq(
            _balance(serviceProvider),
            _feesReceived() + afterPayV2Fee(notice),
            "unfunded epochs are not paid from the lock"
        );
        assertEq(_balance(payer), locked - notice, "payer gets the reserve back");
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
}
