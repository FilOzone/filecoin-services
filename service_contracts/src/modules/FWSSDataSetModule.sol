// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {IPDPVerifier} from "@pdp/interfaces/IPDPVerifier.sol";
import {SessionKeyRegistry} from "@session-key-registry/SessionKeyRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {ServiceProviderRegistry} from "../ServiceProviderRegistry.sol";
import {Errors} from "../Errors.sol";
import {FWSSStorage} from "../storage/FWSSStorage.sol";
import {
    COMMISSION_MAX_BPS,
    PDP_INACTIVITY_WINDOW,
    MAX_CREATE_DATA_SET_EXTRA_DATA_SIZE,
    MAX_KEY_LENGTH,
    MAX_KEYS_PER_DATASET,
    MAX_VALUE_LENGTH
} from "../lib/FWSSConstants.sol";
import {
    CACHE_MISS_EGRESS_PRICE_PER_TIB,
    CDN_EGRESS_PRICE_PER_TIB,
    CREATE_DATA_SET_FEE,
    DATASET_FEE_PER_MONTH,
    EPOCHS_PER_MONTH,
    LIFECYCLE_RESERVE_TARGET,
    SERVICE_COMMISSION_BPS,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TERMINATE_FEE,
    TOKEN_DECIMALS
} from "../lib/PriceListUSDFC.sol";
import {NONE} from "@filecoin-pay-v2/lib/Permissions.sol";
import {ScriptBuilder, newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {RailIdLibrary, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {DataSetAbandoned, LibRails} from "../lib/LibRails.sol";
import {LibRailsV2} from "../lib/LibRailsV2.sol";
import {LibStoragePayments} from "../lib/LibStoragePayments.sol";
import {FWSSPDPVerifier} from "../lib/FWSSPDPVerifier.sol";
import {FWSSFilecoinPayV2} from "../lib/FWSSFilecoinPayV2.sol";
import {LibProving} from "../lib/LibProving.sol";
import {LibSignatureVerification} from "../lib/LibSignatureVerification.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTermsRecord} from "../lib/StorageTerms.sol";
import {LibStorageTerms} from "../lib/LibStorageTerms.sol";
import {StoragePricing} from "../lib/StoragePricing.sol";

/// @title FWSSDataSetModule
/// @notice Manages data set creation and deletion.
contract FWSSDataSetModule is EIP712Upgradeable, FWSSStorage, FWSSPDPVerifier, FWSSFilecoinPayV2 {
    using LibRails for FilecoinPayV1;
    using LibRailsV2 for FilecoinPayV2;

    error UnsupportedExtraDataVariant(uint256 keysOffset);
    error StorageTermsNotEnabled(bytes32 storageTermsId);
    error UnsortedDataSetIds();
    error UnexpectedRailCount(uint256 expected, uint256 actual);
    error CDNUnsupportedCurrency(address token);

    event DataSetStorageTermsSelected(uint256 indexed dataSetId, bytes32 indexed storageTermsId);

    // Metadata key constants
    uint256 private constant METADATA_KEY_WITH_CDN_SIZE = 7;
    bytes32 private constant METADATA_KEY_WITH_CDN_HASH = keccak256("withCDN");

    FilecoinPayV1 internal immutable paymentContract;
    IERC20Metadata internal immutable usdfcTokenAddress;
    address public immutable filBeamBeneficiaryAddress;
    ServiceProviderRegistry public immutable serviceProviderRegistry;
    SessionKeyRegistry private immutable sessionKeyRegistry;

    /// @notice Configures the immutable dependencies used by dataset operations.
    /// @dev These retain the implementation-bound configuration of FWSS without adding storage.
    /// @param _paymentsContractAddress The FilecoinPay contract holding the FWSS rails.
    /// @param _pdpVerifierAddress The PDP verifier authorized to invoke FWSS callbacks.
    /// @param _usdfc The USDFC token used for payment rails.
    /// @param _filBeamBeneficiaryAddress The beneficiary of FilBeam payment rails.
    /// @param _serviceProviderRegistry The registry of approved service providers.
    /// @param _sessionKeyRegistry The registry used to verify payer signatures.
    /// @param _filecoinPayV2Address The FilecoinPayV2 contract that FWSS rails move to.
    constructor(
        address _paymentsContractAddress,
        address _pdpVerifierAddress,
        IERC20Metadata _usdfc,
        address _filBeamBeneficiaryAddress,
        ServiceProviderRegistry _serviceProviderRegistry,
        SessionKeyRegistry _sessionKeyRegistry,
        address _filecoinPayV2Address
    ) FWSSPDPVerifier(_pdpVerifierAddress) FWSSFilecoinPayV2(_filecoinPayV2Address) {
        require(_paymentsContractAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilecoinPayV1));
        paymentContract = FilecoinPayV1(_paymentsContractAddress);

        require(_usdfc != IERC20Metadata(address(0)), Errors.ZeroAddress(Errors.AddressField.USDFC));
        usdfcTokenAddress = _usdfc;

        require(_filBeamBeneficiaryAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilBeamBeneficiary));
        filBeamBeneficiaryAddress = _filBeamBeneficiaryAddress;

        require(
            _serviceProviderRegistry != ServiceProviderRegistry(address(0)),
            Errors.ZeroAddress(Errors.AddressField.ServiceProviderRegistry)
        );
        serviceProviderRegistry = _serviceProviderRegistry;

        require(
            _sessionKeyRegistry != SessionKeyRegistry(address(0)),
            Errors.ZeroAddress(Errors.AddressField.SessionKeyRegistry)
        );
        sessionKeyRegistry = _sessionKeyRegistry;

        // Verify token decimals from the USDFC token contract
        require(TOKEN_DECIMALS == _usdfc.decimals());
    }

    event DataSetServiceProviderChanged(
        uint256 indexed dataSetId, address indexed oldServiceProvider, address indexed newServiceProvider
    );

    event DataSetCreated(
        uint256 indexed dataSetId,
        uint256 indexed providerId,
        uint256 pdpRailId,
        uint256 cacheMissRailId,
        uint256 cdnRailId,
        address payer,
        address serviceProvider,
        address payee,
        string[] metadataKeys,
        string[] metadataValues
    );

    // Decode structure for data set creation extra data
    struct ServicePricing {
        uint256 pricePerTiBPerMonthNoCDN; // Price without CDN add-on (2.5 USDFC per TiB per month)
        uint256 pricePerTiBCdnEgress; // CDN egress price per TiB (usage-based)
        uint256 pricePerTiBCacheMissEgress; // Cache miss egress price per TiB (usage-based)
        IERC20 tokenAddress; // Address of the USDFC token
        uint256 epochsPerMonth; // Number of epochs in a month
        uint256 datasetFeePerMonth; // Per-dataset additive monthly fee (0.024 USDFC)
    }

    struct DataSetCreateData {
        // The address of the payer who should have signed the message
        address payer;
        // the unique ID for the client's data set
        uint256 clientDataSetId;
        // Array of metadata keys
        string[] metadataKeys;
        // Array of metadata values
        string[] metadataValues;
        // The signature bytes (v, r, s)
        bytes signature;
    }

    // Listener interface methods
    /**
     * @notice Handles data set creation by creating a payment rail
     * @dev Called by the PDPVerifier contract when a new data set is created
     * @param dataSetId The ID of the newly created data set
     * @param serviceProvider The address that creates and owns the data set
     * @param extraData Encoded data containing metadata, payer information, and signature
     */
    function dataSetCreated(uint256 dataSetId, address serviceProvider, bytes calldata extraData)
        external
        onlyPDPVerifier
    {
        // Decode the extra data to get the metadata, payer address, and signature
        uint256 len = extraData.length;
        require(len > 0, Errors.ExtraDataRequired());
        require(
            len <= MAX_CREATE_DATA_SET_EXTRA_DATA_SIZE,
            Errors.ExtraDataTooLarge(len, MAX_CREATE_DATA_SET_EXTRA_DATA_SIZE)
        );
        (DataSetCreateData memory createData, bytes32 storageTermsId, bool withStorageTerms) =
            decodeDataSetCreateData(extraData);
        StorageTermsRecord storage terms = LibStorageTerms.getRecord(storageTermsId);
        require(terms.enabled, StorageTermsNotEnabled(storageTermsId));

        // Validate the addresses
        require(createData.payer != address(0), Errors.ZeroAddress(Errors.AddressField.Payer));
        require(serviceProvider != address(0), Errors.ZeroAddress(Errors.AddressField.ServiceProvider));

        // Former workers stay mapped so existing data sets can authorize them. Create, including
        // create-and-add, must be the current worker or rotation would leave the old key valid.
        uint256 providerId = serviceProviderRegistry.getProviderIdByAddress(serviceProvider);
        require(providerId != 0, Errors.ProviderNotRegistered(serviceProvider));
        ServiceProviderRegistry.ServiceProviderInfoView memory provider =
            serviceProviderRegistry.getProvider(providerId);
        require(provider.info.isActive, Errors.ProviderNotRegistered(serviceProvider));
        require(
            serviceProvider == provider.info.serviceProvider,
            Errors.CallerNotProviderWorker(dataSetId, provider.info.serviceProvider, serviceProvider)
        );

        address payee = provider.info.payee;

        require(
            clientNonces[createData.payer][createData.clientDataSetId] == 0,
            Errors.ClientDataSetAlreadyRegistered(createData.clientDataSetId)
        );
        clientNonces[createData.payer][createData.clientDataSetId] = dataSetId;
        clientDataSets[createData.payer].push(dataSetId);

        // Verify the client's signature
        verifyCreateDataSetSignature(payee, createData, storageTermsId, withStorageTerms);

        // Initialize the DataSetInfo struct
        DataSetInfo storage info = dataSetInfo[dataSetId];
        info.payer = createData.payer;
        info.payee = payee; // Using payee address from registry
        info.serviceProvider = serviceProvider; // Set the service provider
        info.commissionBps = SERVICE_COMMISSION_BPS;
        info.clientDataSetId = createData.clientDataSetId;
        info.providerId = providerId;
        info.storageTermsId = storageTermsId;

        // Store each metadata key-value entry for this data set
        require(
            createData.metadataKeys.length == createData.metadataValues.length,
            Errors.MetadataKeyAndValueLengthMismatch(createData.metadataKeys.length, createData.metadataValues.length)
        );
        require(
            createData.metadataKeys.length <= MAX_KEYS_PER_DATASET,
            Errors.TooManyMetadataKeys(MAX_KEYS_PER_DATASET, createData.metadataKeys.length)
        );

        for (uint256 i = 0; i < createData.metadataKeys.length; i++) {
            string memory key = createData.metadataKeys[i];
            string memory value = createData.metadataValues[i];

            require(bytes(dataSetMetadata[dataSetId][key]).length == 0, Errors.DuplicateMetadataKey(dataSetId, key));
            require(
                bytes(key).length <= MAX_KEY_LENGTH,
                Errors.MetadataKeyExceedsMaxLength(i, MAX_KEY_LENGTH, bytes(key).length)
            );
            require(
                bytes(value).length <= MAX_VALUE_LENGTH,
                Errors.MetadataValueExceedsMaxLength(i, MAX_VALUE_LENGTH, bytes(value).length)
            );

            // Store the metadata key in the array for this data set
            dataSetMetadataKeys[dataSetId].push(key);

            // Store the metadata value directly
            dataSetMetadata[dataSetId][key] = value;
        }

        // Determine once whether CDN is enabled in metadata and reuse the result
        bool hasCDN = hasCDNMetadataKey(createData.metadataKeys);
        require(!hasCDN || terms.token == address(usdfcTokenAddress), CDNUnsupportedCurrency(terms.token));

        // The signed storage terms choose the payment contract; records that predate payVersion read FilecoinPayV1.
        (uint256 pdpRailId, uint256 cacheMissRailId, uint256 cdnRailId) = terms.payVersion
            == PAY_VERSION_FILECOIN_PAY_V2
            ? filecoinPayV2.createRails(
                dataSetId,
                terms.token,
                createData.payer,
                payee,
                hasCDN ? filBeamBeneficiaryAddress : address(0),
                terms.tokenDecimals
            )
            : paymentContract.createRails(
                dataSetId,
                IERC20(terms.token),
                createData.payer,
                payee,
                hasCDN ? filBeamBeneficiaryAddress : address(0),
                terms.tokenDecimals
            );

        railToDataSet[pdpRailId] = dataSetId;
        info.pdpRailId = pdpRailId;
        _recordCreationFees(info, terms.payVersion == PAY_VERSION_FILECOIN_PAY_V2, terms.tokenDecimals);
        if (hasCDN) {
            info.cacheMissRailId = cacheMissRailId;
            info.cdnRailId = cdnRailId;
        }
        // Emit event for tracking
        emit DataSetCreated(
            dataSetId,
            providerId,
            pdpRailId,
            cacheMissRailId,
            cdnRailId,
            createData.payer,
            serviceProvider,
            payee,
            createData.metadataKeys,
            createData.metadataValues
        );
        emit DataSetStorageTermsSelected(dataSetId, storageTermsId);
    }

    /// @notice Records a new data set's lifecycle reserve and the creation fee it still owes
    /// @param info The new data set
    /// @param onFilecoinPayV2 Whether the data set's rails live on FilecoinPayV2
    /// @param tokenDecimals The selected currency's precision
    function _recordCreationFees(DataSetInfo storage info, bool onFilecoinPayV2, uint8 tokenDecimals) private {
        if (onFilecoinPayV2) {
            // createRails already paid the creation fee; the reserve stays at the locked termination fee.
            info.lifecycleReserveBalance = uint96(StoragePricing.scaleAmount(TERMINATE_FEE, tokenDecimals));
            return;
        }
        info.lifecycleReserveBalance = uint96(StoragePricing.scaleAmount(LIFECYCLE_RESERVE_TARGET, tokenDecimals));
        info.pendingOneTimePayments = uint96(StoragePricing.scaleAmount(CREATE_DATA_SET_FEE, tokenDecimals));
    }

    /// @notice Clears local payment locks for PDP rails already closed on FilecoinPayV2.
    /// @dev Anyone can call this. A missing rail ends payment at detection or an earlier notice deadline.
    /// @param dataSetIds Nonzero data set IDs in strictly increasing order. Unregistered IDs are ignored.
    function sweepTerminatedRails(uint256[] calldata dataSetIds) external {
        // Allocate before newScript: the builder appends at the free memory pointer.
        uint256[] memory candidates = new uint256[](dataSetIds.length);
        uint256 count;
        uint256 previous;
        ScriptBuilder script = newScript();
        for (uint256 i; i < dataSetIds.length; ++i) {
            uint256 id = dataSetIds[i];
            require(id > previous, UnsortedDataSetIds());
            previous = id;

            DataSetInfo storage info = dataSetInfo[id];
            uint256 railId = info.pdpRailId;
            if (_isV1Rail(railId)) continue;

            // An elapsed notice alone does not mean the locks have been cleared.
            uint256 end = info.pdpEndEpoch;
            if (end != 0 && end <= block.number && !LibRailsV2.hasPdpLocks(info)) continue;

            candidates[count++] = id;
            script = script.extsload(bytes32(railId));
        }
        if (count == 0) return;

        bytes32[] memory rails = filecoinPayV2.executeScript(NONE, script.build());
        require(rails.length == count, UnexpectedRailCount(count, rails.length));

        for (uint256 i; i < count; ++i) {
            if (rails[i] == bytes32(0)) LibRailsV2.endPdpPayment(dataSetInfo[candidates[i]]);
        }
    }

    /**
     * @notice Handles data set deletion after voluntary termination or via the abandonment path.
     * @dev Called by the PDPVerifier contract when a data set is deleted.
     *      A live PDP rail can be closed here after inactivity if no termination is scheduled.
     * @param dataSetId The ID of the data set being deleted
     */
    function dataSetDeleted(
        uint256 dataSetId,
        uint256, // deletedLeafCount, - not used
        bytes calldata // extraData, - not used
    )
        external
        onlyPDPVerifier
    {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.DataSetNotRegistered(dataSetId));

        address payer = info.payer;

        // Cache before either branch clears it — needed to bound the provenPeriods loop below.
        uint256 activation = provingActivationEpoch[dataSetId];

        if (!_isV1Rail(info.pdpRailId)) {
            _closeV2RailsOnDeletion(dataSetId, info, activation);
            delete provingActivationEpoch[dataSetId];
        } else if (info.pdpEndEpoch == 0) {
            // FilecoinPayV1 abandonment forfeits pending fees and returns the reserve.
            _verifyInactivity(dataSetId);
            // abandonRails also terminates CDN rails and clears the proving activation epoch
            paymentContract.abandonRails(
                provingActivationEpoch, dataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId
            );
        } else {
            // Normal path: terminateService was already called.
            // Verify the payment window has elapsed and the rail is fully settled.
            require(block.number >= info.pdpEndEpoch, Errors.PaymentRailsNotFinalized(dataSetId, info.pdpEndEpoch));
            try paymentContract.getRail(info.pdpRailId) returns (FilecoinPayV1.RailView memory rail) {
                require(
                    rail.settledUpTo >= rail.endEpoch,
                    Errors.RailNotFullySettled(info.pdpRailId, rail.settledUpTo, rail.endEpoch)
                );
            } catch {
                // Rail is finalized (zeroed out), meaning it was already fully settled
            }
            // Terminate CDN rails if configured, giving FilBeam a graceful settle window
            if (info.cdnRailId != 0) {
                LibStoragePayments.terminateCDNRails(dataSetId, info, paymentContract);
            }
            delete provingActivationEpoch[dataSetId];
        }

        // NOTE keep clientNonces[payer][clientDataSetId] to prevent replay

        // Remove from client's dataset list
        uint256[] storage clientDataSetList = clientDataSets[payer];
        for (uint256 i = 0; i < clientDataSetList.length; i++) {
            if (clientDataSetList[i] == dataSetId) {
                // Remove this dataset from the array
                clientDataSetList[i] = clientDataSetList[clientDataSetList.length - 1];
                clientDataSetList.pop();
                break;
            }
        }

        // Clean up proving-related state
        delete provingDeadlines[dataSetId];
        delete provenThisPeriod[dataSetId];
        // The activation block precedes period zero and has no proof bitmap to clear.
        if (activation != 0 && block.number > activation) {
            uint256 lastPeriod = LibProving.provingPeriodForEpoch(activation, block.number, maxProvingPeriod);
            uint256 lastSlot = lastPeriod >> 8;
            for (uint256 slot = 0; slot <= lastSlot; slot++) {
                delete provenPeriods[dataSetId][slot];
            }
        }

        // Clean up rail mappings
        delete railToDataSet[info.pdpRailId];

        // Clean up metadata mappings
        string[] storage metadataKeys = dataSetMetadataKeys[dataSetId];
        for (uint256 i = 0; i < metadataKeys.length; i++) {
            delete dataSetMetadata[dataSetId][metadataKeys[i]];
        }
        delete dataSetMetadataKeys[dataSetId];

        // Complete cleanup
        delete dataSetAuthorizer[dataSetId];
        delete dataSetInfo[dataSetId];
    }

    /// @notice Closes an abandoned V2 PDP rail and terminates any CDN rails before deleting the data set record.
    function _closeV2RailsOnDeletion(uint256 dataSetId, DataSetInfo storage info, uint256 activation) private {
        StreamState memory rail = filecoinPayV2.pdpRail(info);
        if (RailIdLibrary.exists(rail)) {
            require(info.pdpEndEpoch == 0, Errors.PaymentRailsNotFinalized(dataSetId, info.pdpEndEpoch));
            _verifyInactivity(dataSetId);
            (uint256 payout,) = LibRailsV2.resolveHeldPayment(
                dataSetId, info, rail, provenPeriods[dataSetId], activation, maxProvingPeriod
            );
            LibRailsV2.recordPdpEnd(info);
            // Unlock the remainder before Pay can use it to cover unproven debt.
            filecoinPayV2.closePdpRail(dataSetId, info, payout, rail.available - payout);
            emit DataSetAbandoned(dataSetId, info.pdpRailId, info.cacheMissRailId, info.cdnRailId);
        }

        if (info.cdnRailId != 0) {
            filecoinPayV2.terminateCDNRails(
                dataSetId,
                LibStorageTerms.getRecord(info.storageTermsId).token,
                info.payer,
                info.payee,
                filBeamBeneficiaryAddress
            );
        }
    }

    /**
     * @notice Verifies the data set has been inactive for INACTIVITY_WINDOW.
     * @dev Layers on PDPVerifier.deleteDataSet's own gate, which restricts non-SP callers within
     *      the window. This check stops the SP themselves from using deleteDataSet to skip
     *      terminateService on an active data set.
     *      Baseline: PDPVerifier's lastProvenEpoch (initialized at creation for current data
     *      sets, updated on each proof). If 0, the data set is legacy and predates that
     *      initialization; fall back to our local provingActivationEpoch.
     *      Never-activated (activation == 0) is accepted unconditionally; PDPVerifier handles the
     *      since-activation gate.
     */
    function _verifyInactivity(uint256 dataSetId) internal view {
        uint256 activation = provingActivationEpoch[dataSetId];
        if (activation == 0) return;

        uint256 lastProvenEpoch = IPDPVerifier(pdpVerifierAddress).getDataSetLastProvenEpoch(dataSetId);
        uint256 lastActivity = lastProvenEpoch == 0 ? activation : lastProvenEpoch;
        uint256 requiredEpoch = lastActivity + PDP_INACTIVITY_WINDOW;
        require(block.number > requiredEpoch, Errors.DataSetNotAbandoned(dataSetId, requiredEpoch, block.number));
    }

    /**
     * @notice Handles data set service provider changes (currently disabled for GA)
     * @dev Storage provider changes are disabled for GA. This will be re-enabled post-GA
     * with proper client authorization. See: https://github.com/FilOzone/filecoin-services/issues/203
     * Called by the PDPVerifier contract when data set service provider is transferred.
     */
    function storageProviderChanged(
        uint256, // dataSetId
        address, // oldServiceProvider
        address, // newServiceProvider
        bytes calldata // extraData - not used
    )
        external
        view
        onlyPDPVerifier
    {
        revert Errors.StorageProviderChangesNotSupported();
    }

    /**
     * @notice Replace the data set's PDP and cache-miss rails so future settlement pays the registry payee.
     * @dev Second-step op after `changePayee`: not bundled with role rotation. Callable only by the
     *      current registry worker, so operators can rotate to a new worker first and pay retarget gas
     *      from that wallet (old worker spends nothing). Recipient is always registry payee. Does not
     *      terminate rails. Leaves the CDN rail unchanged. Reverts when the payer cannot cover lockup
     *      through the current epoch. FilecoinPayV2 data sets revert with UnsupportedPayVersion: the payee is
     *      part of a FilecoinPayV2 rail's id, so the rails cannot move this way.
     * @param dataSetId The data set whose rails to retarget
     */
    function retargetDataSetPayee(uint256 dataSetId) external {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.InvalidDataSetId(dataSetId));
        require(info.pdpEndEpoch == 0, Errors.DataSetPaymentAlreadyTerminated(dataSetId));
        require(_isV1Rail(info.pdpRailId), Errors.UnsupportedPayVersion(PAY_VERSION_FILECOIN_PAY_V2));

        ServiceProviderRegistry.ServiceProviderInfoView memory provider =
            serviceProviderRegistry.getProvider(info.providerId);
        address worker = provider.info.serviceProvider;
        require(msg.sender == worker, Errors.CallerNotProviderWorker(dataSetId, worker, msg.sender));

        address newPayee = provider.info.payee;
        require(newPayee != info.payee, Errors.DataSetPayeeAlreadyCurrent(dataSetId, info.payee));

        uint256 oldPdpRailId = info.pdpRailId;
        uint256 oldCacheMissRailId = info.cacheMissRailId;

        (uint256 newPdpRailId, uint256 newCacheMissRailId) = paymentContract.retargetRails(
            dataSetId, oldPdpRailId, oldCacheMissRailId, newPayee, info.lifecycleReserveBalance
        );

        delete railToDataSet[oldPdpRailId];
        railToDataSet[newPdpRailId] = dataSetId;
        info.pdpRailId = newPdpRailId;
        info.payee = newPayee;

        if (oldCacheMissRailId != 0) {
            info.cacheMissRailId = newCacheMissRailId;
        }
    }

    /**
     * @notice Decode extra data for data set creation
     * @param extraData The encoded extra data from PDPVerifier
     * @return decoded The decoded DataSetCreateData struct
     * @return storageTermsId Selected terms; zero for the legacy format.
     * @return withStorageTerms Whether to verify the terms-aware signed type.
     */
    function decodeDataSetCreateData(bytes calldata extraData)
        internal
        pure
        returns (DataSetCreateData memory decoded, bytes32 storageTermsId, bool withStorageTerms)
    {
        require(extraData.length >= 160, Errors.ExtraDataRequired());
        uint256 keysOffset;
        assembly ("memory-safe") {
            keysOffset := calldataload(add(extraData.offset, 64))
        }
        // Canonical ABI heads distinguish the five-field legacy and six-field terms payloads.
        require(keysOffset == 160 || keysOffset == 192, UnsupportedExtraDataVariant(keysOffset));
        (decoded.payer, decoded.clientDataSetId, decoded.metadataKeys, decoded.metadataValues, decoded.signature) =
            abi.decode(extraData, (address, uint256, string[], string[], bytes));
        withStorageTerms = keysOffset == 192;
        if (withStorageTerms) {
            assembly ("memory-safe") {
                storageTermsId := calldataload(add(extraData.offset, 160))
            }
        }
    }

    /**
     * @notice Returns true if key `withCDN` exists in `metadataKeys`.
     * @param metadataKeys The array of metadata keys
     * @return True if key exists; false otherwise.
     */
    function hasCDNMetadataKey(string[] memory metadataKeys) internal pure returns (bool) {
        for (uint256 i = 0; i < metadataKeys.length; i++) {
            bytes memory currentKeyBytes = bytes(metadataKeys[i]);
            if (
                currentKeyBytes.length == METADATA_KEY_WITH_CDN_SIZE
                    && keccak256(currentKeyBytes) == METADATA_KEY_WITH_CDN_HASH
            ) {
                return true;
            }
        }

        // Key absence means disabled
        return false;
    }

    /**
     * @notice Verifies a signature for the CreateDataSet operation
     * @param createData The decoded DataSetCreateData used to build the signature
     * @param payee The service provider address
     */
    function verifyCreateDataSetSignature(
        address payee,
        DataSetCreateData memory createData,
        bytes32 storageTermsId,
        bool withStorageTerms
    ) internal view {
        bytes32 structHash;
        if (withStorageTerms) {
            structHash = LibSignatureVerification.createDataSetWithStorageTermsStructHash(
                createData.clientDataSetId, payee, createData.metadataKeys, createData.metadataValues, storageTermsId
            );
        } else {
            structHash = LibSignatureVerification.createDataSetStructHash(
                createData.clientDataSetId, payee, createData.metadataKeys, createData.metadataValues
            );
        }
        bytes32 digest = _hashTypedDataV4(structHash);

        // Verify using the inlined signature library
        LibSignatureVerification.verifyCreateDataSetSignature(
            createData.payer, createData.signature, digest, sessionKeyRegistry
        );
    }

    /**
     * @notice Get the service pricing information
     * @return pricing A struct containing pricing details for storage and CDN/cache miss egress
     * @custom:deprecated Use `getPriceList()` on the FWSS proxy (FWSSViewModule) instead, which
     *                    returns the complete price catalogue (rates, fees, lockups) in one call.
     */
    function getServicePrice() external view returns (ServicePricing memory pricing) {
        pricing = ServicePricing({
            pricePerTiBPerMonthNoCDN: STORAGE_PRICE_PER_TIB_PER_MONTH,
            pricePerTiBCdnEgress: CDN_EGRESS_PRICE_PER_TIB,
            pricePerTiBCacheMissEgress: CACHE_MISS_EGRESS_PRICE_PER_TIB,
            tokenAddress: usdfcTokenAddress,
            epochsPerMonth: EPOCHS_PER_MONTH,
            datasetFeePerMonth: DATASET_FEE_PER_MONTH
        });
    }

    /**
     * @notice Get the effective rates after commission for both service types
     * @return serviceFee Service fee (per TiB per month)
     * @return spPayment SP payment (per TiB per month)
     * @custom:deprecated Service commission is fixed at zero; the SP receives the full storage
     *                    rate. Use `getPriceList().rates` on the FWSS proxy (FWSSViewModule)
     *                    for the canonical pricing.
     */
    function getEffectiveRates() external pure returns (uint256 serviceFee, uint256 spPayment) {
        uint256 total = STORAGE_PRICE_PER_TIB_PER_MONTH;

        serviceFee = (total * SERVICE_COMMISSION_BPS) / COMMISSION_MAX_BPS;
        spPayment = total - serviceFee;

        return (serviceFee, spPayment);
    }
}
