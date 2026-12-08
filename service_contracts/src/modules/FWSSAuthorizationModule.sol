// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {IPDPVerifier} from "@pdp/interfaces/IPDPVerifier.sol";
import {Cids} from "@pdp/Cids.sol";
import {SessionKeyRegistry} from "@session-key-registry/SessionKeyRegistry.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {Errors} from "../Errors.sol";
import {FWSSStorage} from "../storage/FWSSStorage.sol";
import {
    MAX_KEY_LENGTH,
    MAX_KEYS_PER_PIECE,
    MAX_SCHEDULE_PIECE_REMOVALS_EXTRA_DATA_SIZE,
    MAX_TERMINATE_SERVICE_EXTRA_DATA_SIZE,
    MAX_VALUE_LENGTH
} from "../lib/FWSSConstants.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    DEFAULT_LOCKUP_PERIOD,
    SCHEDULE_PIECE_REMOVALS_FEE,
    TERMINATE_FEE
} from "../lib/PriceListUSDFC.sol";
import {LibRails} from "../lib/LibRails.sol";
import {LibRailsV2} from "../lib/LibRailsV2.sol";
import {LibStorageTerms} from "../lib/LibStorageTerms.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTermsRecord} from "../lib/StorageTerms.sol";
import {StoragePricing} from "../lib/StoragePricing.sol";
import {FWSSEIP712} from "../lib/FWSSEIP712.sol";
import {FWSSPDPVerifier} from "../lib/FWSSPDPVerifier.sol";
import {FWSSFilecoinPayV2} from "../lib/FWSSFilecoinPayV2.sol";
import {LibStoragePayments} from "../lib/LibStoragePayments.sol";
import {LibServiceLifecycleGuards} from "../lib/LibServiceLifecycleGuards.sol";
import {LibSignatureVerification} from "../lib/LibSignatureVerification.sol";

