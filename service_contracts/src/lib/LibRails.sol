// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {Errors} from "../Errors.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StoragePricing} from "./StoragePricing.sol";
import {
    CDN_LOCKUP_PERIOD,
    DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
    DEFAULT_CDN_LOCKUP_AMOUNT,
    DEFAULT_LOCKUP_PERIOD,
    EPOCHS_PER_MONTH,
    LIFECYCLE_RESERVE_TARGET,
    REPLENISH_THRESHOLD,
    SERVICE_COMMISSION_BPS
} from "./PriceListUSDFC.sol";

event CDNPaymentRailsToppedUp(
    uint256 indexed dataSetId,
    uint256 cdnAmountAdded,
    uint256 totalCdnLockup,
    uint256 cacheMissAmountAdded,
    uint256 totalCacheMissLockup
);

event CDNServiceTerminated(
    address indexed caller, uint256 indexed dataSetId, uint256 cacheMissRailId, uint256 cdnRailId
);

event DataSetAbandoned(uint256 indexed dataSetId, uint256 pdpRailId, uint256 cacheMissRailId, uint256 cdnRailId);

event RailRateUpdated(uint256 indexed dataSetId, uint256 railId, uint256 newRate);

event DataSetPayeeRetargeted(
    uint256 indexed dataSetId,
    address indexed oldPayee,
    address indexed newPayee,
    uint256 oldPdpRailId,
    uint256 newPdpRailId,
    uint256 oldCacheMissRailId,
    uint256 newCacheMissRailId
);

