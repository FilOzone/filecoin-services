// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {MODIFY_RAILS} from "@filecoin-pay-v2/lib/Permissions.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary, Stream, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {ScriptBuilder, newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {Errors} from "../Errors.sol";
import {LibProving} from "./LibProving.sol";
import {RailRateUpdated, CDNServiceTerminated} from "./LibRails.sol";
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

/// @notice CDN rail funds locked on FilecoinPayV2, at creation or on top-up.
/// @param dataSetId The data set whose rails were funded
/// @param cdnAmountAdded Amount locked on the CDN rail
/// @param cacheMissAmountAdded Amount locked on the cache-miss rail
event CDNPaymentRailsToppedUpV2(uint256 indexed dataSetId, uint256 cdnAmountAdded, uint256 cacheMissAmountAdded);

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

/// @title LibRailsV2
/// @notice FilecoinPayV2 rail operations inlined into the FWSS modules.
library LibRailsV2 {
    using RailIdLibrary for Stream;
    using RailIdLibrary for StreamState;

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
        require(dataSetId < FLAG_CALLBACK, DataSetIdTooLarge(dataSetId));
        bool hasCDN = filBeamBeneficiaryAddress != address(0);
        uint64 nonce = uint64(dataSetId);
        uint64 pdpNonce = pdpRailNonce(dataSetId);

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
            script = script.createRail(payer, payee, nonce).lock(uint128(cacheMissLockup))
                .createRail(payer, filBeamBeneficiaryAddress, nonce).lock(uint128(cdnLockup));
        }
        payments.executeScript(MODIFY_RAILS, script.build());

        pdpRailId = railId(payer, payee, token, pdpNonce);
        if (hasCDN) {
            cacheMissRailId = railId(payer, payee, token, nonce);
            cdnRailId = railId(payer, filBeamBeneficiaryAddress, token, nonce);
            emit CDNPaymentRailsToppedUpV2(dataSetId, cdnLockup, cacheMissLockup);
        }
    }

    /// @notice The nonce of a data set's PDP rail, which settles through the FWSS callback
    /// @param dataSetId The data set the rail pays for
    /// @return The rail nonce with FLAG_CALLBACK set
    function pdpRailNonce(uint256 dataSetId) internal pure returns (uint64) {
        return FLAG_CALLBACK | uint64(dataSetId);
    }

    /// @notice Pays a one-time fee from the payer's FilecoinPayV2 balance to the payee through the data set's PDP rail
    /// @dev Lock, disburse and setRail need no grant from the payer; the script runs under MODIFY_RAILS, which
    /// FilecoinPayV2 requires of every rail op. The lock and the disburse cancel out, so the rail's available balance,
    /// and the payment it holds, stay as they were.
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
            MODIFY_RAILS,
            newScript().setToken(token).setRail(payer, payee, nonce).lock(uint128(fee)).disburse(uint128(fee)).build()
        );
    }

    /// @notice Sets a data set's PDP rail rate, moves the rate lockup with it, and pays a one-time fee to the payee
    /// @dev Lock, unlock, disburse, setRate and setRail need no grant from the payer; the script runs under
    /// MODIFY_RAILS, which FilecoinPayV2 requires of every rail op. setRate settles the rail first, so the new lockup
    /// is stored only after the script: the settleRail callback must still see the lockup the rail holds.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the PDP rail pays for
    /// @param info The data set's record, whose pdpRateLockup tracks the lock
    /// @param token The rail's currency; address(0) is native FIL
    /// @param newRate The rail's new rate per epoch
    /// @param fee The one-time fee to pay
    function setPdpRate(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        FWSSStorage.DataSetInfo storage info,
        address token,
        uint256 newRate,
        uint256 fee
    ) internal {
        require(newRate <= type(uint88).max, RateTooLarge(newRate));
        uint256 oldLockup = info.pdpRateLockup;
        uint256 newLockup = rateLockup(newRate);

        // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
        ScriptBuilder script = newScript().setToken(token).setRail(info.payer, info.payee, pdpRailNonce(dataSetId))
            .setRate(uint88(newRate));
        // Lock and unlock cancel out, so the script carries only their difference.
        if (newLockup + fee > oldLockup) {
            script = script.lock(uint128(newLockup + fee - oldLockup));
        } else if (newLockup + fee < oldLockup) {
            script = script.unlock(uint128(oldLockup - newLockup - fee));
        }
        if (fee != 0) script = script.disburse(uint128(fee));
        payments.executeScript(MODIFY_RAILS, script.build());
        info.pdpRateLockup = newLockup;

        emit RailRateUpdated(dataSetId, info.pdpRailId, newRate);
    }

    /// @notice Reads the PDP rail once for both direct payer exit detection and settlement.
    function pdpRail(FilecoinPayV2 payments, FWSSStorage.DataSetInfo storage info)
        internal
        view
        returns (StreamState memory)
    {
        return RailIdLibrary.getRail(IExtsload(address(payments)), RailId.wrap(info.pdpRailId));
    }

    /// @notice Resolves only the payment held from a previous settlement before closing a PDP rail.
    /// @dev Pay skips the callback if settlement cannot advance. Resolve the hold before closing either way.
    function resolveHeldPayment(
        uint256 dataSetId,
        FWSSStorage.DataSetInfo storage info,
        StreamState memory rail,
        mapping(uint256 => uint256) storage provenPeriods,
        uint256 activationEpoch,
        uint256 provingPeriod
    ) internal returns (uint256 payout, uint256 refund) {
        uint256 locked = info.lifecycleReserveBalance + info.pdpRateLockup;
        if (rail.available > locked) {
            uint256 held = rail.available - locked;
            uint256 epoch = rail.settledUpTo;
            if (LibProving.isEpochProven(provenPeriods, activationEpoch, epoch, provingPeriod)) {
                payout = held;
            } else {
                refund = held;
            }
            emit PDPPaymentSettled(dataSetId, info.pdpRailId, epoch, epoch, payout, refund, 0);
        }
    }

    /// @notice Releases earlier held payment and charges the fee or notice before Pay settles and closes the rail.
    /// @dev TERMINATERAIL pays outstanding debt from the remaining lock and refunds the rest.
    function closePdpRail(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        FWSSStorage.DataSetInfo storage info,
        uint256 payout,
        uint256 refund
    ) internal {
        address token = LibStorageTerms.getRecord(info.storageTermsId).token;
        ScriptBuilder script = newScript().setToken(token).setRail(info.payer, info.payee, pdpRailNonce(dataSetId));
        if (payout != 0) script = script.disburse(uint128(payout));
        if (refund != 0) script = script.unlock(uint128(refund));
        payments.executeScript(MODIFY_RAILS, script.terminateRail().build());
    }

    /// @notice Whether FWSS still records either of the PDP rail's locks.
    function hasPdpLocks(FWSSStorage.DataSetInfo storage info) internal view returns (bool) {
        return info.lifecycleReserveBalance != 0 || info.pdpRateLockup != 0;
    }

    /// @notice Clears payment state when the payer already closed the PDP rail.
    /// @dev A live rail can have zero rate and balance, but its settledUpTo is always nonzero.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param info The data set's record, for a FilecoinPayV2 PDP rail
    /// @return True when the rail was gone and the record now shows the data set ended
    function reconcileClosedPdpRail(FilecoinPayV2 payments, FWSSStorage.DataSetInfo storage info)
        internal
        returns (bool)
    {
        if (pdpRail(payments, info).exists()) return false;

        endPdpPayment(info);
        return true;
    }

    /// @notice Clears the local locks after the PDP rail has closed.
    /// @param info The data set's record
    function endPdpPayment(FWSSStorage.DataSetInfo storage info) internal {
        info.lifecycleReserveBalance = 0;
        info.pdpRateLockup = 0;
        recordPdpEnd(info);
    }

    /// @notice An early exit shortens a notice, but a late close never extends it.
    function recordPdpEnd(FWSSStorage.DataSetInfo storage info) internal {
        if (info.pdpEndEpoch == 0 || info.pdpEndEpoch > block.number) info.pdpEndEpoch = block.number;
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
        uint64 nonce = uint64(dataSetId);
        ScriptBuilder script = newScript().setToken(token);
        if (cdnAmount > 0) {
            uint128 cdnAmountToDisburse = uint128(cdnAmount);
            script = script.setRail(payer, filBeamBeneficiaryAddress, nonce).disburse(cdnAmountToDisburse);
        }
        if (cacheMissAmount > 0) {
            uint128 cacheMissAmountToDisburse = uint128(cacheMissAmount);
            script = script.setRail(payer, payee, nonce).disburse(cacheMissAmountToDisburse);
        }
        payments.executeScript(MODIFY_RAILS, script.build());
    }

    /// @notice Locks more of the payer's FilecoinPayV2 balance on the data set's CDN rails in one script, raising the
    ///         FilBeam budgets as FilecoinPayV1's lockupFixed top-up does.
    /// @dev A lock on a terminated rail reverts in FilecoinPayV2 with RailNotCreated.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the rail nonces derive from
    /// @param token The rails' currency; address(0) is native FIL
    /// @param payer The rails' payer, whose FilecoinPayV2 balance funds the top-up
    /// @param payee The cache-miss rail's recipient, the service provider's payee
    /// @param filBeamBeneficiaryAddress The CDN rail's recipient
    /// @param cdnAmountToAdd Amount to lock on the CDN rail
    /// @param cacheMissAmountToAdd Amount to lock on the cache-miss rail
    function topUpCDNRails(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        address token,
        address payer,
        address payee,
        address filBeamBeneficiaryAddress,
        uint256 cdnAmountToAdd,
        uint256 cacheMissAmountToAdd
    ) internal {
        require(
            cdnAmountToAdd <= type(uint128).max && cacheMissAmountToAdd <= type(uint128).max
                && (cdnAmountToAdd != 0 || cacheMissAmountToAdd != 0),
            Errors.InvalidTopUpAmount(dataSetId)
        );
        uint128 cdnLock = uint128(cdnAmountToAdd);
        uint128 cacheMissLock = uint128(cacheMissAmountToAdd);
        uint64 nonce = uint64(dataSetId);

        ScriptBuilder script = newScript().setToken(token);
        if (cdnLock > 0) {
            script = script.setRail(payer, filBeamBeneficiaryAddress, nonce).lock(cdnLock);
        }
        if (cacheMissLock > 0) {
            script = script.setRail(payer, payee, nonce).lock(cacheMissLock);
        }
        payments.executeScript(MODIFY_RAILS, script.build());

        emit CDNPaymentRailsToppedUpV2(dataSetId, cdnLock, cacheMissLock);
    }

    /// @notice Closes all remaining CDN rails in one script and returns their unused locks to the payer.
    /// @dev Skips rails the payer already closed. A failure to close either active rail reverts the entire operation.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param dataSetId The data set the rail nonces derive from
    /// @param token The rails' currency; address(0) is native FIL
    /// @param payer The rails' payer
    /// @param payee The cache-miss rail's recipient, the service provider's payee
    /// @param filBeamBeneficiaryAddress The CDN rail's recipient
    function terminateCDNRails(
        FilecoinPayV2 payments,
        uint256 dataSetId,
        address token,
        address payer,
        address payee,
        address filBeamBeneficiaryAddress
    ) internal {
        uint64 nonce = uint64(dataSetId);
        uint256 cacheMissRailId = railId(payer, payee, token, nonce);
        uint256 cdnRailId = railId(payer, filBeamBeneficiaryAddress, token, nonce);
        (bool cacheMissActive, bool cdnActive) = _getActiveCDNRails(payments, cacheMissRailId, cdnRailId);

        if (cacheMissActive || cdnActive) {
            ScriptBuilder script = newScript().setToken(token);
            if (cacheMissActive) script = script.setRail(payer, payee, nonce).terminateRail();
            if (cdnActive) script = script.setRail(payer, filBeamBeneficiaryAddress, nonce).terminateRail();
            payments.executeScript(MODIFY_RAILS, script.build());
        }

        emit CDNServiceTerminated(msg.sender, dataSetId, cacheMissRailId, cdnRailId);
    }

    /// @notice Reads both CDN rails in one FilecoinPayV2 script to determine which remain open.
    /// @dev FilecoinPayV2 clears the entire stream word on termination.
    /// @param payments The FilecoinPayV2 contract instance
    /// @param cacheMissRailId The cache-miss rail ID
    /// @param cdnRailId The CDN rail ID
    /// @return cacheMissActive Whether the cache-miss rail is open
    /// @return cdnActive Whether the CDN rail is open
    function _getActiveCDNRails(FilecoinPayV2 payments, uint256 cacheMissRailId, uint256 cdnRailId)
        private
        returns (bool cacheMissActive, bool cdnActive)
    {
        ScriptBuilder script = newScript().extsload(bytes32(cacheMissRailId)).extsload(bytes32(cdnRailId));
        bytes32[] memory rails = payments.executeScript(MODIFY_RAILS, script.build());
        return (rails[0] != bytes32(0), rails[1] != bytes32(0));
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
