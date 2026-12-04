// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {CREATE_RAIL, NONE} from "@filecoin-pay-v2/lib/Permissions.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary, Stream} from "@filecoin-pay-v2/lib/RailId.sol";
import {ScriptBuilder, newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {Errors} from "../Errors.sol";
import {CDNPaymentRailsToppedUp} from "./LibRails.sol";
import {StoragePricing} from "./StoragePricing.sol";
import {
    DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
    DEFAULT_CDN_LOCKUP_AMOUNT,
    LIFECYCLE_RESERVE_TARGET
} from "./PriceListUSDFC.sol";

/// @title LibRailsV2
/// @notice FilecoinPayV2 rail operations inlined into the FWSS modules.
library LibRailsV2 {
    using RailIdLibrary for Stream;

    error DataSetIdTooLarge(uint256 dataSetId);

    /// @notice Opens the data set's rails on FilecoinPayV2 in one script, with this contract as their operator.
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
        uint64 pdpNonce = FLAG_CALLBACK | nonce;

        // The lifecycle reserve is a lock on the PDP rail. A payer balance short of the locks reverts in executeScript.
        uint256 lifecycleReserve = StoragePricing.scaleAmount(LIFECYCLE_RESERVE_TARGET, tokenDecimals);
        uint256 cacheMissLockup;
        uint256 cdnLockup;
        if (hasCDN) {
            cacheMissLockup = StoragePricing.scaleAmount(DEFAULT_CACHE_MISS_LOCKUP_AMOUNT, tokenDecimals);
            cdnLockup = StoragePricing.scaleAmount(DEFAULT_CDN_LOCKUP_AMOUNT, tokenDecimals);
        }

        // ScriptBuilder grows at the free-memory pointer, so nothing may allocate between newScript() and build().
        ScriptBuilder script =
            newScript().setToken(token).createRail(payer, payee, pdpNonce).lock(uint128(lifecycleReserve));
        if (hasCDN) {
            script = script.createRail(payer, payee, nonce).lock(uint128(cacheMissLockup))
                .createRail(payer, filBeamBeneficiaryAddress, nonce).lock(uint128(cdnLockup));
        }
        payments.executeScript(CREATE_RAIL, script.build());

        pdpRailId = railId(payer, payee, token, pdpNonce);
        if (hasCDN) {
            cacheMissRailId = railId(payer, payee, token, nonce);
            cdnRailId = railId(payer, filBeamBeneficiaryAddress, token, nonce);
            emit CDNPaymentRailsToppedUp(dataSetId, cdnLockup, cdnLockup, cacheMissLockup, cacheMissLockup);
        }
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
        payments.executeScript(NONE, script.build());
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
        payments.executeScript(NONE, script.build());

        emit CDNPaymentRailsToppedUp(
            dataSetId,
            cdnLock,
            available(payments, railId(payer, filBeamBeneficiaryAddress, token, nonce)),
            cacheMissLock,
            available(payments, railId(payer, payee, token, nonce))
        );
    }

    /// @notice Reads a rail's available balance from FilecoinPayV2's storage
    /// @param payments The FilecoinPayV2 contract instance
    /// @param id The FilecoinPayV2 rail id
    /// @return The rail's available balance, zero once the rail is terminated
    function available(FilecoinPayV2 payments, uint256 id) internal view returns (uint256) {
        return RailIdLibrary.getRail(IExtsload(address(payments)), RailId.wrap(id)).available;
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
