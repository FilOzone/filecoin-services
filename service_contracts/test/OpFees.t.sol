// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.20;

import {FilecoinWarmStorageServiceFixture} from "./helpers/FilecoinWarmStorageServiceFixture.sol";
import {stdError} from "forge-std/StdError.sol";
import {Cids} from "@pdp/Cids.sol";
import {IFilecoinWarmStorageService} from "../src/interfaces/IFilecoinWarmStorageService.sol";
import {DataSetInfoView} from "../src/lib/FWSSViewTypes.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {Errors} from "../src/Errors.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DATASET_FEE_PER_MONTH,
    EPOCHS_PER_MONTH,
    LIFECYCLE_RESERVE_TARGET,
    REPLENISH_THRESHOLD,
    SCHEDULE_PIECE_REMOVALS_FEE,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TIB_IN_BYTES,
    TERMINATE_FEE
} from "../src/lib/PriceListUSDFC.sol";

contract OpFeesTest is FilecoinWarmStorageServiceFixture {
    uint256 constant PIECE_HEIGHT = 4;
    uint256 constant PIECE_LEAVES = 1 << PIECE_HEIGHT;
    // Minimum N such that pending = CREATE_DATA_SET_FEE + ADD_PIECES_BASE_FEE + N * ADD_PIECES_PER_PIECE_FEE
    // satisfies LIFECYCLE_RESERVE_TARGET < pending + REPLENISH_THRESHOLD, i.e. triggers replenishment.
    uint256 constant REPLENISH_BATCH =
        (LIFECYCLE_RESERVE_TARGET - REPLENISH_THRESHOLD - CREATE_DATA_SET_FEE - ADD_PIECES_BASE_FEE)
            / ADD_PIECES_PER_PIECE_FEE + 1;
    // Current upstream ceiling from PDPVerifier's PiecesAdded event under the FVM event value limit.
    uint256 constant BATCH_CAP = 41;
    // Fee drained by each full-BATCH_CAP addPieces call (CREATE_DATA_SET_FEE only appears in the first call).
    uint256 constant PER_CALL_DRAIN = ADD_PIECES_BASE_FEE + BATCH_CAP * ADD_PIECES_PER_PIECE_FEE;
    // Full-BATCH_CAP calls that flush safely before the reserve crosses the replenishment threshold.
    uint256 constant NUM_SAFE_CALLS =
        (LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - REPLENISH_THRESHOLD) / PER_CALL_DRAIN;
    // Reserve remaining after createDataSet + NUM_SAFE_CALLS batch addPieces (CREATE_DATA_SET_FEE
    // is folded into the first addPieces flush).
    uint256 constant RESERVE_AFTER_SAFE_ADD_CALLS =
        LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - NUM_SAFE_CALLS * PER_CALL_DRAIN;
    // Complete removal+flush cycles that safely drain SCHEDULE_PIECE_REMOVALS_FEE each before the
    // reserve falls below the replenishment threshold for the next scheduling call.
    uint256 constant NUM_SAFE_REMOVAL_CYCLES =
        (RESERVE_AFTER_SAFE_ADD_CALLS - REPLENISH_THRESHOLD) / SCHEDULE_PIECE_REMOVALS_FEE;

    function _buildBatch(uint256 n) internal pure returns (Cids.Cid[] memory pieces) {
        pieces = new Cids.Cid[](n);
        for (uint256 i = 0; i < n; i++) {
            pieces[i] = Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256(abi.encodePacked(i)));
        }
    }

    // Creates a dataset with one piece added and the first proving period initialized.
    // Returns (dataSetId, pdpRailId, leafCount, firstDeadline, maxProvingPeriod).
    // On return: pendingOneTimePayments == 0, lifecycleReserveBalance == LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - ADD_PIECES_BASE_FEE - ADD_PIECES_PER_PIECE_FEE.
    function _createDataSetWithPiece()
        internal
        returns (uint256 dataSetId, uint256 pdpRailId, uint256 leafCount, uint256 firstDeadline, uint256 maxPeriod)
    {
        dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        pdpRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        leafCount = PIECE_LEAVES;

        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256("op-fees-piece"));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments, dataSetId, 0, pieces, nextClientDataSetId++, FAKE_SIGNATURE, keys, values
        );

        uint256 challengeWindow;
        (maxPeriod, challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        firstDeadline = block.number + maxPeriod;
        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, firstDeadline - challengeWindow / 2, leafCount, ""
        );
    }

    // Rolls past currentDeadline, calls nextProvingPeriod, and returns the new deadline.
    function _advanceProvingPeriod(uint256 dataSetId, uint256 currentDeadline, uint256 maxPeriod, uint256 leafCount)
        internal
        returns (uint256 newDeadline)
    {
        vm.roll(currentDeadline + 1);
        newDeadline = currentDeadline + maxPeriod;
        (, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, newDeadline - challengeWindow / 2, leafCount, ""
        );
    }

    // Runs `cycles` rounds of scheduling the removal of pieceIds and advancing the proving period; returns the last deadline.
    function _removeAndAdvance(
        address payer,
        uint256 dataSetId,
        uint256[] memory pieceIds,
        uint256 deadline,
        uint256 maxPeriod,
        uint256 leafCount,
        uint256 cycles
    ) internal returns (uint256) {
        for (uint256 i = 0; i < cycles; i++) {
            makeSignaturePass(payer);
            mockPDPVerifier.piecesScheduledRemove(
                dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
            );
            deadline = _advanceProvingPeriod(dataSetId, deadline, maxPeriod, leafCount);
        }
        return deadline;
    }

    // -------------------------------------------------------------------------

    function test_addPiecesFee_immediateFlush() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 pdpRailId = info.pdpRailId;

        assertEq(info.lifecycleReserveBalance, LIFECYCLE_RESERVE_TARGET);
        assertEq(info.pendingOneTimePayments, CREATE_DATA_SET_FEE, "create dataset fee pending");

        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256("piece0"));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments, dataSetId, 0, pieces, nextClientDataSetId++, FAKE_SIGNATURE, keys, values
        );

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "fees flushed immediately in piecesAdded");
        assertEq(
            info.lifecycleReserveBalance,
            LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - ADD_PIECES_BASE_FEE - ADD_PIECES_PER_PIECE_FEE,
            "reserve decreased by both fees"
        );

        FilecoinPayV1.RailView memory rail = payments.getRail(pdpRailId);
        assertEq(rail.lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors reserve");
    }

    function test_scheduledRemovalFee_deferredThenFlushed() public {
        (uint256 dataSetId, uint256 pdpRailId,, uint256 firstDeadline, uint256 maxPeriod) = _createDataSetWithPiece();

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveBefore = info.lifecycleReserveBalance;

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, SCHEDULE_PIECE_REMOVALS_FEE, "fee pending, not yet flushed");
        assertEq(info.lifecycleReserveBalance, reserveBefore, "reserve unchanged before flush");

        // nextProvingPeriod processes the removal and flushes the fee
        _advanceProvingPeriod(dataSetId, firstDeadline, maxPeriod, 0);

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "fee flushed");
        assertEq(info.lifecycleReserveBalance, reserveBefore - SCHEDULE_PIECE_REMOVALS_FEE, "reserve decreased by fee");

        FilecoinPayV1.RailView memory rail = payments.getRail(pdpRailId);
        assertEq(rail.lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors reserve");
    }

    function test_multipleRemovalFees_accumulate() public {
        (uint256 dataSetId, uint256 pdpRailId, uint256 leafCount, uint256 firstDeadline, uint256 maxPeriod) =
            _createDataSetWithPiece();

        // Add a second piece
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256("piece1"));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments, dataSetId, 1, pieces, nextClientDataSetId++, FAKE_SIGNATURE, keys, values
        );
        leafCount += PIECE_LEAVES;

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveBefore = info.lifecycleReserveBalance;

        // Schedule two separate removal batches
        uint256[] memory ids0 = new uint256[](1);
        ids0[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, ids0, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        uint256[] memory ids1 = new uint256[](1);
        ids1[0] = 1;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, ids1, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 2 * SCHEDULE_PIECE_REMOVALS_FEE, "both fees accumulated");

        _advanceProvingPeriod(dataSetId, firstDeadline, maxPeriod, 0);

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0);
        assertEq(info.lifecycleReserveBalance, reserveBefore - 2 * SCHEDULE_PIECE_REMOVALS_FEE);

        FilecoinPayV1.RailView memory rail = payments.getRail(pdpRailId);
        assertEq(rail.lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors reserve");
    }

    function test_terminateFee_chargedOnConsentCase() public {
        (uint256 dataSetId, uint256 pdpRailId,,,) = _createDataSetWithPiece();

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveBefore = info.lifecycleReserveBalance;
        assertEq(
            reserveBefore,
            LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - ADD_PIECES_BASE_FEE - ADD_PIECES_PER_PIECE_FEE
        );
        assertEq(info.pendingOneTimePayments, 0);

        (, uint256 spFundsBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);

        // Consent case: payer signs off-chain, SP submits with signature in extraData
        makeSignaturePass(client);
        vm.prank(sp1);
        pdpServiceWithPayments.terminateService(dataSetId, abi.encode(FAKE_SIGNATURE));

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "fee flushed at termination");
        assertEq(info.lifecycleReserveBalance, 0, "reserve fully released on immediate termination");
        assertEq(payments.getRail(pdpRailId).lockupFixed, 0, "lockupFixed zeroed after fee deducted");

        uint256 networkFee = (TERMINATE_FEE * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
            / payments.NETWORK_FEE_DENOMINATOR();
        (, uint256 spFundsAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(
            spFundsAfter - spFundsBefore, TERMINATE_FEE - networkFee, "SP received terminate fee net of network fee"
        );
    }

    function test_terminateFee_notChargedOnPayerDirectCall() public {
        (uint256 dataSetId,,,,) = _createDataSetWithPiece();

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveBefore = info.lifecycleReserveBalance;
        (, uint256 spFundsBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(info.pendingOneTimePayments, 0);

        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        assertEq(
            pdpServiceWithPayments.getDataSet(dataSetId).pendingOneTimePayments, 0, "no fee on payer direct termination"
        );

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.lifecycleReserveBalance, reserveBefore, "reserve unchanged without terminate fee");
        (, uint256 spFundsAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(spFundsAfter, spFundsBefore, "SP funds unchanged without terminate fee");
    }

    function test_terminateFee_notChargedOnSpInitiated() public {
        (uint256 dataSetId,,,,) = _createDataSetWithPiece();

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveBefore = info.lifecycleReserveBalance;
        (, uint256 spFundsBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(info.pendingOneTimePayments, 0);

        vm.prank(sp1);
        pdpServiceWithPayments.terminateService(dataSetId);

        assertEq(
            pdpServiceWithPayments.getDataSet(dataSetId).pendingOneTimePayments, 0, "no fee on SP-initiated termination"
        );

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.lifecycleReserveBalance, reserveBefore, "reserve unchanged without terminate fee");
        (, uint256 spFundsAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(spFundsAfter, spFundsBefore, "SP funds unchanged without terminate fee");
    }

    function testFuzz_terminateLegacyRate_flushesPendingFees(bool payerInitiated, bool underfunded) public {
        (uint256 dataSetId, uint256 pdpRailId, uint256 leafCount,,) = _createDataSetWithPiece();
        uint256 monthlyStorage = Cids.leafCountToRawSize(leafCount) * STORAGE_PRICE_PER_TIB_PER_MONTH / TIB_IN_BYTES;
        uint256 legacyRate = monthlyStorage / EPOCHS_PER_MONTH + DATASET_FEE_PER_MONTH / EPOCHS_PER_MONTH;
        assertEq(payments.getRail(pdpRailId).paymentRate, legacyRate + 1, "fixture crosses legacy rounding boundary");

        // Seed the pre-upgrade rate through FilecoinPay so account and allowance accounting stay consistent.
        vm.prank(address(pdpServiceWithPayments));
        payments.modifyRailPayment(pdpRailId, legacyRate, 0);

        uint256[] memory pieceIds = new uint256[](1);
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        uint96 reserveBefore = pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance;
        (, uint256 spFundsBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);

        if (underfunded) {
            (,, uint256 availableFunds,) = payments.getAccountInfoIfSettled(mockUSDFC, client);
            vm.prank(client);
            payments.withdraw(mockUSDFC, availableFunds);
            vm.roll(block.number + 1);
            (uint256 fundedUntilEpoch,,,) = payments.getAccountInfoIfSettled(mockUSDFC, client);
            assertLt(fundedUntilEpoch, block.number, "payer is in arrears");
        }

        vm.prank(payerInitiated ? client : sp1);
        pdpServiceWithPayments.terminateService(dataSetId);

        FilecoinPayV1.RailView memory rail = payments.getRail(pdpRailId);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertGt(rail.endEpoch, 0, "rail terminated");
        assertEq(rail.paymentRate, legacyRate, "termination preserves the pre-upgrade rate");
        assertEq(info.pendingOneTimePayments, 0, "pending removal fee flushed");
        assertEq(info.lifecycleReserveBalance, reserveBefore - SCHEDULE_PIECE_REMOVALS_FEE);
        assertEq(rail.lockupFixed, info.lifecycleReserveBalance, "reserve mirror remains accurate");
        uint256 networkFee =
            (SCHEDULE_PIECE_REMOVALS_FEE * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
                / payments.NETWORK_FEE_DENOMINATOR();
        (, uint256 spFundsAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(spFundsAfter - spFundsBefore, SCHEDULE_PIECE_REMOVALS_FEE - networkFee);
    }

    function test_addPiecesFee_largeBatch_triggersReplenishment() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");

        uint256 added = 0;
        for (uint256 i = 0; i < NUM_SAFE_CALLS; i++) {
            makeSignaturePass(client);
            mockPDPVerifier.addPieces(
                pdpServiceWithPayments,
                dataSetId,
                added,
                _buildBatch(BATCH_CAP),
                nextClientDataSetId++,
                FAKE_SIGNATURE,
                new string[](0),
                new string[](0)
            );
            added += BATCH_CAP;
        }
        // One more call crosses the threshold and triggers replenishment.
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            added,
            _buildBatch(BATCH_CAP),
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "fees flushed");
        assertEq(info.lifecycleReserveBalance, LIFECYCLE_RESERVE_TARGET, "reserve replenished to target");

        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertEq(rail.lockupFixed, LIFECYCLE_RESERVE_TARGET, "lockupFixed reflects replenishment");
    }

    function test_addPiecesFee_largeBatch_revertsInsufficientFunds() public {
        // Client has just enough for safe flushes (lifecycle reserve + 2× dataset fee covers
        // the rate-based lockup from adding pieces) but not enough for replenishment
        // (which needs ≈ LIFECYCLE_RESERVE_TARGET - REPLENISH_THRESHOLD ≈ 0.095 USDFC more).
        address minClient = makeAddr("minClient");
        uint256 minAmount = LIFECYCLE_RESERVE_TARGET + 2 * DATASET_FEE_PER_MONTH;
        require(mockUSDFC.transfer(minClient, minAmount));
        vm.startPrank(minClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), minAmount);
        payments.deposit(mockUSDFC, minClient, minAmount);
        vm.stopPrank();

        string[] memory emptyKeys = new string[](0);
        string[] memory emptyValues = new string[](0);
        bytes memory encodedData = abi.encode(minClient, nextClientDataSetId++, emptyKeys, emptyValues, FAKE_SIGNATURE);
        makeSignaturePass(minClient);
        vm.prank(sp1);
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedData);

        uint256 added = 0;
        for (uint256 i = 0; i < NUM_SAFE_CALLS; i++) {
            makeSignaturePass(minClient);
            mockPDPVerifier.addPieces(
                pdpServiceWithPayments,
                dataSetId,
                added,
                _buildBatch(BATCH_CAP),
                nextClientDataSetId++,
                FAKE_SIGNATURE,
                new string[](0),
                new string[](0)
            );
            added += BATCH_CAP;
        }

        makeSignaturePass(minClient);
        vm.expectRevert("invariant failure: insufficient funds to cover lockup after function execution");
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            added,
            _buildBatch(BATCH_CAP),
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
    }

    // TERMINATE_FEE must flush at termination time even when no piece removals are pending.
    function test_terminateFee_flushedWithoutRemovals() public {
        (uint256 dataSetId, uint256 pdpRailId,,,) = _createDataSetWithPiece();

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint96 reserveAfterAdd = info.lifecycleReserveBalance;
        assertEq(
            reserveAfterAdd,
            LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE - ADD_PIECES_BASE_FEE - ADD_PIECES_PER_PIECE_FEE
        );

        (, uint256 spFundsBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);

        // Consent case: payer signs off-chain, SP submits; no removals scheduled
        makeSignaturePass(client);
        vm.prank(sp1);
        pdpServiceWithPayments.terminateService(dataSetId, abi.encode(FAKE_SIGNATURE));

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "TERMINATE_FEE flushed at termination");
        assertEq(info.lifecycleReserveBalance, 0, "reserve fully released on immediate termination");

        assertEq(payments.getRail(pdpRailId).lockupFixed, 0, "lockupFixed zeroed after fee deducted");

        uint256 networkFee = (TERMINATE_FEE * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
            / payments.NETWORK_FEE_DENOMINATOR();
        (, uint256 spFundsAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, sp1);
        assertEq(
            spFundsAfter - spFundsBefore, TERMINATE_FEE - networkFee, "SP received terminate fee net of network fee"
        );
    }

    // CREATE_DATA_SET_FEE must be collected even when the dataset is terminated before any proving.
    function test_createTerminate_createFeeFlushes() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        uint256 pdpRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, CREATE_DATA_SET_FEE, "create fee pending before termination");
        assertEq(info.lifecycleReserveBalance, LIFECYCLE_RESERVE_TARGET);

        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "create fee flushed at termination");
        assertEq(
            info.lifecycleReserveBalance,
            LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE,
            "reserve decreased by create fee"
        );
        assertEq(payments.getRail(pdpRailId).lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors reserve");
    }

    function test_topUpLifecycleReserve_nonExistentDataSet_reverts() public {
        uint256 nonExistentId = 9999;
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidDataSetId.selector, nonExistentId));
        pdpServiceWithPayments.topUpLifecycleReserve(nonExistentId, 1e18);
    }

    function test_topUpLifecycleReserve_callerNotPayer_reverts() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        address notPayer = makeAddr("notPayer");
        vm.prank(notPayer);
        vm.expectRevert(abi.encodeWithSelector(Errors.CallerNotPayer.selector, dataSetId, client, notPayer));
        pdpServiceWithPayments.topUpLifecycleReserve(dataSetId, 1e18);
    }

    function test_topUpLifecycleReserve_terminated_reverts() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);
        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        pdpServiceWithPayments.topUpLifecycleReserve(dataSetId, 1e18);
    }

    // topUpLifecycleReserve must revert rather than silently wrap around and produce a newBalance
    // smaller than lifecycleReserveBalance.
    function test_topUpLifecycleReserve_overflow_reverts() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        uint96 currentBalance = pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance;
        // amount chosen so uint96(amount) == amount (no truncation) yet currentBalance + amount overflows uint96
        uint256 amount = uint256(type(uint96).max) - currentBalance + 1;
        vm.prank(client);
        vm.expectRevert(stdError.arithmeticError);
        pdpServiceWithPayments.topUpLifecycleReserve(dataSetId, amount);
    }

    // Depleting the reserve prevents addPieces: after NUM_SAFE_CALLS the reserve is too low for
    // replenishment and one more call reverts.
    function test_addPieces_depleted_reserve_reverts() public {
        address minClient = makeAddr("minClient2");
        uint256 minAmount = LIFECYCLE_RESERVE_TARGET + 2 * DATASET_FEE_PER_MONTH;
        require(mockUSDFC.transfer(minClient, minAmount));
        vm.startPrank(minClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), minAmount);
        payments.deposit(mockUSDFC, minClient, minAmount);
        vm.stopPrank();

        bytes memory encodedData =
            abi.encode(minClient, nextClientDataSetId++, new string[](0), new string[](0), FAKE_SIGNATURE);
        makeSignaturePass(minClient);
        vm.prank(sp1);
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedData);

        uint256 added = 0;
        for (uint256 i = 0; i < NUM_SAFE_CALLS; i++) {
            makeSignaturePass(minClient);
            mockPDPVerifier.addPieces(
                pdpServiceWithPayments,
                dataSetId,
                added,
                _buildBatch(BATCH_CAP),
                nextClientDataSetId++,
                FAKE_SIGNATURE,
                new string[](0),
                new string[](0)
            );
            added += BATCH_CAP;
        }

        assertLt(
            pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance,
            REPLENISH_THRESHOLD + PER_CALL_DRAIN,
            "reserve is now below the replenishment trigger for one more batch"
        );

        makeSignaturePass(minClient);
        vm.expectRevert("invariant failure: insufficient funds to cover lockup after function execution");
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            added,
            _buildBatch(BATCH_CAP),
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
    }

    // With reserve exhausted, piecesScheduledRemove fails at scheduling time (approach 2: replenish
    // at the operation, not at flush). nextProvingPeriod still succeeds and pays out whatever
    // fees were already accumulated from the last successful scheduling call.
    function test_schedulePieceRemoval_depleted_reserve_reverts_remainingPaid() public {
        address minClient = makeAddr("minClient3");
        uint256 minAmount = LIFECYCLE_RESERVE_TARGET + 2 * DATASET_FEE_PER_MONTH;
        require(mockUSDFC.transfer(minClient, minAmount));
        vm.startPrank(minClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), minAmount);
        payments.deposit(mockUSDFC, minClient, minAmount);
        vm.stopPrank();

        bytes memory encodedData =
            abi.encode(minClient, nextClientDataSetId++, new string[](0), new string[](0), FAKE_SIGNATURE);
        makeSignaturePass(minClient);
        vm.prank(sp1);
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedData);

        // Drain reserve via NUM_SAFE_CALLS batch addPieces.
        uint256 added = 0;
        for (uint256 i = 0; i < NUM_SAFE_CALLS; i++) {
            makeSignaturePass(minClient);
            mockPDPVerifier.addPieces(
                pdpServiceWithPayments,
                dataSetId,
                added,
                _buildBatch(BATCH_CAP),
                nextClientDataSetId++,
                FAKE_SIGNATURE,
                new string[](0),
                new string[](0)
            );
            added += BATCH_CAP;
        }

        // Initialize proving (pending=0, no drain).
        (uint256 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 leafCount = added * PIECE_LEAVES;
        uint256 deadline = block.number + maxPeriod;
        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, deadline - challengeWindow / 2, leafCount, ""
        );

        // NUM_SAFE_REMOVAL_CYCLES - 1 complete removal+flush cycles each safely drain the fee.
        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        deadline = _removeAndAdvance(
            minClient, dataSetId, pieceIds, deadline, maxPeriod, leafCount, NUM_SAFE_REMOVAL_CYCLES - 1
        );

        // One final removal succeeds — reserve still covers it without replenishment.
        makeSignaturePass(minClient);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        // With the unflushed fee in pending, the next removal would push accumulated pending
        // above the replenishment threshold and the payer cannot fund the top-up.
        assertLt(
            pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance,
            2 * SCHEDULE_PIECE_REMOVALS_FEE + REPLENISH_THRESHOLD,
            "reserve below trigger for next removal given unflushed pending"
        );
        makeSignaturePass(minClient);
        vm.expectRevert("invariant failure: insufficient funds to cover lockup after function execution");
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        // nextProvingPeriod still succeeds and pays the fee from the last successful removal.
        uint256 pdpRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        uint96 reserveBefore = pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance;
        deadline = _advanceProvingPeriod(dataSetId, deadline, maxPeriod, leafCount);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "pending flushed");
        assertEq(info.lifecycleReserveBalance, reserveBefore - SCHEDULE_PIECE_REMOVALS_FEE, "fee paid in full");
        assertEq(payments.getRail(pdpRailId).lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors reserve");
    }

    // Post-termination replenishment is disabled; try exhausting the lifecycleReserveBalance and verify that the one time payment succeeds.
    function test_nextProvingPeriod_postTermination_withExhaustedReserve() public {
        (uint256 dataSetId,, uint256 leafCount, uint256 firstDeadline, uint256 maxPeriod) = _createDataSetWithPiece();
        (, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();

        // Roll 1 block so the next nextProvingPeriod call clears the "already called this period" guard.
        vm.roll(vm.getBlockNumber() + 1);

        // Standard termination: reserve preserved, pdpEndEpoch set to a future epoch.
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        uint96 reserveBalance = pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance;
        assertGt(reserveBalance, 0);

        // Schedule enough removals to push pending above the reserve.
        // replenishReserveIfNeeded is a no-op because pdpEndEpoch != 0.
        uint256 removalsNeeded = uint256(reserveBalance) / SCHEDULE_PIECE_REMOVALS_FEE + 1;
        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        for (uint256 i = 0; i < removalsNeeded; i++) {
            makeSignaturePass(client);
            mockPDPVerifier.piecesScheduledRemove(
                dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
            );
        }
        assertGt(
            pdpServiceWithPayments.getDataSet(dataSetId).pendingOneTimePayments,
            reserveBalance,
            "pending exceeds reserve"
        );

        // nextProvingPeriod should flush pending and clamp lifecycleReserveBalance to 0.
        uint256 nextDeadline = firstDeadline + maxPeriod;
        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, nextDeadline - challengeWindow / 2, leafCount, ""
        );

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pendingOneTimePayments, 0, "pending flushed");
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).lifecycleReserveBalance, 0, "reserve clamped to zero");
    }

    // When amount has bits above the uint96 range set, uint96(amount) silently truncates them;
    // only the lower 96 bits contribute to the balance increase.
    function test_topUpLifecycleReserve_bit97_truncated() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "");
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 pdpRailId = info.pdpRailId;

        uint256 topUp = 1e18;
        // bit 97 is above the uint96 range; uint96(amount) == topUp after truncation
        uint256 amount = (uint256(1) << 97) | topUp;
        uint96 expectedBalance = info.lifecycleReserveBalance + uint96(topUp);

        vm.expectEmit(address(pdpServiceWithPayments));
        emit IFilecoinWarmStorageService.LifecycleReserveToppedUp(dataSetId, topUp, expectedBalance);
        vm.prank(client);
        pdpServiceWithPayments.topUpLifecycleReserve(dataSetId, amount);

        info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.lifecycleReserveBalance, expectedBalance, "upper bits truncated, lower bits applied");
        assertEq(payments.getRail(pdpRailId).lockupFixed, expectedBalance, "lockupFixed mirrors reserve");
    }
}
