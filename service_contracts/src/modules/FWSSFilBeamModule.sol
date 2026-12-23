// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {Errors} from "../Errors.sol";
import {LibStoragePayments} from "../lib/LibStoragePayments.sol";
import {LibRails} from "../lib/LibRails.sol";
import {LibRailsV2} from "../lib/LibRailsV2.sol";
import {LibStorageTerms} from "../lib/LibStorageTerms.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTermsRecord} from "../lib/StorageTerms.sol";
import {FWSSStorage} from "../storage/FWSSStorage.sol";
import {FWSSFilecoinPayV2} from "../lib/FWSSFilecoinPayV2.sol";

/// @title FWSSFilBeamModule
/// @notice Manages FWSS CDN payment rails and the FilBeam controller.
contract FWSSFilBeamModule is FWSSStorage, FWSSFilecoinPayV2 {
    using LibRails for FilecoinPayV1;
    using LibRailsV2 for FilecoinPayV2;

    FilecoinPayV1 internal immutable paymentContract;

    address internal immutable filBeamBeneficiaryAddress;

    /// @notice Configures the immutable dependencies used by this module.
    /// @param _paymentsContractAddress The FilecoinPay contract holding the FWSS rails.
    /// @param _filecoinPayV2Address The FilecoinPayV2 contract that FWSS rails move to.
    /// @param _filBeamBeneficiaryAddress The beneficiary of FilBeam payment rails.
    constructor(address _paymentsContractAddress, address _filecoinPayV2Address, address _filBeamBeneficiaryAddress)
        FWSSFilecoinPayV2(_filecoinPayV2Address)
    {
        require(_paymentsContractAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilecoinPayV1));
        require(_filBeamBeneficiaryAddress != address(0), Errors.ZeroAddress(Errors.AddressField.FilBeamBeneficiary));
        paymentContract = FilecoinPayV1(_paymentsContractAddress);
        filBeamBeneficiaryAddress = _filBeamBeneficiaryAddress;
    }

    event FilBeamControllerChanged(address oldController, address newController);

    // solidity storage representation of string "withCDN"
    bytes32 private constant WITH_CDN_STRING_STORAGE_REPR =
        0x7769746843444e0000000000000000000000000000000000000000000000000e;

    string private constant METADATA_KEY_WITH_CDN = "withCDN";

    modifier onlyFilBeamController() {
        _onlyFilBeamController();
        _;
    }

    function _onlyFilBeamController() internal view {
        require(
            msg.sender == filBeamControllerAddress,
            Errors.OnlyFilBeamControllerAllowed(filBeamControllerAddress, msg.sender)
        );
    }

    /**
     * @notice Settles CDN payment rails with specified amounts
     * @dev Only callable by FilCDN (Operator) contract
     * @param dataSetId The ID of the data set
     * @param cdnAmount Amount to settle for CDN rail
     * @param cacheMissAmount Amount to settle for cache miss rail
     */
    function settleFilBeamPaymentRails(uint256 dataSetId, uint256 cdnAmount, uint256 cacheMissAmount)
        external
        onlyFilBeamController
    {
        DataSetInfo storage info = dataSetInfo[dataSetId];

        // Check if CDN rails are configured (presence of rails indicates CDN was set up)
        require(info.cdnRailId != 0 && info.cacheMissRailId != 0, Errors.InvalidDataSetId(dataSetId));

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        if (terms.payVersion == PAY_VERSION_FILECOIN_PAY_V2) {
            filecoinPayV2.settleCDNRails(
                dataSetId, terms.token, info.payer, info.payee, filBeamBeneficiaryAddress, cdnAmount, cacheMissAmount
            );
        } else {
            paymentContract.settleCDNRails(info.cdnRailId, info.cacheMissRailId, cdnAmount, cacheMissAmount);
        }
    }

    /**
     * @notice Allows users to add funds to their CDN-related payment rails
     * @param dataSetId The ID of the data set
     * @param cdnAmountToAdd Amount to add to CDN rail lockup
     * @param cacheMissAmountToAdd Amount to add to cache miss rail lockup
     */
    function topUpCDNPaymentRails(uint256 dataSetId, uint256 cdnAmountToAdd, uint256 cacheMissAmountToAdd) external {
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.pdpRailId != 0, Errors.InvalidDataSetId(dataSetId));

        // Check authorization - only payer can top up
        require(msg.sender == info.payer, Errors.CallerNotPayer(dataSetId, info.payer, msg.sender));

        // Check if CDN service is configured
        require(dataSetHasCDNMetadataKey(dataSetId), Errors.FilBeamServiceNotConfigured(dataSetId));

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        if (terms.payVersion == PAY_VERSION_FILECOIN_PAY_V2) {
            filecoinPayV2.topUpCDNRails(
                dataSetId,
                terms.token,
                info.payer,
                info.payee,
                filBeamBeneficiaryAddress,
                cdnAmountToAdd,
                cacheMissAmountToAdd
            );
        } else {
            // Check if cache miss and CDN rails are configured
            require(info.cacheMissRailId != 0 && info.cdnRailId != 0, Errors.InvalidDataSetId(dataSetId));
            paymentContract.topUpCDNRails(
                dataSetId, info.cacheMissRailId, info.cdnRailId, cacheMissAmountToAdd, cdnAmountToAdd
            );
        }
    }

    /**
     * @notice Terminates the CDN payment rails and removes the withCDN metadata
     * @dev Only callable by FilCDN (Operator) contract. FilecoinPayV1 rails keep their lockup period for FilBeam to
     * settle; FilecoinPayV2 rails end at once and return their locked balance to the payer.
     * @param dataSetId The ID of the data set
     */
    function terminateCDNService(uint256 dataSetId) external onlyFilBeamController {
        // Check if CDN service is configured
        require(deleteCDNMetadataKey(dataSetMetadataKeys[dataSetId]), Errors.FilBeamServiceNotConfigured(dataSetId));
        delete dataSetMetadata[dataSetId][METADATA_KEY_WITH_CDN];

        // Check if cache miss and CDN rails are configured
        DataSetInfo storage info = dataSetInfo[dataSetId];
        require(info.cacheMissRailId != 0, Errors.InvalidDataSetId(dataSetId));
        require(info.cdnRailId != 0, Errors.InvalidDataSetId(dataSetId));

        StorageTermsRecord storage terms = LibStorageTerms.getRecord(info.storageTermsId);
        if (terms.payVersion == PAY_VERSION_FILECOIN_PAY_V2) {
            filecoinPayV2.terminateCDNRails(dataSetId, terms.token, info.payer, info.payee, filBeamBeneficiaryAddress);
        } else {
            LibStoragePayments.terminateCDNRails(dataSetId, info, paymentContract);
        }
    }

    function transferFilBeamController(address newController) external onlyFilBeamController {
        require(newController != address(0), Errors.ZeroAddress(Errors.AddressField.FilBeamController));
        address oldController = filBeamControllerAddress;
        filBeamControllerAddress = newController;
        emit FilBeamControllerChanged(oldController, newController);
    }

    /**
     * @notice Returns true if key `withCDN` exists in the metadata keys of the data set.
     * @param dataSetId The sequential data set identifier
     * @return True if key exists; false otherwise.
     */
    function dataSetHasCDNMetadataKey(uint256 dataSetId) internal view returns (bool) {
        string[] storage metadataKeys = dataSetMetadataKeys[dataSetId];
        unchecked {
            uint256 len = metadataKeys.length;
            for (uint256 i = 0; i < len; i++) {
                string storage metadataKey = metadataKeys[i];
                bytes32 repr;
                assembly ("memory-safe") {
                    repr := sload(metadataKey.slot)
                }
                if (repr == WITH_CDN_STRING_STORAGE_REPR) {
                    return true;
                }
            }
        }
        return false;
    }

    /**
     * @notice Deletes key `withCDN` if it exists in `metadataKeys`.
     * @param metadataKeys The array of metadata keys to modify
     * @return found Whether the withCDN key was deleted
     */
    function deleteCDNMetadataKey(string[] storage metadataKeys) internal returns (bool found) {
        unchecked {
            uint256 len = metadataKeys.length;
            for (uint256 i = 0; i < len; i++) {
                string storage metadataKey = metadataKeys[i];
                bytes32 repr;
                assembly ("memory-safe") {
                    repr := sload(metadataKey.slot)
                }
                if (repr == WITH_CDN_STRING_STORAGE_REPR) {
                    metadataKeys[i] = metadataKeys[len - 1];
                    metadataKeys.pop();
                    return true;
                }
            }
        }
        return false;
    }
}