/// @title LibRails
/// @notice Payment rail operations inlined into the FWSS modules.
library LibRails {
    /// @notice Validates the payer is set up to add pieces, not just create the dataset.
    /// @dev    The lifecycle reserve is locked at creation; the per-dataset fee headroom is only
    ///         consumed once pieces are added. Empty datasets leave it as approved headroom.
    ///         Required up front intentionally: creation assumes pieces will follow.
    /// @param payments The FilecoinPayV1 contract instance
    /// @param token The currency used for deposits and operator approvals
    /// @param payer The address of the payer
    /// @param includeCDN Whether to include fixed CDN/cache-miss lockups in the requirement checks
    /// @param tokenDecimals The selected currency's precision
    /// @param lifecycleReserve The lifecycle reserve seeded into the PDP rail
    /// @param datasetFeePerMonth The selected terms' monthly per-dataset fee in the currency's smallest unit
    function validatePayerOperatorApprovalAndFunds(
        FilecoinPayV1 payments,
        IERC20 token,
        address payer,
        bool includeCDN,
        uint8 tokenDecimals,
        uint256 lifecycleReserve,
        uint256 datasetFeePerMonth
    ) internal view {
        // Required capacity: lifecycle reserve plus per-dataset fee lockup at the default period.
        // Multiply-first avoids per-epoch truncation and is conservative versus the actual rail lockup.
        uint256 requiredLockup = (datasetFeePerMonth * DEFAULT_LOCKUP_PERIOD) / EPOCHS_PER_MONTH + lifecycleReserve;

        // If CDN is enabled, include the fixed cache-miss and CDN lockup amounts
        if (includeCDN) {
            requiredLockup += StoragePricing.scaleAmount(
                DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + DEFAULT_CDN_LOCKUP_AMOUNT, tokenDecimals
            );
        }

        // Check that payer has sufficient available funds
        (,, uint256 availableFunds,) = payments.getAccountInfoIfSettled(token, payer);
        require(availableFunds >= requiredLockup, Errors.InsufficientLockupFunds(payer, requiredLockup, availableFunds));

        // Check operator approval settings
        (
            bool isApproved,
            uint256 rateAllowance,
            uint256 lockupAllowance,
            uint256 rateUsage,
            uint256 lockupUsage,
            uint256 maxLockupPeriod
        ) = payments.operatorApprovals(token, payer, address(this));

        // Verify operator is approved
        require(isApproved, Errors.OperatorNotApproved(payer, address(this)));

        // Rate-allowance headroom for the per-dataset fee rate: the floor of any non-empty
        // dataset's rate (size-proportional component sits on top). Empty datasets never consume
        // it; required up front for the dataset to be eligible to receive pieces.
        uint256 datasetFeePerEpoch = datasetFeePerMonth / EPOCHS_PER_MONTH;
        require(
            rateAllowance >= rateUsage + datasetFeePerEpoch,
            Errors.InsufficientRateAllowance(payer, address(this), rateAllowance, rateUsage, datasetFeePerEpoch)
        );

        // Verify lockup allowance is sufficient
        require(
            lockupAllowance >= lockupUsage + requiredLockup,
            Errors.InsufficientLockupAllowance(payer, address(this), lockupAllowance, lockupUsage, requiredLockup)
        );

        // Verify max lockup period is sufficient
        require(
            maxLockupPeriod >= DEFAULT_LOCKUP_PERIOD,
            Errors.InsufficientMaxLockupPeriod(payer, address(this), maxLockupPeriod, DEFAULT_LOCKUP_PERIOD)
        );
    }

    /// @notice Lifecycle reserve to seed on a new PDP rail that starts with `pending` fees owed.
    /// @dev Applies the replenishReserveIfNeeded rule at creation: the scaled target, plus `pending` when paying it
    ///      would leave less than the replenish threshold. The default create fee never crosses the threshold.
    function initialLifecycleReserve(uint96 pending, uint8 tokenDecimals) internal pure returns (uint96) {
        uint256 target = StoragePricing.scaleAmount(LIFECYCLE_RESERVE_TARGET, tokenDecimals);
        if (target >= uint256(pending) + StoragePricing.scaleAmount(REPLENISH_THRESHOLD, tokenDecimals)) {
            return uint96(target);
        }
        uint256 seeded = target + pending;
        require(seeded <= type(uint96).max);
        return uint96(seeded);
    }

    /// @param tokenDecimals The selected currency's precision
    /// @param datasetFeePerMonth The selected terms' monthly per-dataset fee in the token's smallest unit
    /// @param lifecycleReserve The lifecycle reserve to seed into the PDP rail, from initialLifecycleReserve
    function createRails(
        FilecoinPayV1 payments,
        uint256 dataSetId,
        IERC20 token,
        address payer,
        address payee,
        address filBeamBeneficiaryAddress,
        uint8 tokenDecimals,
        uint256 datasetFeePerMonth,
        uint256 lifecycleReserve
    ) internal returns (uint256 pdpRailId, uint256 cacheMissRailId, uint256 cdnRailId) {
        bool hasCDN = filBeamBeneficiaryAddress != address(0);
        // Validate payer has sufficient funds and operator approvals to cover the required lockup
        // If CDN is enabled, validation must account for the additional fixed lockup amounts
        validatePayerOperatorApprovalAndFunds(
            payments, token, payer, hasCDN, tokenDecimals, lifecycleReserve, datasetFeePerMonth
        );

        pdpRailId = payments.createRail(
            token, // token address
            payer, // from (payer)
            payee, // payee address from registry
            address(this), // this contract acts as the validator
            SERVICE_COMMISSION_BPS, // fixed service commission
            address(this)
        );

        // Set lockup period and seed the lifecycle reserve
        payments.modifyRailLockup(pdpRailId, DEFAULT_LOCKUP_PERIOD, lifecycleReserve);

        cacheMissRailId = 0;
        cdnRailId = 0;

        if (hasCDN) {
            uint256 cacheMissLockup = StoragePricing.scaleAmount(DEFAULT_CACHE_MISS_LOCKUP_AMOUNT, tokenDecimals);
            uint256 cdnLockup = StoragePricing.scaleAmount(DEFAULT_CDN_LOCKUP_AMOUNT, tokenDecimals);
            cacheMissRailId = payments.createRail(
                token, // token address
                payer, // from (payer)
                payee, // payee address from registry
                address(0), // no validator
                0, // no service commission
                address(this) // controller
            );
            payments.modifyRailLockup(cacheMissRailId, CDN_LOCKUP_PERIOD, cacheMissLockup);

            cdnRailId = payments.createRail(
                token, // token address
                payer, // from (payer)
                filBeamBeneficiaryAddress, // to FilBeam beneficiary
                address(0), // no validator
                0, // no service commission
                address(this) // controller
            );
            payments.modifyRailLockup(cdnRailId, CDN_LOCKUP_PERIOD, cdnLockup);

            emit CDNPaymentRailsToppedUp(dataSetId, cdnLockup, cdnLockup, cacheMissLockup, cacheMissLockup);
        }
    }

    function terminateCDNRails(FilecoinPayV1 payments, uint256 dataSetId, uint256 cacheMissRailId, uint256 cdnRailId)
        internal
    {
        try payments.terminateRail(cacheMissRailId) {} catch {}
        try payments.terminateRail(cdnRailId) {} catch {}
        emit CDNServiceTerminated(msg.sender, dataSetId, cacheMissRailId, cdnRailId);
    }

    /// @notice Tears down all rails for an abandoned data set.
    /// @dev SP forfeits pending op-fees; lifecycle reserve returns to the payer.
    ///      For well-funded payers the rail is terminated with no lockup period, releasing the
    ///      reserve immediately.
    ///      For underfunded payers the PDP rail remains for DEFAULT_LOCKUP_PERIOD; the payer's
    ///      streaming lockup tail isn't released until that period elapses, though every proven epoch is paid
    ///      out first.
    ///      CDN rails are best-effort, may have been terminated externally.
    function abandonRails(
        FilecoinPayV1 payments,
        mapping(uint256 dataSetId => uint256 activationEpoch) storage provingActivationEpoch,
        uint256 dataSetId,
        uint256 pdpRailId,
        uint256 cacheMissRailId,
        uint256 cdnRailId
    ) internal {
        payments.settleRail(pdpRailId, block.number);

        // Try to zero the lockup period before termination.
        // For underfunded payers the period change will fail.
        bool reserveRemaining = false;
        try payments.modifyRailLockup(pdpRailId, 0, 0) {}
        catch {
            reserveRemaining = true;
        }

        if (cdnRailId != 0) {
            _teardownCDNRail(payments, cacheMissRailId);
            _teardownCDNRail(payments, cdnRailId);
            emit CDNServiceTerminated(msg.sender, dataSetId, cacheMissRailId, cdnRailId);
        }

        // clearing this allows settling remaining epochs with zero payment
        delete provingActivationEpoch[dataSetId];

        payments.terminateRail(pdpRailId);
        if (reserveRemaining) {
            // release the fixed reserve
            payments.modifyRailLockup(pdpRailId, DEFAULT_LOCKUP_PERIOD, 0);
        }
        payments.settleRail(pdpRailId, block.number);
        emit DataSetAbandoned(dataSetId, pdpRailId, cacheMissRailId, cdnRailId);
    }

    /// @notice Tears down one CDN rail.
    /// @dev Each step may revert if the rail was independently terminated or finalised by the
    ///      payer or FilBeam controller (CDN rails have no validator). Best-effort so abandonment
    ///      completes regardless.
    function _teardownCDNRail(FilecoinPayV1 payments, uint256 railId) internal {
        try payments.modifyRailLockup(railId, 0, 0) {} catch {}
        try payments.terminateRail(railId) {} catch {}
        try payments.settleRail(railId, block.number) {} catch {}
    }

    function topUpCDNRails(
        FilecoinPayV1 payments,
        uint256 dataSetId,
        uint256 cacheMissRailId,
        uint256 cdnRailId,
        uint256 cacheMissAmountToAdd,
        uint256 cdnAmountToAdd
    ) internal {
        // Both rails must be active for any top-up operation
        FilecoinPayV1.RailView memory cdnRail = payments.getRail(cdnRailId);
        FilecoinPayV1.RailView memory cacheMissRail = payments.getRail(cacheMissRailId);

        require(cdnRail.endEpoch == 0, Errors.CDNPaymentAlreadyTerminated(dataSetId));
        require(cacheMissRail.endEpoch == 0, Errors.CacheMissPaymentAlreadyTerminated(dataSetId));

        // Require at least one amount to be non-zero
        if (cdnAmountToAdd == 0 && cacheMissAmountToAdd == 0) {
            revert Errors.InvalidTopUpAmount(dataSetId);
        }

        // Calculate total lockup amounts
        uint256 totalCdnLockup = cdnRail.lockupFixed + cdnAmountToAdd;
        uint256 totalCacheMissLockup = cacheMissRail.lockupFixed + cacheMissAmountToAdd;

        // Only modify rails if amounts are being added
        payments.modifyRailLockup(cdnRailId, CDN_LOCKUP_PERIOD, totalCdnLockup);
        payments.modifyRailLockup(cacheMissRailId, CDN_LOCKUP_PERIOD, totalCacheMissLockup);
        emit CDNPaymentRailsToppedUp(
            dataSetId, cdnAmountToAdd, totalCdnLockup, cacheMissAmountToAdd, totalCacheMissLockup
        );
    }

    function settleCDNRails(
        FilecoinPayV1 payments,
        uint256 cdnRailId,
        uint256 cacheMissRailId,
        uint256 cdnAmount,
        uint256 cacheMissAmount
    ) internal {
        if (cdnAmount > 0) {
            payments.modifyRailPayment(cdnRailId, 0, cdnAmount);
        }

        if (cacheMissAmount > 0) {
            payments.modifyRailPayment(cacheMissRailId, 0, cacheMissAmount);
        }
    }

    // Replenishes the rail's fixed lockup when the reserve would drop below REPLENISH_THRESHOLD
    // after paying pending. Returns the new lockupFixed value (mirrors lifecycleReserveBalance).
    // Skipped for terminated rails (pdpEndEpoch != 0): modifyRailLockup forbids increases there.
    function replenishReserveIfNeeded(
        FilecoinPayV1 payments,
        uint256 pdpRailId,
        uint256 pdpEndEpoch,
        uint96 reserveBalance,
        uint96 pending,
        uint8 tokenDecimals
    ) internal returns (uint96) {
        uint256 replenishThreshold = StoragePricing.scaleAmount(REPLENISH_THRESHOLD, tokenDecimals);
        if (pdpEndEpoch == 0 && reserveBalance < uint256(pending) + replenishThreshold) {
            uint256 newLockup = StoragePricing.scaleAmount(LIFECYCLE_RESERVE_TARGET, tokenDecimals) + pending;
            require(newLockup <= type(uint96).max);
            payments.modifyRailLockup(pdpRailId, DEFAULT_LOCKUP_PERIOD, newLockup);
            return uint96(newLockup);
        }
        return reserveBalance;
    }

    /// @notice Zero the old PDP and cache-miss rails and open replacements paying `newPayee`.
    /// @dev Does not terminate rails. Leaves CDN rails unchanged. Caller must already have
    ///      established that the data set is live (`pdpEndEpoch == 0`) and that `newPayee` differs
    ///      from the snapshotted payee. Reverts if the payer cannot settle lockup through the
    ///      current epoch (Pay's rate-change rule).
    /// @return newPdpRailId Replacement PDP rail paying `newPayee`
    /// @return newCacheMissRailId Replacement cache-miss rail, or 0 when the data set has none
    function retargetRails(
        FilecoinPayV1 payments,
        uint256 dataSetId,
        uint256 oldPdpRailId,
        uint256 oldCacheMissRailId,
        address newPayee,
        uint96 lifecycleReserveBalance
    ) internal returns (uint256 newPdpRailId, uint256 newCacheMissRailId) {
        FilecoinPayV1.RailView memory oldPdp = payments.getRail(oldPdpRailId);
        require(oldPdp.endEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));

        address oldPayee = oldPdp.to;
        newPdpRailId = _retargetRail(payments, oldPdpRailId, oldPdp, newPayee, lifecycleReserveBalance);

        newCacheMissRailId = 0;
        if (oldCacheMissRailId != 0) {
            try payments.getRail(oldCacheMissRailId) returns (FilecoinPayV1.RailView memory oldCacheMiss) {
                if (oldCacheMiss.endEpoch == 0) {
                    newCacheMissRailId =
                        _retargetRail(payments, oldCacheMissRailId, oldCacheMiss, newPayee, oldCacheMiss.lockupFixed);
                } else {
                    // rail is terminated but not yet finalized
                    newCacheMissRailId = oldCacheMissRailId;
                }
            } catch {
                // rail is finalized
            }
        }

        emit DataSetPayeeRetargeted(
            dataSetId, oldPayee, newPayee, oldPdpRailId, newPdpRailId, oldCacheMissRailId, newCacheMissRailId
        );
    }

    /// @notice Open a replacement for one live rail that pays `newPayee`.
    /// @dev Does not terminate the old rail. Zeroes its fixed lockup and any payment rate, then
    ///      opens a replacement with the same period, validator, and commission. `lockupFixed` is
    ///      the fixed lockup seeded onto the replacement. A zero rate stays unset, which is how
    ///      cache-miss rails settle (one-time payments only).
    function _retargetRail(
        FilecoinPayV1 payments,
        uint256 oldRailId,
        FilecoinPayV1.RailView memory oldRail,
        address newPayee,
        uint256 lockupFixed
    ) internal returns (uint256 newRailId) {
        uint256 rate = oldRail.paymentRate;
        if (rate > 0) {
            payments.modifyRailPayment(oldRailId, 0, 0);
        }
        payments.modifyRailLockup(oldRailId, oldRail.lockupPeriod, 0);

        newRailId = payments.createRail(
            oldRail.token,
            oldRail.from,
            newPayee,
            oldRail.validator,
            oldRail.commissionRateBps,
            oldRail.serviceFeeRecipient
        );
        payments.modifyRailLockup(newRailId, oldRail.lockupPeriod, lockupFixed);
        if (rate > 0) {
            payments.modifyRailPayment(newRailId, rate, 0);
        }
    }

    function updateStorageRates(
        FilecoinPayV1 payments,
        uint256 dataSetId,
        uint256 pdpRailId,
        uint256 newStorageRatePerEpoch,
        uint96 pending,
        uint96 reserveBalance,
        uint256 pdpEndEpoch,
        bool immediateTermination,
        uint8 tokenDecimals
    ) internal returns (uint96 newReserveBalance) {
        if (immediateTermination) {
            // No try/catch: the payer consented, and insufficient funds must revert.
            payments.modifyRailLockup(pdpRailId, 0, pending);
            newReserveBalance = 0;
        } else {
            uint96 replenished =
                replenishReserveIfNeeded(payments, pdpRailId, pdpEndEpoch, reserveBalance, pending, tokenDecimals);
            if (replenished < pending) {
                pending = replenished;
            }
            newReserveBalance = replenished - pending;
        }
        payments.modifyRailPayment(pdpRailId, newStorageRatePerEpoch, pending);
        emit RailRateUpdated(dataSetId, pdpRailId, newStorageRatePerEpoch);
    }
}
