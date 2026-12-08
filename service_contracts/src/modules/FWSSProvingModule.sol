// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {CHALLENGES_PER_PROOF, NO_PROVING_DEADLINE} from "../lib/FWSSConstants.sol";
import {Errors} from "../Errors.sol";
import {FilecoinPayV1, IValidator} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IRailV2} from "@filecoin-pay-v2/interfaces/IRail.sol";
import {IRailTermination} from "@filecoin-pay-v2/interfaces/IRailTermination.sol";
import {RailId} from "@filecoin-pay-v2/lib/RailId.sol";
import {ScriptBuilder, newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FWSSOwnable} from "../lib/FWSSOwnable.sol";
import {FWSSPDPVerifier} from "../lib/FWSSPDPVerifier.sol";
import {FWSSFilecoinPayV2} from "../lib/FWSSFilecoinPayV2.sol";
import {LibProving} from "../lib/LibProving.sol";
import {LibRailsV2} from "../lib/LibRailsV2.sol";
import {LibServiceLifecycleGuards} from "../lib/LibServiceLifecycleGuards.sol";
import {LibStoragePayments} from "../lib/LibStoragePayments.sol";
import {LibStorageTerms} from "../lib/LibStorageTerms.sol";
import {StorageTermsRecord} from "../lib/StorageTerms.sol";
import {StoragePricing} from "../lib/StoragePricing.sol";
import {FWSSStorage} from "../storage/FWSSStorage.sol";

