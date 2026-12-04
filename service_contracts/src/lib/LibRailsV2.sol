// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {CREATE_RAIL, NONE} from "@filecoin-pay-v2/lib/Permissions.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary, Stream, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {ScriptBuilder, newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {CDNPaymentRailsToppedUp, RailRateUpdated} from "./LibRails.sol";
import {LibProving} from "./LibProving.sol";
import {LibStorageTerms} from "./LibStorageTerms.sol";
import {StoragePricing} from "./StoragePricing.sol";
import {
    CREATE_DATA_SET_FEE,
    DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
    DEFAULT_CDN_LOCKUP_AMOUNT,
    DEFAULT_LOCKUP_PERIOD,
    TERMINATE_FEE
} from "./PriceListUSDFC.sol";
import {FWSSStorage} from "../storage/FWSSStorage.sol";

/// @title LibRailsV2
/// @notice FilecoinPayV2 rail operations inlined into the FWSS modules.
library LibRailsV2 {
    using RailIdLibrary for Stream;
    using RailIdLibrary for StreamState;

    // Each rail role gets its own nonce, so rails stay distinct when the payee is the FilBeam beneficiary.
    uint64 internal constant CDN_RAIL_NONCE_FLAG = 1 << 62;

    // Transient: the PDP rail exitPdpRail is terminating, which settleRail pays out without proofs
    bytes32 private constant PAYER_EXIT_SLOT = keccak256("filecoin-warm-storage-service.pdp-rail.payer-exit");

    error DataSetIdTooLarge(uint256 dataSetId);
    error RateTooLarge(uint256 rate);

    /// @notice Opens the data set's rails on FilecoinPayV2 in one script, with this contract as their operator,
    /// and pays the creation fee to the payee.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the rail nonces derive from
    /// @param token The currency selected by the data set's storage terms; address(0) is native FIL
    /// @param payer The payer whose FilecoinPayV2 balance funds the rails
    /// @param payee The service provider's payee
    /// @param filBeamBeneficiaryAddress The CDN rail's recipient, or address(0) to open no CDN rails
    /// @param tokenDecimals The selected currency's precision
    /// @return pdpRailId The PDP rail, which settles through FWSS
    /// @return cacheMissRailId The cache-miss rail, or zero without CDN
    /// @return cdnRailId The CDN rail, or zero without CDN
    function createRails(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        address token,
        address payer,
        address payee,
        address filBeamBeneficiaryAddress,
        uint8 tokenDecimals
    ) internal returns (uint256 pdpRailId, uint256 cacheMissRailId, uint256 cdnRailId) {
        require(dataSetId < CDN_RAIL_NONCE_FLAG, DataSetIdTooLarge(dataSetId));
        bool hasCDN = filBeamBeneficiaryAddress != address(0);
        uint64 cacheMissNonce = uint64(dataSetId);
        uint64 pdpNonce = pdpRailNonce(dataSetId);
        uint64 cdnNonce = CDN_RAIL_NONCE_FLAG | cacheMissNonce;

        // The PDP rail keeps only the termination fee locked, the one fee that may come due when the payer has nothing
        // left. The creation fee passes through the rail to the payee. A short payer balance reverts in executeScript.
        uint256 createFee = StoragePricing.scaleAmount(CREATE_DATA_SET_FEE, tokenDecimals);
        uint256 terminateFee = StoragePricing.scaleAmount(TERMINATE_FEE, tokenDecimals);
        uint256 cacheMissLockup;
        uint256 cdnLockup;
        if (hasCDN) {
            cacheMissLockup = StoragePricing.scaleAmount(DEFAULT_CACHE_MISS_LOCKUP_AMOUNT, tokenDecimals);
            cdnLockup = StoragePricing.scaleAmount(DEFAULT_CDN_LOCKUP_AMOUNT, tokenDecimals);
        }

        // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
        ScriptBuilder script = newScript().setToken(token).createRail(payer, payee, pdpNonce)
            .lock(uint128(terminateFee + createFee)).disburse(uint128(createFee));
        if (hasCDN) {
            script = script.createRail(payer, payee, cacheMissNonce).lock(uint128(cacheMissLockup))
                .createRail(payer, filBeamBeneficiaryAddress, cdnNonce).lock(uint128(cdnLockup));
        }
        payments.executeScript(CREATE_RAIL, script.build());

        pdpRailId = railId(payer, payee, token, pdpNonce);
        if (hasCDN) {
            cacheMissRailId = railId(payer, payee, token, cacheMissNonce);
            cdnRailId = railId(payer, filBeamBeneficiaryAddress, token, cdnNonce);
            emit CDNPaymentRailsToppedUp(dataSetId, cdnLockup, cdnLockup, cacheMissLockup, cacheMissLockup);
        }
    }

    /// @notice The nonce of a data set's PDP rail, which settles through the FWSS callback
    /// @param dataSetId The data set the rail pays for
    /// @return The rail nonce with FLAG_CALLBACK set
    function pdpRailNonce(uint256 dataSetId) internal pure returns (uint64) {
        return FLAG_CALLBACK | uint64(dataSetId);
    }

    /// @notice Pays a one-time fee from the payer's FilecoinPayV2 balance to the payee through the data set's PDP rail
    /// @dev Lock, disburse and setRail need no grant from the payer, so the script runs with no permissions. The lock
    /// and the disburse cancel out, so the rail's available balance, and the payment it holds, stay as they were.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the PDP rail pays for
    /// @param token The rail's currency; address(0) is native FIL
    /// @param payer The rail's payer
    /// @param payee The rail's recipient
    /// @param fee The amount to pay
    function chargeOnPdpRail(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        address token,
        address payer,
        address payee,
        uint256 fee
    ) internal {
        uint64 nonce = pdpRailNonce(dataSetId);
        // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
        payments.executeScript(
            NONE,
            newScript().setToken(token).setRail(payer, payee, nonce).lock(uint128(fee)).disburse(uint128(fee)).build()
        );
    }

    /// @notice Sets a data set's PDP rail rate, moves the rate lockup with it, and pays a one-time fee to the payee
    /// @dev Lock, unlock, disburse, setRate and setRail need no grant from the payer, so the script runs with no
    /// permissions. setRate settles the rail first, so the new lockup is stored only after the script: the
    /// settleRail callback must still see the lockup the rail holds.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the PDP rail pays for
    /// @param info The data set's record, whose pdpRateLockup tracks the lock
    /// @param newRate The rail's new rate per epoch
    /// @param fee The one-time fee to pay
    function setPdpRate(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        FWSSStorage.DataSetInfo storage info,
        uint256 newRate,
        uint256 fee
    ) internal {
        require(newRate <= type(uint88).max, RateTooLarge(newRate));
        uint256 oldLockup = info.pdpRateLockup;
        uint256 newLockup = rateLockup(newRate);
        // Lock and unlock cancel out, so the script carries only their difference.
        uint256 lockAmount;
        uint256 unlockAmount;
        if (newLockup + fee > oldLockup) {
            lockAmount = newLockup + fee - oldLockup;
        } else {
            unlockAmount = oldLockup - newLockup - fee;
        }
        address token = LibStorageTerms.getRecord(info.storageTermsId).token;
        uint64 nonce = pdpRailNonce(dataSetId);

        // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
        ScriptBuilder script =
            newScript().setToken(token).setRail(info.payer, info.payee, nonce).setRate(uint88(newRate));
        if (unlockAmount != 0) script = script.unlock(uint128(unlockAmount));
        if (lockAmount != 0) script = script.lock(uint128(lockAmount));
        if (fee != 0) script = script.disburse(uint128(fee));
        payments.executeScript(NONE, script.build());
        info.pdpRateLockup = newLockup;

        emit RailRateUpdated(dataSetId, info.pdpRailId, newRate);
    }

    /// @notice Ends a data set's PDP rail at once: pays the proven epochs the payer funded and the termination fee to
    /// the payee, returns the rest of the rail's balance to the payer, and terminates the rail
    /// @dev The caller sets pdpEndEpoch first, so every settleRail callback during the close refunds what it would
    /// hold, and keeps the lifecycle reserve and the rate lockup recorded until the close returns, so the callbacks do
    /// not count them as held payment. Emptying the rail before terminateRail stops it from paying unsettled epochs out
    /// of the lock without proofs.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the PDP rail pays for
    /// @param info The data set's record
    /// @param provenPeriods The data set's proven-period bitmap
    /// @param activationEpoch The data set's proving activation epoch
    /// @param provingPeriod The proving period length in epochs
    /// @param fee The termination fee, at most the rail's lifecycle reserve
    /// @return settledUpTo The rail's settled epoch before terminateRail
    /// @return heldPayout Earlier held payment paid to the payee because its period is proven
    /// @return heldRefund Earlier held payment returned to the payer because its period is not proven
    function closePdpRail(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        FWSSStorage.DataSetInfo storage info,
        mapping(uint256 => uint256) storage provenPeriods,
        uint256 activationEpoch,
        uint256 provingPeriod,
        uint256 fee
    ) internal returns (uint256 settledUpTo, uint256 heldPayout, uint256 heldRefund) {
        address token = LibStorageTerms.getRecord(info.storageTermsId).token;
        address payer = info.payer;
        address payee = info.payee;
        uint64 nonce = pdpRailNonce(dataSetId);
        uint256 tokenId = uint256(uint160(token));
        payments.settleRail(address(this), payer, payee, nonce, tokenId);

        StreamState memory rail =
            RailIdLibrary.getRail(IExtsload(address(payments)), RailId.wrap(railId(payer, payee, token, nonce)));
        uint256 available = rail.available;
        settledUpTo = rail.settledUpTo;

        // A settle that advances no epoch skips the callback, so payment held by an earlier one is still on the rail.
        // It belongs to the period that holds settledUpTo; the rail ends now, so only a proof already in pays it.
        uint256 locked = info.lifecycleReserveBalance + info.pdpRateLockup;
        uint256 held = available > locked ? available - locked : 0;
        if (held != 0) {
            if (LibProving.isEpochProven(provenPeriods, activationEpoch, settledUpTo, provingPeriod)) {
                heldPayout = held;
            } else {
                heldRefund = held;
            }
        }

        uint256 disburseAmount = fee + heldPayout;
        if (disburseAmount > available) disburseAmount = available;
        if (available != 0) {
            // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
            ScriptBuilder script = newScript().setToken(token).setRail(payer, payee, nonce);
            if (disburseAmount != 0) script = script.disburse(uint128(disburseAmount));
            if (available > disburseAmount) script = script.unlock(uint128(available - disburseAmount));
            payments.executeScript(NONE, script.build());
        }

        payments.terminateRail(address(this), payer, payee, nonce, tokenId);
    }

    /// @notice Ends a data set's PDP rail for its payer alone with the payer's own exit on FilecoinPayV2: the payee gets
    /// the rail's whole balance and the payment accrued since the last settlement, proven or not
    /// @dev An operator's terminateRail returns the balance to the payer and settles the accrued payment through
    /// settleRail, so the balance leaves first and settleRail pays the accrued payment out whole while the payer-exit
    /// mark names the rail.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the PDP rail pays for
    /// @param info The data set's record
    function exitPdpRail(FilecoinPayV2 payments, uint256 dataSetId, FWSSStorage.DataSetInfo storage info) internal {
        address token = LibStorageTerms.getRecord(info.storageTermsId).token;
        address payer = info.payer;
        address payee = info.payee;
        uint64 nonce = pdpRailNonce(dataSetId);
        uint256 pdpRailId = info.pdpRailId;

        uint256 available = RailIdLibrary.getRail(IExtsload(address(payments)), RailId.wrap(pdpRailId)).available;
        if (available != 0) {
            payments.executeScript(
                NONE, newScript().setToken(token).setRail(payer, payee, nonce).disburse(uint128(available)).build()
            );
        }

        _setPayerExit(pdpRailId);
        payments.terminateRail(address(this), payer, payee, nonce, uint256(uint160(token)));
        _setPayerExit(0);
    }

    /// @notice Reports whether the payer is ending this rail through FWSS, so settleRail pays out without proofs
    /// @param pdpRailId The PDP rail settleRail arbitrates
    /// @return True while exitPdpRail terminates this rail
    function isPayerExit(uint256 pdpRailId) internal view returns (bool) {
        bytes32 slot = PAYER_EXIT_SLOT;
        uint256 exiting;
        assembly ("memory-safe") {
            exiting := tload(slot)
        }
        return exiting == pdpRailId;
    }

    function _setPayerExit(uint256 pdpRailId) private {
        bytes32 slot = PAYER_EXIT_SLOT;
        assembly ("memory-safe") {
            tstore(slot, pdpRailId)
        }
    }

    /// @notice Records a FilecoinPayV2 data set as ended at this block when its PDP rail is gone, as after the payer
    /// terminated the rail
    /// @dev A missing rail reads as ended only at the FilecoinPayV2 address that created it; an upgrade that points FWSS
    /// at another FilecoinPayV2 must move the rails first. A live rail can hold zero rate and balance, so existence
    /// comes from settledUpTo, which a live rail never resets to zero.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param info The data set's record, for a FilecoinPayV2 PDP rail
    /// @return True when the rail was gone and the record now shows the data set ended
    function reconcileClosedPdpRail(FilecoinPayV2 payments, FWSSStorage.DataSetInfo storage info)
        internal
        returns (bool)
    {
        if (info.pdpEndEpoch != 0) return false;
        if (RailIdLibrary.getRail(IExtsload(address(payments)), RailId.wrap(info.pdpRailId)).exists()) return false;

        endPdpPayment(info);
        return true;
    }

    /// @notice Records a data set's FilecoinPayV2 PDP payment as ended at this block, its rail gone with its balance
    /// @param info The data set's record
    function endPdpPayment(FWSSStorage.DataSetInfo storage info) internal {
        info.lifecycleReserveBalance = 0;
        info.pdpRateLockup = 0;
        info.pdpEndEpoch = block.number;
    }

    /// @notice The lock that backs a PDP rail's rate: DEFAULT_LOCKUP_PERIOD epochs of payment, as FilecoinPayV1 keeps
    /// @param rate The rail's rate per epoch
    /// @return The amount locked on the rail for the rate
    function rateLockup(uint256 rate) internal pure returns (uint256) {
        return rate * DEFAULT_LOCKUP_PERIOD;
    }

    /// @notice Pays FilBeam usage out of the data set's CDN rails in one script, mirroring FilecoinPayV1's
    ///         one-time payments: each amount leaves the rail's locked balance for its recipient.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the rail nonces derive from
    /// @param token The rails' currency; address(0) is native FIL
    /// @param payer The rails' payer
    /// @param payee The cache-miss rail's recipient, the service provider's payee
    /// @param filBeamBeneficiaryAddress The CDN rail's recipient
    /// @param cdnAmount Amount to pay out of the CDN rail
    /// @param cacheMissAmount Amount to pay out of the cache-miss rail
    function settleCDNRails(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        address token,
        address payer,
        address payee,
        address filBeamBeneficiaryAddress,
        uint256 cdnAmount,
        uint256 cacheMissAmount
    ) internal {
        if (cdnAmount == 0 && cacheMissAmount == 0) {
            return;
        }
        ScriptBuilder script = newScript().setToken(token);
        if (cdnAmount > 0) {
            uint64 cdnNonce = CDN_RAIL_NONCE_FLAG | uint64(dataSetId);
            uint128 cdnAmountToDisburse = uint128(cdnAmount);
            script = script.setRail(payer, filBeamBeneficiaryAddress, cdnNonce).disburse(cdnAmountToDisburse);
        }
        if (cacheMissAmount > 0) {
            uint64 cacheMissNonce = uint64(dataSetId);
            uint128 cacheMissAmountToDisburse = uint128(cacheMissAmount);
            script = script.setRail(payer, payee, cacheMissNonce).disburse(cacheMissAmountToDisburse);
        }
        payments.executeScript(NONE, script.build());
    }

    /// @notice Derives the id of a rail this contract operates
    /// @param payer The rail's payer
    /// @param recipient The rail's recipient
    /// @param token The rail's currency; address(0) is native FIL
    /// @param nonce The rail's nonce
    /// @return The FilecoinPayV2 rail id
    function railId(address payer, address recipient, address token, uint64 nonce) internal view returns (uint256) {
        return RailId.unwrap(
            RailIdLibrary.deriveRail(address(this), payer, recipient, uint256(uint160(token)), nonce).getRailId()
        );
    }
}