/// @title FWSSAuthorizationModule
/// @notice Manages payer-authorized data set operations: adding and removing pieces, terminating service, topping up
/// the lifecycle reserve, and attaching the data set authorizer.
contract FWSSAuthorizationModule is FWSSStorage, FWSSEIP712, FWSSPDPVerifier, FWSSFilecoinPayV2 {
    using LibRails for FilecoinPayV1;
    using LibRailsV2 for FilecoinPayV2;

    FilecoinPayV1 internal immutable paymentContract;
    SessionKeyRegistry public immutable sessionKeyRegistry;

    /// @notice Configures the immutable dependencies used by payer-authorized operations.
    /// @param _paymentsContractAddress The FilecoinPay contract holding the FWSS rails.
    /// @param _pdpVerifierAddress The PDP verifier authorized to invoke FWSS callbacks.
    /// @param _sessionKeyRegistry The registry used to verify payer signatures.
    /// @param _filecoinPayV2Address The FilecoinPayV2 contract that FWSS rails move to.
    constructor(
        address _paymentsContractAddress,
        address _pdpVerifierAddress,
        SessionKeyRegistry _sessionKeyRegistry,
        address _filecoinPayV2Address
    ) FWSSPDPVerifier(_pdpVerifierAddress) FWSSFilecoinPayV2(_filecoinPayV2Address) {
        require(_paymentsContractAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilecoinPayV1));
        paymentContract = FilecoinPayV1(_paymentsContractAddress);
        require(
            _sessionKeyRegistry != SessionKeyRegistry(address(0)),
            Errors.ZeroAddress(Errors.AddressField.SessionKeyRegistry)
        );
        sessionKeyRegistry = _sessionKeyRegistry;
    }

    event PieceAdded(
        uint256 indexed dataSetId, uint256 indexed pieceId, Cids.Cid pieceCid, string[] keys, string[] values
    );

    event DataSetAuthorizerSet(uint256 indexed dataSetId, address indexed authorizer);

    /// @notice Emitted when the payer tops up the lifecycle reserve.
    /// @param amountAdded The increase applied: the low 96 bits of the requested amount
    /// @param totalLifecycleReserve lifecycleReserveBalance after the top-up
    event LifecycleReserveToppedUp(uint256 indexed dataSetId, uint256 amountAdded, uint256 totalLifecycleReserve);

    /// @notice Emitted when a service is terminated.
    /// @param approver The address that authorized termination: the payer, one of the payer's
    ///   session keys (SessionKeyRegistry), or the service provider. Cross-reference with
    ///   `DataSetCreated` to classify: `approver == serviceProvider` is provider-initiated;
    ///   otherwise the payer (or their session key) authorized it. Mutual termination — payer
    ///   signed off-chain while the provider submitted the tx — is indistinguishable from
    ///   payer-initiated using this event alone; inspect the call trace to detect it.
    event ServiceTerminated(
        address indexed approver,
        uint256 indexed dataSetId,
        uint256 pdpRailId,
        uint256 cacheMissRailId,
        uint256 cdnRailId
    );

    /// @notice The PDP rail stops paying after endEpoch; the proving module emits it for FilecoinPayV1 rails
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

    /**
     * @notice Handles pieces being added to a data set and emits associated metadata
     * @dev Called by the PDPVerifier contract when pieces are added to a data set.
     * @param dataSetId The ID of the data set
     * @param firstAdded The ID of the first piece added (from PDPVerifier, used for piece ID assignment)
     * @param pieceData Array of piece data objects
     * @param extraData Encoded (nonce, metadata keys, metadata values, signature). The metadata outer arrays may
     *                  both be empty to indicate that no piece in the batch has metadata.
     */
    function piecesAdded(uint256 dataSetId, uint256 firstAdded, Cids.Cid[] memory pieceData, bytes calldata extraData)
        external
        onlyPDPVerifier
    {
        requirePaymentNotTerminated(dataSetId);
        // Verify the data set exists in our mapping
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.DataSetNotRegistered(dataSetId));

        // Get the payer address for this data set
        address payer = info.payer;
        uint256 len = extraData.length;
        require(len > 0, Errors.ExtraDataRequired());
        // Decode the extra data
        (uint256 nonce, string[][] memory metadataKeys, string[][] memory metadataValues, bytes memory signature) =
            abi.decode(extraData, (uint256, string[][], string[][], bytes));

        // Validate nonce hasn't been used (replay protection)
        require(clientNonces[payer][nonce] == 0, Errors.ClientDataSetAlreadyRegistered(nonce));
        // Mark nonce as used, storing cumulative piece count (next piece ID) in upper bits
        clientNonces[payer][nonce] = ((firstAdded + pieceData.length) << 128) | dataSetId;

        // Empty outer arrays compactly represent a batch with no metadata. Otherwise, require
        // one metadata array per piece.
        bool metadataOmitted = metadataKeys.length == 0 && metadataValues.length == 0;
        if (!metadataOmitted) {
            require(
                metadataKeys.length == pieceData.length,
                Errors.MetadataArrayCountMismatch(metadataKeys.length, pieceData.length)
            );
            require(
                metadataValues.length == pieceData.length,
                Errors.MetadataArrayCountMismatch(metadataValues.length, pieceData.length)
            );
        }

        // Verify the signature
        verifyAddPiecesSignature(
            dataSetId, payer, info.clientDataSetId, pieceData, nonce, metadataKeys, metadataValues, signature
        );

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        uint256 fee = StoragePricing.scaleAmount(
            ADD_PIECES_BASE_FEE + pieceData.length * ADD_PIECES_PER_PIECE_FEE, terms.tokenDecimals
        );
        uint256 currentLeafCount = IPDPVerifier(pdpVerifierAddress).getDataSetLeafCount(dataSetId);
        uint256 newRate = StoragePricing.calculateStorageRate(currentLeafCount, terms);

        // Validate lockup for the new data set size (fail-fast if client has insufficient funds)
        if (_isV1Rail(info.pdpRailId)) {
            LibStoragePayments.updatePaymentRates(
                dataSetId,
                info,
                newRate,
                _addPendingFee(info.pendingOneTimePayments, fee),
                info.lifecycleReserveBalance,
                false,
                terms.tokenDecimals,
                paymentContract
            );
        } else {
            filecoinPayV2.setPdpRate(dataSetId, info, terms.token, newRate, fee);
        }

        if (metadataOmitted) {
            string[] memory emptyMetadata = new string[](0);
            for (uint256 i = 0; i < pieceData.length; i++) {
                emit PieceAdded(dataSetId, firstAdded + i, pieceData[i], emptyMetadata, emptyMetadata);
            }
            return;
        }

        // Validate and emit metadata for each new piece. Metadata is indexed off-chain from this event.
        for (uint256 i = 0; i < pieceData.length; i++) {
            uint256 pieceId = firstAdded + i;
            string[] memory pieceKeys = metadataKeys[i];
            string[] memory pieceValues = metadataValues[i];

            // Check that number of metadata keys and values are equal for this piece
            require(
                pieceKeys.length == pieceValues.length,
                Errors.MetadataKeyAndValueLengthMismatch(pieceKeys.length, pieceValues.length)
            );

            require(
                pieceKeys.length <= MAX_KEYS_PER_PIECE, Errors.TooManyMetadataKeys(MAX_KEYS_PER_PIECE, pieceKeys.length)
            );

            for (uint256 k = 0; k < pieceKeys.length; k++) {
                string memory key = pieceKeys[k];
                string memory value = pieceValues[k];

                require(
                    bytes(key).length <= MAX_KEY_LENGTH,
                    Errors.MetadataKeyExceedsMaxLength(k, MAX_KEY_LENGTH, bytes(key).length)
                );
                bytes32 keyHash = keccak256(bytes(key));
                for (uint256 j = 0; j < k; j++) {
                    require(keyHash != keccak256(bytes(pieceKeys[j])), Errors.DuplicateMetadataKey(dataSetId, key));
                }
                require(
                    bytes(value).length <= MAX_VALUE_LENGTH,
                    Errors.MetadataValueExceedsMaxLength(k, MAX_VALUE_LENGTH, bytes(value).length)
                );
            }
            emit PieceAdded(dataSetId, pieceId, pieceData[i], pieceKeys, pieceValues);
        }
    }

    function piecesScheduledRemove(uint256 dataSetId, uint256[] memory pieceIds, bytes calldata extraData)
        external
        onlyPDPVerifier
    {
        LibServiceLifecycleGuards.requirePaymentNotBeyondEndEpoch(dataSetId, dataSetInfo[dataSetId].pdpEndEpoch);
        // Verify the data set exists in our mapping
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.DataSetNotRegistered(dataSetId));

        // Get the payer address for this data set
        address payer = info.payer;

        // Decode the signature from extraData
        uint256 len = extraData.length;
        require(len > 0, Errors.ExtraDataRequired());
        require(
            len <= MAX_SCHEDULE_PIECE_REMOVALS_EXTRA_DATA_SIZE,
            Errors.ExtraDataTooLarge(len, MAX_SCHEDULE_PIECE_REMOVALS_EXTRA_DATA_SIZE)
        );
        bytes memory signature = abi.decode(extraData, (bytes));

        // Verify the signature
        verifySchedulePieceRemovalsSignature(dataSetId, payer, info.clientDataSetId, pieceIds, signature);

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        uint256 fee = StoragePricing.scaleAmount(SCHEDULE_PIECE_REMOVALS_FEE, terms.tokenDecimals);
        if (_isV1Rail(info.pdpRailId)) {
            uint96 newPending = _addPendingFee(info.pendingOneTimePayments, fee);
            info.lifecycleReserveBalance = paymentContract.replenishReserveIfNeeded(
                info.pdpRailId, info.pdpEndEpoch, info.lifecycleReserveBalance, newPending, terms.tokenDecimals
            );
            info.pendingOneTimePayments = newPending;
        } else {
            // A terminated FilecoinPayV2 rail is gone, so nothing could take the fee.
            require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));

            // FilecoinPayV2 lets FWSS take the fee from the payer's balance now, so it never waits in the reserve.
            filecoinPayV2.chargeOnPdpRail(dataSetId, terms.token, payer, info.payee, fee);
        }

        // piecesAdded may flush the fee before PDPVerifier drops these pieces, so pending alone cannot signal the
        // smaller leaf count to nextProvingPeriod. An empty batch removes nothing.
        if (pieceIds.length != 0) info.pieceRemovalsPending = true;
    }

    function terminateService(uint256 dataSetId, bytes calldata extraData) external {
        _terminateService(dataSetId, extraData);
    }

    /// @custom:deprecated Use terminateService(uint256,bytes) instead
    function terminateService(uint256 dataSetId) external {
        _terminateService(dataSetId, "");
    }

    function _terminateService(uint256 dataSetId, bytes memory extraData) private {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.InvalidDataSetId(dataSetId));
        require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));

        address approver;
        bool immediateTermination = false;
        if (extraData.length > 0) {
            require(
                msg.sender == info.serviceProvider,
                Errors.CallerNotServiceProvider(dataSetId, info.serviceProvider, msg.sender)
            );
            require(
                extraData.length <= MAX_TERMINATE_SERVICE_EXTRA_DATA_SIZE,
                Errors.ExtraDataTooLarge(extraData.length, MAX_TERMINATE_SERVICE_EXTRA_DATA_SIZE)
            );
            bytes memory signature = abi.decode(extraData, (bytes));
            approver = verifyTerminateServiceSignature(info.payer, dataSetId, signature);
            immediateTermination = true;
        } else {
            require(
                msg.sender == info.payer || msg.sender == info.serviceProvider,
                Errors.CallerNotPayerOrPayee(dataSetId, info.payer, info.serviceProvider, msg.sender)
            );
            approver = msg.sender;
        }

        if (!_isV1Rail(info.pdpRailId)) {
            // The payer may have ended the rail on FilecoinPayV2 directly; record that instead of failing to close it.
            if (filecoinPayV2.reconcileClosedPdpRail(info)) {
                emit PDPPaymentTerminated(dataSetId, block.number, info.pdpRailId);
                return;
            }

            // FilecoinPayV2 data sets end by consent or by the payer alone until the service provider's notice period
            // is designed, and only without CDN rails until their teardown is: dataSetDeleted could not delete such a
            // data set.
            require(
                (immediateTermination || msg.sender == info.payer) && info.cdnRailId == 0,
                Errors.UnsupportedPayVersion(PAY_VERSION_FILECOIN_PAY_V2)
            );
            if (immediateTermination) {
                _closePdpRailV2(dataSetId, info, StoragePricing.scaleAmount(TERMINATE_FEE, _tokenDecimals(info)));
            } else {
                _exitPdpRailV2(dataSetId, info);
            }

            emit ServiceTerminated(approver, dataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId);
            return;
        }

        if (immediateTermination) {
            info.pendingOneTimePayments = _addPendingFee(
                info.pendingOneTimePayments, StoragePricing.scaleAmount(TERMINATE_FEE, _tokenDecimals(info))
            );
        }

        uint96 pending = info.pendingOneTimePayments;
        if (pending > 0 || immediateTermination) {
            // Flushing fees must not reprice an unchanged dataset.
            uint256 currentRate = paymentContract.getRail(info.pdpRailId).paymentRate;
            LibStoragePayments.updatePaymentRates(
                dataSetId,
                info,
                currentRate,
                pending,
                info.lifecycleReserveBalance,
                immediateTermination,
                _tokenDecimals(info),
                paymentContract
            );
        }

        paymentContract.terminateRail(info.pdpRailId);

        emit ServiceTerminated(approver, dataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId);
    }

    /**
     * @notice Pre-funds the lifecycle reserve beyond the automatic target
     * @dev Useful before scheduling many piece removals or before terminating.
     *      Cannot be called after termination; FilecoinPay forbids raising lockupFixed on a terminated rail.
     *      FilecoinPayV2 data sets revert with UnsupportedPayVersion: they pay one-time fees as they arise, so they
     *      have no reserve to top up.
     * @param dataSetId The ID of the data set
     * @param amount Additional amount to add to the lifecycle reserve
     */
    function topUpLifecycleReserve(uint256 dataSetId, uint256 amount) external {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        address payer = info.payer;
        require(payer != address(0), Errors.InvalidDataSetId(dataSetId));
        require(msg.sender == payer, Errors.CallerNotPayer(dataSetId, payer, msg.sender));
        require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));
        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        require(terms.payVersion != PAY_VERSION_FILECOIN_PAY_V2, Errors.UnsupportedPayVersion(terms.payVersion));

        uint256 pdpRailId = info.pdpRailId;
        uint96 increase = uint96(amount);
        uint96 newBalance = info.lifecycleReserveBalance + increase;
        paymentContract.modifyRailLockup(pdpRailId, DEFAULT_LOCKUP_PERIOD, newBalance);
        info.lifecycleReserveBalance = newBalance;
        emit LifecycleReserveToppedUp(dataSetId, increase, newBalance);
    }

    /// @notice Ends a FilecoinPayV2 data set's payment at once, charging the termination fee from its reserve
    /// @param dataSetId The data set to terminate
    /// @param info The data set's stored info
    /// @param terminateFee The termination fee in the data set's currency
    function _closePdpRailV2(uint256 dataSetId, DataSetInfo storage info, uint256 terminateFee) private {
        // Set before the close, so its settleRail callbacks refund what they would hold for a proof that cannot come.
        info.pdpEndEpoch = block.number;

        uint256 reserve = info.lifecycleReserveBalance;
        (uint256 settledUpTo, uint256 heldPayout, uint256 heldRefund) = filecoinPayV2.closePdpRail(
            dataSetId,
            info,
            provenPeriods[dataSetId],
            provingActivationEpoch[dataSetId],
            maxProvingPeriod,
            terminateFee < reserve ? terminateFee : reserve
        );
        if (heldPayout != 0 || heldRefund != 0) {
            emit PDPPaymentSettled(dataSetId, info.pdpRailId, settledUpTo, settledUpTo, heldPayout, heldRefund, 0);
        }

        info.lifecycleReserveBalance = 0;
        info.pdpRateLockup = 0;

        emit PDPPaymentTerminated(dataSetId, block.number, info.pdpRailId);
    }

    /// @notice Ends a FilecoinPayV2 data set's payment for its payer alone, paying the payee as the payer's own exit on
    /// FilecoinPayV2 would
    /// @param dataSetId The data set to terminate
    /// @param info The data set's stored info
    function _exitPdpRailV2(uint256 dataSetId, DataSetInfo storage info) private {
        filecoinPayV2.exitPdpRail(dataSetId, info);
        LibRailsV2.endPdpPayment(info);

        emit PDPPaymentTerminated(dataSetId, block.number, info.pdpRailId);
    }

    function requirePaymentNotTerminated(uint256 dataSetId) internal view {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.InvalidDataSetId(dataSetId));
        require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));
    }

    function _tokenDecimals(DataSetInfo storage info) private view returns (uint8) {
        return LibStorageTerms.getRecord(info.storageTermsId).tokenDecimals;
    }

    function _addPendingFee(uint96 pending, uint256 fee) private pure returns (uint96) {
        uint256 total = uint256(pending) + fee;
        require(total <= type(uint96).max);
        return uint96(total);
    }

    /**
     * @notice Verifies a signature for the AddPieces operation
     * @param dataSetId The data set being operated on
     * @param payer The address of the payer who should have signed the message
     * @param clientDataSetId The ID of the data set
     * @param pieceDataArray Array of piece CID structures
     * @param nonce Client-chosen nonce for replay protection
     * @param allKeys 2D array where allKeys[i] contains metadata keys for piece i
     * @param allValues 2D array where allValues[i] contains metadata values for piece i
     * @param signature The signature bytes (v, r, s)
     */
    function verifyAddPiecesSignature(
        uint256 dataSetId,
        address payer,
        uint256 clientDataSetId,
        Cids.Cid[] memory pieceDataArray,
        uint256 nonce,
        string[][] memory allKeys,
        string[][] memory allValues,
        bytes memory signature
    ) internal {
        LibSignatureVerification.verifyAddPiecesAuthorization(
            payer,
            dataSetId,
            dataSetAuthorizer[dataSetId],
            clientDataSetId,
            pieceDataArray,
            nonce,
            allKeys,
            allValues,
            signature,
            _domainSeparatorV4(),
            sessionKeyRegistry
        );
    }

    /**
     * @notice Verifies a signature for the SchedulePieceRemovals operation
     * @param dataSetId The data set being operated on
     * @param payer The address of the payer who should have signed the message
     * @param clientDataSetId The ID of the data set
     * @param pieceIds Array of piece IDs to be removed
     * @param signature The signature bytes (v, r, s)
     */
    function verifySchedulePieceRemovalsSignature(
        uint256 dataSetId,
        address payer,
        uint256 clientDataSetId,
        uint256[] memory pieceIds,
        bytes memory signature
    ) internal {
        LibSignatureVerification.verifySchedulePieceRemovalsAuthorization(
            payer,
            dataSetId,
            dataSetAuthorizer[dataSetId],
            clientDataSetId,
            pieceIds,
            signature,
            _domainSeparatorV4(),
            sessionKeyRegistry
        );
    }

    function verifyTerminateServiceSignature(address payer, uint256 dataSetId, bytes memory signature)
        internal
        returns (address signer)
    {
        return LibSignatureVerification.verifyTerminateServiceAuthorization(
            payer, dataSetId, dataSetAuthorizer[dataSetId], signature, _domainSeparatorV4(), sessionKeyRegistry
        );
    }

    /**
     * @notice Attach, rotate, or clear the optional authorizer for a data set.
     */
    function setDataSetAuthorizer(uint256 dataSetId, address authorizer) external {
        require(dataSetInfo[dataSetId].payer == msg.sender, Errors.OnlyDataSetPayer(dataSetId, msg.sender));
        require(authorizer == address(0) || authorizer.code.length > 0, Errors.InvalidDataSetAuthorizer(authorizer));
        dataSetAuthorizer[dataSetId] = authorizer;
        emit DataSetAuthorizerSet(dataSetId, authorizer);
    }
}