/// @title FWSSProvingModule
/// @notice Records PDP proofs, advances or configures proving periods, and arbitrates PDP rail payments from them.
contract FWSSProvingModule is
    IValidator,
    IRailV2,
    IRailTermination,
    FWSSStorage,
    FWSSOwnable,
    FWSSPDPVerifier,
    FWSSFilecoinPayV2
{
    using LibRailsV2 for FilecoinPayV2;

    FilecoinPayV1 internal immutable paymentContract;

    /// @notice Configures the immutable dependencies used by this module.
    /// @param _paymentsContractAddress The FilecoinPay contract holding the FWSS rails.
    /// @param _pdpVerifierAddress The PDP verifier authorized to invoke FWSS callbacks.
    /// @param _filecoinPayV2Address The FilecoinPayV2 contract that FWSS rails move to.
    constructor(address _paymentsContractAddress, address _pdpVerifierAddress, address _filecoinPayV2Address)
        FWSSPDPVerifier(_pdpVerifierAddress)
        FWSSFilecoinPayV2(_filecoinPayV2Address)
    {
        require(_paymentsContractAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilecoinPayV1));
        paymentContract = FilecoinPayV1(_paymentsContractAddress);
    }

    event FaultRecord(uint256 indexed dataSetId, uint256 periodsFaulted, uint256 deadline);

    event PDPPaymentTerminated(uint256 indexed dataSetId, uint256 endEpoch, uint256 pdpRailId);

    /// @notice How a FilecoinPayV2 PDP rail settlement over (fromEpoch, toEpoch] was arbitrated
    /// @param held The rail's whole held payment after this settlement
    event PDPPaymentSettled(
        uint256 indexed dataSetId,
        uint256 indexed railId,
        uint256 fromEpoch,
        uint256 toEpoch,
        uint256 payout,
        uint256 refund,
        uint256 held
    );

    uint256 private constant NO_CHALLENGE_SCHEDULED = 0;

    /**
     * @notice Sets new proving period parameters
     * @param _maxProvingPeriod Maximum number of epochs between two consecutive proofs
     * @param _challengeWindowSize Number of epochs for the challenge window
     */
    function configureProvingPeriod(uint64 _maxProvingPeriod, uint256 _challengeWindowSize) external onlyOwner {
        require(_maxProvingPeriod > 0, Errors.MaxProvingPeriodZero());
        require(
            _challengeWindowSize > 0 && _challengeWindowSize < _maxProvingPeriod,
            Errors.InvalidChallengeWindowSize(_maxProvingPeriod, _challengeWindowSize)
        );

        maxProvingPeriod = _maxProvingPeriod;
        challengeWindowSize = _challengeWindowSize;
    }

    // possession proven checks for correct challenge count and reverts if too low
    // it also checks that proofs are not late and emits a fault record if so
    function possessionProven(
        uint256 dataSetId,
        uint256, /*challengedLeafCount*/
        uint256, /*seed*/
        uint256 challengeCount
    )
        external
        onlyPDPVerifier
    {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        if (_isV1Rail(info.pdpRailId)) {
            LibServiceLifecycleGuards.requirePaymentNotBeyondEndEpoch(dataSetId, info.pdpEndEpoch);
        } else {
            // A FilecoinPayV2 rail ends at once, so a proof in its last block would earn nothing.
            require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));

            // The proof succeeds so the repair persists, and earns nothing on a rail that is gone.
            if (_reconcileClosedPdpRail(dataSetId, info)) return;
        }

        if (provenThisPeriod[dataSetId]) {
            revert Errors.ProofAlreadySubmitted(dataSetId);
        }

        uint256 expectedChallengeCount = CHALLENGES_PER_PROOF;
        if (challengeCount < expectedChallengeCount) {
            revert Errors.InvalidChallengeCount(dataSetId, expectedChallengeCount, challengeCount);
        }

        if (provingDeadlines[dataSetId] == NO_PROVING_DEADLINE) {
            revert Errors.ProvingNotStarted(dataSetId);
        }

        // check for proof outside of challenge window
        if (provingDeadlines[dataSetId] < block.number) {
            revert Errors.ProvingPeriodPassed(dataSetId, provingDeadlines[dataSetId], block.number);
        }

        uint256 windowStart = provingDeadlines[dataSetId] - challengeWindowSize;
        if (windowStart > block.number) {
            revert Errors.ChallengeWindowTooEarly(dataSetId, windowStart, block.number);
        }
        provenThisPeriod[dataSetId] = true;
        uint256 currentPeriod = getProvingPeriodForEpoch(dataSetId, block.number);
        provenPeriods[dataSetId][currentPeriod >> 8] |= 1 << (currentPeriod & 255);
    }

    // nextProvingPeriod checks for unsubmitted proof in which case it emits a fault event
    // Additionally it enforces constraints on the update of its state:
    // 1. One update per proving period.
    // 2. Next challenge epoch must fall within the challenge window in the last challengeWindow()
    //    epochs of the proving period.
    //
    // In the payment version, it also updates the payment rate based on the current storage size.
    function nextProvingPeriod(uint256 dataSetId, uint256 challengeEpoch, uint256 leafCount, bytes calldata)
        external
        onlyPDPVerifier
    {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        // A FilecoinPayV2 rail that is gone ends the data set at this block, so _updateRateAfterRemovals skips it.
        if (!_isV1Rail(info.pdpRailId)) _reconcileClosedPdpRail(dataSetId, info);
        LibServiceLifecycleGuards.requirePaymentNotBeyondEndEpoch(dataSetId, info.pdpEndEpoch);

        uint256 activationEpoch = provingActivationEpoch[dataSetId];
        if (provingDeadlines[dataSetId] == NO_PROVING_DEADLINE) {
            uint256 firstDeadline;
            if (activationEpoch == 0) {
                // First activation establishes the lifetime proving-period origin.
                activationEpoch = block.number;
                provingActivationEpoch[dataSetId] = activationEpoch;
                firstDeadline = activationEpoch + maxProvingPeriod;
            } else {
                // Reactivation resumes the original timeline, pinned to the earliest deadline with a full
                // period of headroom, keeping the window one period wide.
                require(
                    challengeEpoch > activationEpoch,
                    Errors.InvalidChallengeEpoch(
                        dataSetId, activationEpoch + 1, activationEpoch + maxProvingPeriod, challengeEpoch
                    )
                );
                uint256 minimumDeadline = block.number + maxProvingPeriod;
                uint256 period = LibProving.provingPeriodForEpoch(activationEpoch, minimumDeadline, maxProvingPeriod);
                firstDeadline = LibProving.calcPeriodDeadline(activationEpoch, period, maxProvingPeriod);
            }

            uint256 minWindow = firstDeadline - challengeWindowSize;
            if (challengeEpoch < minWindow || challengeEpoch > firstDeadline) {
                revert Errors.InvalidChallengeEpoch(dataSetId, minWindow, firstDeadline, challengeEpoch);
            }
            provingDeadlines[dataSetId] = firstDeadline;

            _updateRateAfterRemovals(dataSetId, info, leafCount);

            return;
        }

        // Revert when proving period not yet open
        // Can only get here if calling nextProvingPeriod multiple times within the same proving period
        uint256 prevDeadline = provingDeadlines[dataSetId] - maxProvingPeriod;
        if (block.number <= prevDeadline) {
            revert Errors.NextProvingPeriodAlreadyCalled(dataSetId, prevDeadline, block.number);
        }

        uint256 periodsSkipped;
        // Proving period is open 0 skipped periods
        if (block.number <= provingDeadlines[dataSetId]) {
            periodsSkipped = 0;
        } else {
            // Proving period has closed possibly some skipped periods
            periodsSkipped = (block.number - (provingDeadlines[dataSetId] + 1)) / maxProvingPeriod;
        }

        uint256 nextDeadline;
        // the data set has become empty and provingDeadline is set inactive
        if (challengeEpoch == NO_CHALLENGE_SCHEDULED) {
            nextDeadline = NO_PROVING_DEADLINE;
        } else {
            nextDeadline = provingDeadlines[dataSetId] + maxProvingPeriod * (periodsSkipped + 1);
            uint256 windowStart = nextDeadline - challengeWindowSize;
            uint256 windowEnd = nextDeadline;

            if (challengeEpoch < windowStart || challengeEpoch > windowEnd) {
                revert Errors.InvalidChallengeEpoch(dataSetId, windowStart, windowEnd, challengeEpoch);
            }
        }
        uint256 faultPeriods = periodsSkipped;
        if (!provenThisPeriod[dataSetId]) {
            // include previous unproven period
            faultPeriods += 1;
        }
        if (faultPeriods > 0) {
            emit FaultRecord(dataSetId, faultPeriods, provingDeadlines[dataSetId]);
        }

        provingDeadlines[dataSetId] = nextDeadline;
        provenThisPeriod[dataSetId] = false;

        _updateRateAfterRemovals(dataSetId, info, leafCount);
    }

    /// @notice Sets the PDP rail rate for the leaf count left after piece removals, and on FilecoinPayV1 flushes the
    /// pending one-time fees. Additions already set the rate in piecesAdded.
    /// @param dataSetId The data set advancing to its next proving period.
    /// @param info The data set's stored info.
    /// @param leafCount The data set's leaf count after PDPVerifier dropped the removed pieces.
    function _updateRateAfterRemovals(uint256 dataSetId, DataSetInfo storage info, uint256 leafCount) private {
        bool hadRemovals = _consumePieceRemovals(dataSetId, info);
        bool isV1 = _isV1Rail(info.pdpRailId);
        uint96 pending = isV1 ? info.pendingOneTimePayments : 0;
        // FilecoinPayV2 data sets pay their fees as they arise, so only removals leave the rate to update.
        if (!hadRemovals && pending == 0) return;

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        uint256 newRate = StoragePricing.calculateStorageRate(leafCount, terms);
        if (isV1) {
            LibStoragePayments.updatePaymentRates(
                dataSetId,
                info,
                newRate,
                pending,
                info.lifecycleReserveBalance,
                false,
                terms.tokenDecimals,
                paymentContract
            );
        } else if (info.pdpEndEpoch == 0) {
            // A terminated FilecoinPayV2 rail is gone and has no rate left to update.
            // The rate may already be right, set by a later piecesAdded or kept by rounding. setRate settles first and
            // reverts for a payer who is behind, which an unchanged rate must not do, as on FilecoinPayV1.
            if (LibRailsV2.rateLockup(newRate) == info.pdpRateLockup) return;
            filecoinPayV2.setPdpRate(dataSetId, info, terms.token, newRate, 0);
        }
    }

    /// @notice Reports whether pieces were scheduled for removal since the last proving period, and clears the flag.
    /// @param dataSetId The data set advancing to its next proving period.
    /// @param info The data set's stored info.
    /// @return Whether nextProvingPeriod must refresh the rate for the leaf count after the removals.
    function _consumePieceRemovals(uint256 dataSetId, DataSetInfo storage info) private returns (bool) {
        if (info.pieceRemovalsPending) {
            info.pieceRemovalsPending = false;
            return true;
        }

        // Removals scheduled before the flag existed sit in the legacy queue until the cleanup pops them.
        return scheduledPieceMetadataRemovals[dataSetId].length > 0;
    }

    /**
     * @notice Determines which proving period an epoch belongs to
     * @dev For a given epoch, calculates the period ID based on activation time
     * @param dataSetId The ID of the data set
     * @param epoch The epoch to check
     * @return The period ID this epoch belongs to, or type(uint256).max if before activation
     */
    function getProvingPeriodForEpoch(uint256 dataSetId, uint256 epoch) public view returns (uint256) {
        return LibProving.provingPeriodForEpoch(provingActivationEpoch[dataSetId], epoch, maxProvingPeriod);
    }

    /**
     * @notice Arbitrates payment based on faults in the given epoch range
     * @dev Implements the IValidator interface function
     *
     * @param railId ID of the payment rail
     * @param proposedAmount The originally proposed payment amount
     * @param fromEpoch Starting epoch (exclusive)
     * @param toEpoch Ending epoch (inclusive)
     * @return result The validation result with modified amount and settlement information
     */
    function validatePayment(
        uint256 railId,
        uint256 proposedAmount,
        uint256 fromEpoch,
        uint256 toEpoch,
        uint256 /* rate */
    )
        external
        view
        override
        returns (ValidationResult memory result)
    {
        // Get the data set ID associated with this rail. A zero here means the rail's data set
        // was abandoned and already torn down by dataSetDeleted -- the only way to release its
        // remaining lockup, since the data set no longer exists to arbitrate proving -- or the
        // rail was never one of ours to begin with. Either way, settle in the payer's favor.
        uint256 dataSetId = railToDataSet[railId];
        if (dataSetId == 0) {
            return
                ValidationResult({modifiedAmount: 0, settleUpto: toEpoch, note: "Rail not associated with a data set"});
        }

        // Calculate the total number of epochs in the requested range
        uint256 totalEpochsRequested = toEpoch - fromEpoch;
        require(totalEpochsRequested > 0, Errors.InvalidEpochRange(fromEpoch, toEpoch));

        // No active proving period covers epochs through the activation boundary. Advance
        // settlement with zero payment so FilecoinPay can discharge pre-activation rate
        // segments, including segments recorded before the first nextProvingPeriod call.
        uint256 activationEpoch = provingActivationEpoch[dataSetId];
        if (activationEpoch == 0 || toEpoch <= activationEpoch) {
            return ValidationResult({modifiedAmount: 0, settleUpto: toEpoch, note: "No proving activity"});
        }

        // Count proven epochs up to toEpoch, possibly stopping earlier if unresolved
        (uint256 provenEpochCount, uint256 settleUpTo) =
            _findProvenEpochs(dataSetId, fromEpoch, toEpoch, activationEpoch);

        // If no epochs are proven, no payment is due (but settlement may still advance)
        if (provenEpochCount == 0) {
            return ValidationResult({
                modifiedAmount: 0, settleUpto: settleUpTo, note: "No proven epochs in the requested range"
            });
        }

        // Calculate the modified amount based on proven epochs
        uint256 modifiedAmount = (proposedAmount * provenEpochCount) / totalEpochsRequested;

        return ValidationResult({modifiedAmount: modifiedAmount, settleUpto: settleUpTo, note: ""});
    }

    /**
     * @notice Arbitrates payment based on faults in the settled epoch range of a FilecoinPayV2 rail
     * @dev Implements the IRailV2 callback. Payment for a still open proving period stays on the rail until a later
     * callback.
     *
     * @param railId ID of the FilecoinPayV2 rail
     * @param prevSettledEpoch Starting epoch (exclusive)
     * @param settledUpTo Ending epoch (inclusive)
     * @param prevBalance The rail's available balance before addsBalance: the lifecycle reserve, the rate lockup and
     * the held payment
     * @param addsBalance The payment that accrued over (prevSettledEpoch, settledUpTo]
     * @return script The FilecoinPayV2 script releasing the arbitrated payment
     */
    function settleRail(
        RailId railId,
        uint256 prevSettledEpoch,
        uint256 settledUpTo,
        uint256 prevBalance,
        uint256 addsBalance
    ) external override returns (bytes memory script) {
        require(msg.sender == address(filecoinPayV2), Errors.CallerNotPayments(address(filecoinPayV2), msg.sender));

        uint256 pdpRailId = RailId.unwrap(railId);
        uint256 dataSetId = railToDataSet[pdpRailId];
        // The payer ends the rail through terminateService, which pays the payee as the payer's own exit would.
        if (LibRailsV2.isPayerExit(pdpRailId)) {
            uint256 exitPayout = prevBalance + addsBalance;
            emit PDPPaymentSettled(dataSetId, pdpRailId, prevSettledEpoch, settledUpTo, exitPayout, 0, 0);
            return _settlementScript(0, exitPayout);
        }

        DataSetInfo storage info = dataSetInfo[dataSetId];
        uint256 locked = info.lifecycleReserveBalance + info.pdpRateLockup;
        uint256 heldAmount = prevBalance > locked ? prevBalance - locked : 0;

        uint256 activationEpoch = provingActivationEpoch[dataSetId];
        if (dataSetId == 0 || activationEpoch == 0 || settledUpTo <= activationEpoch) {
            emit PDPPaymentSettled(dataSetId, pdpRailId, prevSettledEpoch, settledUpTo, 0, heldAmount + addsBalance, 0);
            return _settlementScript(heldAmount + addsBalance, 0);
        }

        uint256 payout;
        uint256 refund;
        uint256 stillHeld;
        if (heldAmount != 0) {
            (payout, refund, stillHeld) = _resolveHeld(dataSetId, activationEpoch, prevSettledEpoch, heldAmount);
        }
        if (addsBalance != 0) {
            (uint256 addsPayout, uint256 addsRefund, uint256 addsHeld) =
                _splitByProofs(dataSetId, activationEpoch, prevSettledEpoch, settledUpTo, addsBalance);
            payout += addsPayout;
            refund += addsRefund;
            stillHeld += addsHeld;
        }

        // No proof can arrive for an ended rail, so FWSS refunds what it would hold. Holding it would let
        // terminateRail pay it to the payee as debt without a proof.
        uint256 endEpoch = info.pdpEndEpoch;
        if (stillHeld != 0 && endEpoch != 0 && block.number >= endEpoch) {
            refund += stillHeld;
            stillHeld = 0;
        }

        emit PDPPaymentSettled(dataSetId, pdpRailId, prevSettledEpoch, settledUpTo, payout, refund, stillHeld);
        return _settlementScript(refund, payout);
    }

    /// @dev Resolves the payment held by earlier callbacks. It all belongs to the proving period containing
    /// prevSettledEpoch, so that period alone decides it.
    function _resolveHeld(uint256 dataSetId, uint256 activationEpoch, uint256 prevSettledEpoch, uint256 amount)
        internal
        view
        returns (uint256 payout, uint256 refund, uint256 held)
    {
        if (prevSettledEpoch <= activationEpoch) return (0, amount, 0);
        uint256 provingPeriod = maxProvingPeriod;
        uint256 period = LibProving.provingPeriodForEpoch(activationEpoch, prevSettledEpoch, provingPeriod);
        if (_isPeriodProven(dataSetId, period)) return (amount, 0, 0);
        if (LibProving.calcPeriodDeadline(activationEpoch, period, provingPeriod) < block.number) {
            return (0, amount, 0);
        }
        return (0, 0, amount);
    }

    /// @notice Records the data set as ended when its payer terminates the PDP rail on FilecoinPayV2
    /// @dev FilecoinPayV2 calls it under a fixed gas stipend and ignores its outcome, so it stays cheap; if it fails,
    /// the next possessionProven, nextProvingPeriod, terminateService or dataSetDeleted records the end instead.
    /// @param railId The rail the payer terminated
    function payerTerminatedRail(RailId railId) external override {
        require(msg.sender == address(filecoinPayV2), Errors.CallerNotPayments(address(filecoinPayV2), msg.sender));

        uint256 pdpRailId = RailId.unwrap(railId);
        uint256 dataSetId = railToDataSet[pdpRailId];
        if (dataSetId == 0) return;
        DataSetInfo storage info = dataSetInfo[dataSetId];
        if (info.pdpEndEpoch != 0) return;

        LibRailsV2.endPdpPayment(info);

        emit PDPPaymentTerminated(dataSetId, block.number, pdpRailId);
    }

    /// @dev Marks a FilecoinPayV2 data set ended when its PDP rail is gone, as after the payer terminated it
    function _reconcileClosedPdpRail(uint256 dataSetId, DataSetInfo storage info) private returns (bool) {
        if (!filecoinPayV2.reconcileClosedPdpRail(info)) return false;

        emit PDPPaymentTerminated(dataSetId, block.number, info.pdpRailId);
        return true;
    }

    /// @dev Builds the settlement script last: the builder appends at the free memory pointer, so nothing may allocate
    /// memory between newScript() and build().
    function _settlementScript(uint256 refund, uint256 payout) private pure returns (bytes memory) {
        ScriptBuilder builder = newScript();
        if (refund != 0) builder = builder.unlock(uint128(refund));
        if (payout != 0) builder = builder.disburse(uint128(payout));
        return builder.build();
    }

    function railTerminated(uint256 railId, address terminator, uint256 endEpoch) external override {
        require(msg.sender == address(paymentContract), Errors.CallerNotPayments(address(paymentContract), msg.sender));

        if (terminator != address(this)) {
            revert Errors.ServiceContractMustTerminateRail();
        }

        uint256 dataSetId = railToDataSet[railId];
        require(dataSetId != 0, Errors.DataSetNotFoundForRail(railId));
        DataSetInfo storage info = dataSetInfo[dataSetId];
        if (info.pdpEndEpoch == 0 && railId == info.pdpRailId) {
            info.pdpEndEpoch = endEpoch;
            emit PDPPaymentTerminated(dataSetId, endEpoch, info.pdpRailId);
        }
    }

    /// @dev Counts proven epochs and determines how far settlement can advance.
    ///
    /// Called by validatePayment() and settleRail() to arbitrate how much a provider should be
    /// paid for a given epoch range. Returns two values:
    ///   - provenEpochCount: number of epochs with valid proofs (determines payment)
    ///   - settleUpTo: the epoch up to which settlement can advance (may exceed proven range)
    ///
    /// These are deliberately decoupled: settlement can advance past faulted periods with zero
    /// payment, allowing the rail to eventually be fully settled and finalised even if the
    /// provider missed proofs.
    ///
    /// Iterates through each proving period that overlaps the range (fromEpoch, toEpoch].
    /// Partial periods at the start and end are handled by clamping each period's contribution
    /// to [max(periodStart, fromEpoch), min(toEpoch, deadline)].
    ///
    /// For each period, one of three rules applies:
    ///
    ///   Proven:  Period has a valid proof. Count epochs toward payment, advance settleUpTo.
    ///   Faulted: Deadline has passed with no proof. Advance settleUpTo (zero payment).
    ///   Open:    Deadline has not yet passed. Don't update settleUpTo, blocking settlement
    ///            at wherever the previous period left it. Note: only the last period in
    ///            the range can be open (toEpoch <= block.number guarantees earlier deadlines
    ///            have passed).
    ///
    /// Partial-period requests arise when FilecoinPay settles each rate segment independently
    /// (see _settleWithRateChanges). If the rate changed mid-period (e.g. pieces were added),
    /// toEpoch will fall within a period rather than on a boundary.
    function _findProvenEpochs(uint256 dataSetId, uint256 fromEpoch, uint256 toEpoch, uint256 activationEpoch)
        internal
        view
        returns (uint256 provenEpochCount, uint256 settleUpTo)
    {
        require(toEpoch >= activationEpoch && toEpoch <= block.number, Errors.InvalidEpochRange(fromEpoch, toEpoch));
        if (fromEpoch < activationEpoch) {
            fromEpoch = activationEpoch;
        }
        settleUpTo = fromEpoch;
        uint256 provingPeriod = maxProvingPeriod;
        uint256 startingPeriod = LibProving.provingPeriodForEpoch(activationEpoch, fromEpoch + 1, provingPeriod);
        uint256 endingPeriod = LibProving.provingPeriodForEpoch(activationEpoch, toEpoch, provingPeriod);
        uint256 deadline = LibProving.calcPeriodDeadline(activationEpoch, startingPeriod, provingPeriod);
        for (uint256 period = startingPeriod; period <= endingPeriod; period++) {
            if (_isPeriodProven(dataSetId, period)) {
                uint256 settleStart = Math.max(deadline - provingPeriod, fromEpoch);
                settleUpTo = Math.min(toEpoch, deadline);
                provenEpochCount += settleUpTo - settleStart;
            } else if (deadline < block.number) {
                // Faulted: deadline passed, no proof, advance with zero payment
                settleUpTo = Math.min(toEpoch, deadline);
            } //else { } // Open: deadline hasn't passed, proof may still arrive, block settlement
            deadline += provingPeriod;
        }

        return (provenEpochCount, settleUpTo);
    }

    /// @dev Splits a payment over (fromEpoch, toEpoch] into proven, held (still open period) and refunded epochs.
    /// @param dataSetId The data set whose proofs arbitrate the payment
    /// @param activationEpoch The data set's proving activation epoch
    /// @param fromEpoch Starting epoch (exclusive)
    /// @param toEpoch Ending epoch (inclusive)
    /// @param amount The payment for (fromEpoch, toEpoch], accrued at a single rate
    function _splitByProofs(
        uint256 dataSetId,
        uint256 activationEpoch,
        uint256 fromEpoch,
        uint256 toEpoch,
        uint256 amount
    ) internal view returns (uint256 payout, uint256 refund, uint256 held) {
        (uint256 provenEpochCount, uint256 heldFrom) = _findProvenEpochs(dataSetId, fromEpoch, toEpoch, activationEpoch);
        uint256 totalEpochs = toEpoch - fromEpoch;
        payout = (amount * provenEpochCount) / totalEpochs;
        held = (amount * (toEpoch - heldFrom)) / totalEpochs;
        refund = amount - payout - held;
    }

    function _isPeriodProven(uint256 dataSetId, uint256 periodId) private view returns (bool) {
        return LibProving.isPeriodProven(provenPeriods[dataSetId], periodId);
    }
}
