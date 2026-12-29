// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.37;

import {FWSSAuthorizationModule} from "../../src/modules/FWSSAuthorizationModule.sol";
import {FWSSDataSetModule} from "../../src/modules/FWSSDataSetModule.sol";
import {console, Vm} from "forge-std/Test.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Cids} from "@pdp/Cids.sol";

import {CHALLENGES_PER_PROOF} from "../../src/lib/FWSSConstants.sol";
import {DataSetInfoView} from "../../src/lib/FWSSViewTypes.sol";
import {FilecoinWarmStorageServiceFixture} from "../helpers/FilecoinWarmStorageServiceFixture.sol";
import {_combinedMonthlyStorageRate} from "../helpers/StoragePricingHelpers.sol";
import {FWSSProvingModule} from "../../src/modules/FWSSProvingModule.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {LibSignatureVerification} from "../../src/lib/LibSignatureVerification.sol";
import {FilecoinWarmStorageServiceStateLibrary} from "../../src/lib/FilecoinWarmStorageServiceStateLibrary.sol";
import {CDNPaymentRailsToppedUp} from "../../src/lib/LibRails.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {Errors as PaymentsErrors} from "@fws-payments/Errors.sol";
import {MockERC20} from "../mocks/SharedMocks.sol";
import {Errors} from "../../src/Errors.sol";
import {
    CACHE_MISS_EGRESS_PRICE_PER_TIB,
    CDN_EGRESS_PRICE_PER_TIB,
    CDN_LOCKUP_PERIOD,
    DATASET_FEE_PER_EPOCH,
    DATASET_FEE_PER_MONTH,
    DEFAULT_LOCKUP_PERIOD,
    EPOCHS_PER_MONTH,
    LIFECYCLE_RESERVE_TARGET,
    STORAGE_PRICE_PER_TIB_PER_MONTH
} from "../../src/lib/PriceListUSDFC.sol";

import {PDPOffering} from "../PDPOffering.sol";

import {
    TestDataSetAuthorizer,
    RevertingDataSetAuthorizer,
    OperationDataCheckingAuthorizer,
    StatefulDataSetAuthorizer
} from "../FilecoinWarmStorageService.t.sol";

contract FWSSDataSetModuleTest is FilecoinWarmStorageServiceFixture {
    using SafeERC20 for MockERC20;
    using PDPOffering for PDPOffering.Schema;

    function testCreateDataSetCreatesRail() public {
        // Prepare ExtraData - withCDN key presence means CDN is enabled
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "true");

        // Prepare ExtraData
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 0,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            signature: FAKE_SIGNATURE
        });

        // Encode the extra data
        extraData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Client needs to approve the PDP Service to create a payment rail
        vm.startPrank(client);
        // Set operator approval for the PDP service in the FilecoinPayV1 contract
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance (1000 USDFC)
            1000e18, // lockup allowance (1000 USDFC)
            365 days // max lockup period
        );

        // Client deposits funds to the FilecoinPayV1 contract for future payments
        uint256 depositAmount = 10e18; // Sufficient funds for initial lockup and future operations
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Expect CDNPaymentRailsToppedUp event when creating the data set with CDN enabled
        vm.expectEmit(true, false, false, true);
        emit CDNPaymentRailsToppedUp(
            1, defaultCDNLockup, defaultCDNLockup, defaultCacheMissLockup, defaultCacheMissLockup
        );

        // Expect DataSetCreated event when creating the data set (with CDN rails)
        // Rail IDs: pdp=1, cacheMiss=2, cdn=3
        vm.expectEmit(true, true, true, true);
        emit FWSSDataSetModule.DataSetCreated(
            1, 1, 1, 2, 3, client, serviceProvider, serviceProvider, createData.metadataKeys, createData.metadataValues
        );

        // Create a data set as the service provider
        makeSignaturePass(client);
        vm.startPrank(serviceProvider);
        uint256 newDataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
        vm.stopPrank();

        // Get data set info
        DataSetInfoView memory dataSet = pdpServiceWithPayments.getDataSet(newDataSetId);
        uint256 pdpRailId = dataSet.pdpRailId;
        uint256 cacheMissRailId = dataSet.cacheMissRailId;
        uint256 cdnRailId = dataSet.cdnRailId;

        // Verify valid rail IDs were created
        assertTrue(pdpRailId > 0, "PDP Rail ID should be non-zero");
        assertTrue(cacheMissRailId > 0, "Cache Miss Rail ID should be non-zero");
        assertTrue(cdnRailId > 0, "CDN Rail ID should be non-zero");

        // Verify data set info was stored correctly
        assertEq(dataSet.payer, client, "Payer should be set to client");
        assertEq(dataSet.payee, serviceProvider, "Payee should be set to service provider");

        // Verify metadata was stored correctly
        (bool exists, string memory metadata) = pdpServiceWithPayments.getDataSetMetadata(newDataSetId, metadataKeys[0]);
        assertTrue(exists, "Metadata key should exist");
        assertEq(metadata, "true", "Metadata should be stored correctly");

        // Verify client data set ids
        uint256[] memory clientDataSetIds = pdpServiceWithPayments.clientDataSets(client);
        assertEq(clientDataSetIds.length, 1);
        assertEq(clientDataSetIds[0], newDataSetId);

        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), newDataSetId);

        // Verify data set info
        DataSetInfoView memory dataSetInfo = pdpServiceWithPayments.getDataSet(newDataSetId);
        assertEq(dataSetInfo.pdpRailId, pdpRailId, "PDP rail ID should match");
        assertNotEq(dataSetInfo.cacheMissRailId, 0, "Cache miss rail ID should be set");
        assertNotEq(dataSetInfo.cdnRailId, 0, "CDN rail ID should be set");
        assertEq(dataSetInfo.payer, client, "Payer should match");
        assertEq(dataSetInfo.payee, serviceProvider, "Payee should match");

        // Verify the rails in the actual FilecoinPayV1 contract
        FilecoinPayV1.RailView memory pdpRail = payments.getRail(pdpRailId);
        assertEq(address(pdpRail.token), address(mockUSDFC), "Token should be USDFC");
        assertEq(pdpRail.from, client, "From address should be client");
        assertEq(pdpRail.to, serviceProvider, "To address should be service provider");
        assertEq(pdpRail.operator, address(pdpServiceWithPayments), "Operator should be the PDP service");
        assertEq(pdpRail.validator, address(pdpServiceWithPayments), "Validator should be the PDP service");
        assertEq(pdpRail.commissionRateBps, 0, "No commission");
        assertEq(pdpRail.lockupFixed, LIFECYCLE_RESERVE_TARGET, "Lockup fixed should be lifecycle reserve target");
        assertEq(pdpRail.paymentRate, 0, "Initial payment rate should be 0");

        FilecoinPayV1.RailView memory cacheMissRail = payments.getRail(cacheMissRailId);
        assertEq(address(cacheMissRail.token), address(mockUSDFC), "Token should be USDFC");
        assertEq(cacheMissRail.from, client, "From address should be client");
        assertEq(cacheMissRail.to, serviceProvider, "To address should be service provider");
        assertEq(cacheMissRail.operator, address(pdpServiceWithPayments), "Operator should be the PDP service");
        assertEq(cacheMissRail.validator, address(0), "Validator should be empty");
        assertEq(cacheMissRail.commissionRateBps, 0, "No commission");
        assertEq(cacheMissRail.lockupFixed, defaultCacheMissLockup, "Cache miss lockup should be 0.3 USDFC");
        assertEq(cacheMissRail.paymentRate, 0, "Initial payment rate should be 0");

        FilecoinPayV1.RailView memory cdnRail = payments.getRail(cdnRailId);
        assertEq(address(cdnRail.token), address(mockUSDFC), "Token should be USDFC");
        assertEq(cdnRail.from, client, "From address should be client");
        assertEq(cdnRail.to, filBeamBeneficiary, "To address should be FilBeamBeneficiary");
        assertEq(cdnRail.operator, address(pdpServiceWithPayments), "Operator should be the PDP service");
        assertEq(cdnRail.validator, address(0), "Validator should be empty");
        assertEq(cdnRail.commissionRateBps, 0, "No commission");
        assertEq(cdnRail.lockupFixed, defaultCDNLockup, "CDN lockup should be 0.7 USDFC");
        assertEq(cdnRail.paymentRate, 0, "Initial payment rate should be 0");
    }

    function testCreateDataSetNoCDN() public {
        // Prepare ExtraData - no withCDN key means CDN is disabled
        string[] memory metadataKeys = new string[](0);
        string[] memory metadataValues = new string[](0);

        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 0,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            signature: FAKE_SIGNATURE
        });

        // Encode the extra data
        extraData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Client needs to approve the PDP Service to create a payment rail
        vm.startPrank(client);
        // Set operator approval for the PDP service in the FilecoinPayV1 contract
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance (1000 USDFC)
            1000e18, // lockup allowance (1000 USDFC)
            365 days // max lockup period
        );

        // Client deposits funds to the FilecoinPayV1 contract for future payments
        uint256 depositAmount = 10e18; // Sufficient funds for initial lockup and future operations
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Expect DataSetCreated event when creating the data set (no CDN rails)
        vm.expectEmit(true, true, true, true);
        emit FWSSDataSetModule.DataSetCreated(
            1, 1, 1, 0, 0, client, serviceProvider, serviceProvider, createData.metadataKeys, createData.metadataValues
        );

        // Create a data set as the service provider
        makeSignaturePass(client);
        vm.startPrank(serviceProvider);
        uint256 newDataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
        vm.stopPrank();

        // Get data set info
        DataSetInfoView memory dataSet = pdpServiceWithPayments.getDataSet(newDataSetId);
        assertEq(dataSet.payer, client);
        assertEq(dataSet.payee, serviceProvider);
        // Verify the commission rate was set correctly for basic service (no CDN)
        FilecoinPayV1.RailView memory pdpRail = payments.getRail(dataSet.pdpRailId);
        assertEq(pdpRail.commissionRateBps, 0, "Commission rate should be 0% for basic service (no CDN)");

        assertEq(dataSet.cacheMissRailId, 0, "Cache miss rail ID should be 0 for basic service (no CDN)");
        assertEq(dataSet.cdnRailId, 0, "CDN rail ID should be 0 for basic service (no CDN)");

        // now with session key
        vm.prank(client);
        bytes32[] memory permissions = new bytes32[](1);
        permissions[0] = CREATE_DATA_SET_TYPEHASH;
        sessionKeyRegistry.login(sessionKey1, block.timestamp, permissions, "FilecoinWarmStorageServiceTest");
        makeSignaturePass(sessionKey1);

        extraData =
            abi.encode(createData.payer, 1, createData.metadataKeys, createData.metadataValues, createData.signature);
        vm.prank(serviceProvider);
        uint256 newDataSetId2 = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);

        DataSetInfoView memory dataSet2 = pdpServiceWithPayments.getDataSet(newDataSetId2);
        assertEq(dataSet2.payer, client);
        assertEq(dataSet2.payee, serviceProvider);

        extraData =
            abi.encode(createData.payer, 2, createData.metadataKeys, createData.metadataValues, createData.signature);
        // ensure another session key would be denied
        makeSignaturePass(sessionKey2);
        vm.prank(serviceProvider);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignature.selector, client, sessionKey2));
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);

        // session key expires
        vm.warp(block.timestamp + 1);
        makeSignaturePass(sessionKey1);
        vm.prank(serviceProvider);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignature.selector, client, sessionKey1));
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);

        // cannot recreate dataset
        extraData =
            abi.encode(createData.payer, 1, createData.metadataKeys, createData.metadataValues, createData.signature);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 1));
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);

        vm.prank(client);
        pdpServiceWithPayments.terminateService(newDataSetId2);
        DataSetInfoView memory terminatedInfo = pdpServiceWithPayments.getDataSet(newDataSetId2);
        assertTrue(terminatedInfo.pdpEndEpoch > 0, "Dataset 2 should be terminated");
        // Advance block number past end epoch to allow settlement and deletion
        vm.roll(terminatedInfo.pdpEndEpoch + 1);
        // Settle the rail before deletion
        FilecoinPayV1.RailView memory rail = payments.getRail(terminatedInfo.pdpRailId);
        payments.settleRail(terminatedInfo.pdpRailId, rail.endEpoch);
        vm.prank(serviceProvider);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), newDataSetId2, "");

        // cannot recreate deleted dataset
        extraData =
            abi.encode(createData.payer, 1, createData.metadataKeys, createData.metadataValues, createData.signature);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 1));
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
    }

    function testCreateDataSetAddPieces() public {
        // Create dataset with metadataKeys/metadataValues
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Test Data Set");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client, clientDataSetId: 0, metadataKeys: dsKeys, metadataValues: dsValues, signature: FAKE_SIGNATURE
        });
        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Approvals and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance (1000 USDFC)
            1000e18, // lockup allowance (1000 USDFC)
            365 days // max lockup period
        );
        uint256 depositAmount = 10e18; // Sufficient funds for initial lockup and future operations
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Create dataset
        makeSignaturePass(client);
        vm.prank(serviceProvider); // Create dataset as service provider
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Prepare piece batches
        uint256 firstAdded = 0;
        string memory metadataShort = "metadata";
        string memory metadataLong = "metadatAmetadaTametadAtametaDatametAdatameTadatamEtadataMetadata";

        // First batch (3 pieces) with key "meta" => metadataShort
        Cids.Cid[] memory pieceData1 = new Cids.Cid[](3);
        pieceData1[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("1_0:1111")));
        pieceData1[1] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("1_1:111100000")));
        pieceData1[2] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("1_2:11110000000000")));
        string[] memory keys1 = new string[](1);
        string[] memory values1 = new string[](1);
        keys1[0] = "meta";
        values1[0] = metadataShort;
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieceData1,
            1,
            FAKE_SIGNATURE,
            keys1,
            values1
        );
        firstAdded += pieceData1.length;

        // Second batch (2 pieces) with key "meta" => metadataLong
        Cids.Cid[] memory pieceData2 = new Cids.Cid[](2);
        pieceData2[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("2_0:22222222222222222222")));
        pieceData2[1] = Cids.CommPv2FromDigest(
            0, 4, keccak256(abi.encodePacked("2_1:222222222222222222220000000000000000000000000000000000000000000"))
        );
        string[] memory keys2 = new string[](1);
        string[] memory values2 = new string[](1);
        keys2[0] = "meta";
        values2[0] = metadataLong;
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieceData2,
            2,
            FAKE_SIGNATURE,
            keys2,
            values2
        );
        firstAdded += pieceData2.length;

        // now with session keys
        bytes32[] memory permissions = new bytes32[](1);
        permissions[0] = ADD_PIECES_TYPEHASH;
        vm.prank(client);
        sessionKeyRegistry.login(sessionKey1, block.timestamp, permissions, "FilecoinWarmStorageServiceTest");

        makeSignaturePass(sessionKey1);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieceData2,
            3,
            FAKE_SIGNATURE,
            keys2,
            values2
        );
        firstAdded += pieceData2.length;

        // unauthorized session key reverts
        makeSignaturePass(sessionKey2);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignature.selector, client, sessionKey2));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieceData2,
            4,
            FAKE_SIGNATURE,
            keys2,
            values2
        );

        // expired session key reverts
        vm.warp(block.timestamp + 1);
        makeSignaturePass(sessionKey1);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignature.selector, client, sessionKey1));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieceData2,
            5,
            FAKE_SIGNATURE,
            keys2,
            values2
        );
    }

    // Minimum Funds Validation Tests
    function testInsufficientFunds_BelowMinimum() public {
        // Setup: Client with insufficient funds (below 0.62 USDFC minimum = 0.12 dataset fee + 0.50 lifecycle reserve)
        address insufficientClient = makeAddr("insufficientClient");
        uint256 insufficientAmount = 12e16; // 0.12 USDFC (below 0.62 minimum)

        // Transfer tokens from test contract to the test client
        mockUSDFC.safeTransfer(insufficientClient, insufficientAmount);

        vm.startPrank(insufficientClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), insufficientAmount);
        payments.deposit(mockUSDFC, insufficientClient, insufficientAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Insufficient Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: insufficientClient,
            clientDataSetId: 999,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        uint256 required = DATASET_FEE_PER_MONTH + LIFECYCLE_RESERVE_TARGET;

        // Expect revert with InsufficientLockupFunds error
        makeSignaturePass(insufficientClient);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientLockupFunds.selector, insufficientClient, required, insufficientAmount
            )
        );
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
    }

    function testInsufficientFunds_ExactMinimum() public {
        // Setup: Client with exactly the minimum funds (0.62 USDFC = 0.12 dataset fee + 0.50 lifecycle reserve)
        address exactClient = makeAddr("exactClient");
        uint256 exactAmount = DATASET_FEE_PER_MONTH + LIFECYCLE_RESERVE_TARGET; // Exactly 0.62 USDFC

        // Transfer tokens from test contract to the test client
        mockUSDFC.safeTransfer(exactClient, exactAmount);

        vm.startPrank(exactClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), exactAmount);
        payments.deposit(mockUSDFC, exactClient, exactAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Exact Minimum Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: exactClient,
            clientDataSetId: 1000,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Should succeed with exact minimum
        makeSignaturePass(exactClient);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Verify dataset was created
        assertEq(dataSetId, 1, "Dataset should be created with exact minimum funds");
    }

    function testInsufficientFunds_JustAboveMinimum() public {
        // Setup: Client with slightly more than minimum (0.621 USDFC)
        address aboveMinClient = makeAddr("aboveMinClient");
        uint256 aboveMinAmount = DATASET_FEE_PER_MONTH + LIFECYCLE_RESERVE_TARGET + 1e15; // 0.621 USDFC

        // Transfer tokens from test contract to the test client
        mockUSDFC.safeTransfer(aboveMinClient, aboveMinAmount);

        vm.startPrank(aboveMinClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), aboveMinAmount);
        payments.deposit(mockUSDFC, aboveMinClient, aboveMinAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Above Minimum Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: aboveMinClient,
            clientDataSetId: 1001,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Should succeed with funds above minimum
        makeSignaturePass(aboveMinClient);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Verify dataset was created
        assertEq(dataSetId, 1, "Dataset should be created with above-minimum funds");
    }

    function testInsufficientFunds_AddPiecesFailsImmediately() public {
        // Test that adding pieces fails immediately when client has insufficient funds
        // for the new lockup amount. This validates that updatePaymentRates is called
        // in piecesAdded rather than waiting until nextProvingPeriod.

        // Setup: Client with minimal funds - just enough to create an empty dataset
        address limitedClient = makeAddr("limitedClient");
        uint256 limitedAmount = DATASET_FEE_PER_MONTH + LIFECYCLE_RESERVE_TARGET + 1e15; // 0.621 USDFC

        mockUSDFC.safeTransfer(limitedClient, limitedAmount);

        vm.startPrank(limitedClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), limitedAmount);
        payments.deposit(mockUSDFC, limitedClient, limitedAmount);
        vm.stopPrank();

        // Create dataset - should succeed with minimal funds
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Limited Funds Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: limitedClient,
            clientDataSetId: 1001,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        makeSignaturePass(limitedClient);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
        assertEq(dataSetId, 1, "Dataset should be created successfully");

        // Prepare a large piece - 1 TiB would cost 2.5 USDFC/month, way more than client has
        // height=35 means 2^35 leaves × 32 bytes = 1 TiB
        Cids.Cid[] memory largePieceData = new Cids.Cid[](1);
        largePieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256(abi.encodePacked("large_piece")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // Attempt to add piece should fail immediately due to insufficient funds
        // The error comes from FilecoinPayV1's modifyRailPayment when lockup check fails
        makeSignaturePass(limitedClient);
        vm.expectRevert(); // Reverts with "invariant failure: insufficient funds to cover lockup after function execution"
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, largePieceData, 1, FAKE_SIGNATURE, keys, values
        );
    }

    function testAddPieces_RateUpdatedImmediately() public {
        // Test that payment rates are updated immediately when pieces are added,
        // not deferred to nextProvingPeriod.

        // Setup: Client with sufficient funds
        address testClient = makeAddr("rateUpdateClient");
        uint256 depositAmount = 100e18; // 100 USDFC - plenty of funds

        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Create dataset
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Rate Update Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 1002,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        makeSignaturePass(testClient);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Get initial rail info (should be at minimum rate for empty dataset)
        DataSetInfoView memory dataSetInfo = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 railId = dataSetInfo.pdpRailId;

        // Get initial rate
        FilecoinPayV1.RailView memory initialRail = payments.getRail(railId);
        uint256 initialRate = initialRail.paymentRate;

        // Add a large piece (1 TiB = height 35)
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256(abi.encodePacked("1tib_piece")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        makeSignaturePass(testClient);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, 1, FAKE_SIGNATURE, keys, values
        );

        // Get rate after adding piece - should be updated immediately, not waiting for nextProvingPeriod
        FilecoinPayV1.RailView memory railAfterAdd = payments.getRail(railId);
        uint256 rateAfterAdd = railAfterAdd.paymentRate;

        // Rate should have increased (1 TiB costs ~2.5 USDFC/month, much more than minimum 0.06)
        assertGt(rateAfterAdd, initialRate, "Rate should increase immediately after adding piece");
    }

    function testUpdatePaymentRates_PiecesAddedUsesRawSize() public {
        address payer = makeAddr("rawSizeClient");
        mockUSDFC.safeTransfer(payer, 100e18);
        vm.startPrank(payer);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 100e18);
        payments.deposit(mockUSDFC, payer, 100e18);
        vm.stopPrank();

        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Raw Size Test");
        bytes memory createData = abi.encode(payer, uint256(7001), dsKeys, dsValues, FAKE_SIGNATURE);
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        uint256 dataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), createData);

        // height=35, padding=0: 1<<30 leaves, well above the floor crossover.
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("raw_size_piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            0,
            pieceData,
            1,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        uint256 actualRate = payments.getRail(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId).paymentRate;
        uint256 expectedRate = _combinedMonthlyStorageRate(Cids.leafCountToRawSize(leafCount));
        uint256 buggyRate = _combinedMonthlyStorageRate(leafCount * 32);

        assertEq(actualRate, expectedRate, "rail rate should use combined monthly raw-size pricing");
        assertLt(actualRate, buggyRate, "raw-size rate must be lower than the Fr32-size rate");
    }

    // Operator Approval Validation Tests
    function testOperatorApproval_NotApproved() public {
        // Setup: Client with sufficient funds but no operator approval
        address testClient = makeAddr("testClient");
        uint256 depositAmount = 10e18; // 10 USDFC (plenty of funds)

        // Transfer tokens and deposit
        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        // Don't set operator approval (or explicitly set to false)
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), false, 0, 0, 0);
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Not Approved Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 2000,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Expect revert with OperatorNotApproved error
        makeSignaturePass(testClient);
        vm.expectRevert(
            abi.encodeWithSelector(Errors.OperatorNotApproved.selector, testClient, address(pdpServiceWithPayments))
        );
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
    }

    function testOperatorApproval_InsufficientRateAllowance() public {
        // Setup: Client with sufficient funds but insufficient rate allowance
        address testClient = makeAddr("testClient2");
        uint256 depositAmount = 10e18; // 10 USDFC (plenty of funds)

        uint256 minimumRatePerEpoch = DATASET_FEE_PER_EPOCH;
        uint256 insufficientRateAllowance = minimumRatePerEpoch - 1; // Just below minimum

        // Transfer tokens and set up approvals
        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        // Set operator approval with insufficient rate allowance
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            insufficientRateAllowance, // rate allowance too low
            1000e18, // lockup allowance sufficient
            365 days // max lockup period sufficient
        );
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Insufficient Rate Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 2001,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Expect revert with InsufficientRateAllowance error
        makeSignaturePass(testClient);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientRateAllowance.selector,
                testClient,
                address(pdpServiceWithPayments),
                insufficientRateAllowance,
                0, // rateUsage is 0 initially
                minimumRatePerEpoch
            )
        );
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
    }

    function testOperatorApproval_InsufficientLockupAllowance() public {
        // Setup: Client with sufficient funds but insufficient lockup allowance
        address testClient = makeAddr("testClient3");
        uint256 depositAmount = 10e18; // 10 USDFC (plenty of funds)

        uint256 lockupRequired = DATASET_FEE_PER_MONTH + LIFECYCLE_RESERVE_TARGET;
        uint256 insufficientLockupAllowance = lockupRequired - 1; // Just below required

        // Transfer tokens and set up approvals
        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        // Set operator approval with insufficient lockup allowance
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance sufficient
            insufficientLockupAllowance, // lockup allowance too low
            365 days // max lockup period sufficient
        );
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Insufficient Lockup Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 2002,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Expect revert with InsufficientLockupAllowance error
        makeSignaturePass(testClient);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientLockupAllowance.selector,
                testClient,
                address(pdpServiceWithPayments),
                insufficientLockupAllowance,
                0, // lockupUsage is 0 initially
                lockupRequired
            )
        );
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
    }

    function testOperatorApproval_InsufficientMaxLockupPeriod() public {
        // Setup: Client with sufficient funds but insufficient max lockup period
        address testClient = makeAddr("testClient4");
        uint256 depositAmount = 10e18; // 10 USDFC (plenty of funds)

        uint256 defaultLockupPeriod = DEFAULT_LOCKUP_PERIOD;
        uint256 insufficientMaxLockupPeriod = defaultLockupPeriod - 1; // Just below required

        // Transfer tokens and set up approvals
        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        // Set operator approval with insufficient max lockup period
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance sufficient
            1000e18, // lockup allowance sufficient
            insufficientMaxLockupPeriod // max lockup period too low
        );
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Insufficient Period Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 2003,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Expect revert with InsufficientMaxLockupPeriod error
        makeSignaturePass(testClient);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientMaxLockupPeriod.selector,
                testClient,
                address(pdpServiceWithPayments),
                insufficientMaxLockupPeriod,
                defaultLockupPeriod
            )
        );
        vm.prank(serviceProvider);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);
    }

    function testOperatorApproval_AllSufficient() public {
        // Setup: Client with all approvals sufficient
        address testClient = makeAddr("testClient5");
        uint256 depositAmount = 10e18; // 10 USDFC (plenty of funds)

        // Transfer tokens and set up sufficient approvals
        mockUSDFC.safeTransfer(testClient, depositAmount);

        vm.startPrank(testClient);
        // Set operator approval with all sufficient values
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true, // approved
            1000e18, // rate allowance more than sufficient
            1000e18, // lockup allowance more than sufficient
            365 days // max lockup period more than sufficient
        );
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, testClient, depositAmount);
        vm.stopPrank();

        // Prepare dataset creation data
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "All Sufficient Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: testClient,
            clientDataSetId: 2004,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Should succeed with all approvals sufficient
        makeSignaturePass(testClient);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Verify dataset was created
        assertEq(dataSetId, 1, "Dataset should be created with sufficient approvals");
    }

    /**
     * @notice Test successful service provider change between two approved providers
     * @dev Verifies only the data set's payee is updated, event is emitted, and serviceProviderRegistry state is unchanged.
     */
    // NOTE: Disabled for GA - Storage provider changes are not permitted
    // See: https://github.com/FilOzone/filecoin-services/issues/203
    function testServiceProviderChangedSuccessDecoupled() public {
        // Create a data set with sp1 as the service provider
        uint256 testDataSetId = createDataSetForServiceProviderTest(sp1, client, "Test Data Set");

        // Change service provider from sp1 to sp2 should revert
        bytes memory testExtraData = new bytes(0);
        vm.prank(sp2);
        vm.expectRevert(abi.encodeWithSelector(Errors.StorageProviderChangesNotSupported.selector));
        mockPDPVerifier.changeDataSetServiceProvider(testDataSetId, sp2, address(pdpServiceWithPayments), testExtraData);
    }

    /**
     * @notice Test service provider change reverts if new service provider is zero address
     */
    // NOTE: The mock PDPVerifier checks for zero address before calling the listener
    function testServiceProviderChangedRevertsIfNewServiceProviderZeroAddress() public {
        uint256 testDataSetId = createDataSetForServiceProviderTest(sp1, client, "Test Data Set");
        bytes memory testExtraData = new bytes(0);
        vm.prank(sp1);
        vm.expectRevert("New service provider cannot be zero address");
        mockPDPVerifier.changeDataSetServiceProvider(
            testDataSetId, address(0), address(pdpServiceWithPayments), testExtraData
        );
    }

    /**
     * @notice Test service provider change reverts (feature not yet supported)
     */
    // NOTE: Disabled for GA - Storage provider changes are not permitted
    // See: https://github.com/FilOzone/filecoin-services/issues/203
    function testServiceProviderChangedRevertsIfOldServiceProviderMismatch() public {
        uint256 testDataSetId = createDataSetForServiceProviderTest(sp1, client, "Test Data Set");
        bytes memory testExtraData = new bytes(0);
        // Call directly as PDPVerifier - should now revert before validation
        vm.prank(address(mockPDPVerifier));
        vm.expectRevert(abi.encodeWithSelector(Errors.StorageProviderChangesNotSupported.selector));
        FWSSDataSetModule(address(pdpServiceWithPayments))
            .storageProviderChanged(testDataSetId, sp2, sp2, testExtraData);
    }

    /**
     * @notice Test service provider change reverts if called by unauthorized address
     */
    // NOTE: This test for the onlyPDPVerifier modifier validation remains important
    function testServiceProviderChangedRevertsIfUnauthorizedCaller() public {
        uint256 testDataSetId = createDataSetForServiceProviderTest(sp1, client, "Test Data Set");
        bytes memory testExtraData = new bytes(0);
        // Call directly as sp2 (not PDPVerifier) - should fail on modifier before main revert
        vm.prank(sp2);
        vm.expectRevert(abi.encodeWithSelector(Errors.OnlyPDPVerifierAllowed.selector, address(mockPDPVerifier), sp2));
        FWSSDataSetModule(address(pdpServiceWithPayments))
            .storageProviderChanged(testDataSetId, sp1, sp2, testExtraData);
    }

    /**
     * @notice Test service provider change works with arbitrary extra data
     */
    // NOTE: Disabled for GA - Storage provider changes are not permitted
    // See: https://github.com/FilOzone/filecoin-services/issues/203
    function testServiceProviderChangedWithArbitraryExtraData() public {
        uint256 testDataSetId = createDataSetForServiceProviderTest(sp1, client, "Test Data Set");
        // Use arbitrary extra data
        bytes memory testExtraData = abi.encode("arbitrary", 123, address(this));
        vm.prank(sp2);
        vm.expectRevert(abi.encodeWithSelector(Errors.StorageProviderChangesNotSupported.selector));
        mockPDPVerifier.changeDataSetServiceProvider(testDataSetId, sp2, address(pdpServiceWithPayments), testExtraData);
    }

    // Data Set Metadata Storage Tests
    function testDataSetMetadataStorage() public {
        // Create a data set with metadata
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("label", "Test Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // read metadata key and value from contract
        (bool exists, string memory storedMetadata) =
            pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[0]);
        (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);

        // Verify the stored metadata matches what we set
        assertTrue(exists, "Metadata key should exist");
        assertEq(storedMetadata, string(metadataValues[0]), "Stored metadata value should match");
        assertEq(storedKeys.length, 1, "Should have one metadata key");
        assertEq(storedKeys[0], metadataKeys[0], "Stored metadata key should match");
    }

    function testDataSetMetadataEmpty() public {
        string[] memory metadataKeys = new string[](0);
        string[] memory metadataValues = new string[](0);
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Verify no metadata is stored
        (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);
        assertEq(storedKeys.length, 0, "Should have no metadata keys");
    }

    function testDataSetMetadataStorageMultipleKeys() public {
        // Create a data set with multiple metadata entries
        string[] memory metadataKeys = new string[](3);
        string[] memory metadataValues = new string[](3);

        metadataKeys[0] = "label";
        metadataValues[0] = "Test Metadata 1";

        metadataKeys[1] = "description";
        metadataValues[1] = "Test Description";

        metadataKeys[2] = "version";
        metadataValues[2] = "1.0.0";

        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Verify all metadata keys and values
        for (uint256 i = 0; i < metadataKeys.length; i++) {
            (bool exists, string memory storedMetadata) =
                pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[i]);
            assertTrue(exists, "Metadata key should exist");
            assertEq(
                storedMetadata,
                metadataValues[i],
                string(abi.encodePacked("Stored metadata for ", metadataKeys[i], " should match"))
            );
        }
        (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);
        assertEq(storedKeys.length, metadataKeys.length, "Should have correct number of metadata keys");
        for (uint256 i = 0; i < metadataKeys.length; i++) {
            bool found = false;
            for (uint256 j = 0; j < storedKeys.length; j++) {
                if (keccak256(abi.encodePacked(storedKeys[j])) == keccak256(abi.encodePacked(metadataKeys[i]))) {
                    found = true;
                    break;
                }
            }
            assertTrue(found, string(abi.encodePacked("Metadata key ", metadataKeys[i], " should be stored")));
        }
    }

    function testDataSetMetadataStorageMultipleDataSets() public {
        // Create multiple proof sets with metadata
        (string[] memory metadataKeys1, string[] memory metadataValues1) = _getSingleMetadataKV("label", "Data Set 1");
        (string[] memory metadataKeys2, string[] memory metadataValues2) = _getSingleMetadataKV("label", "Data Set 2");

        uint256 dataSetId1 = createDataSetForClient(sp1, client, metadataKeys1, metadataValues1);
        uint256 dataSetId2 = createDataSetForClient(sp2, client, metadataKeys2, metadataValues2);

        // Verify metadata for first data set
        (bool exists1, string memory storedMetadata1) =
            pdpServiceWithPayments.getDataSetMetadata(dataSetId1, metadataKeys1[0]);
        assertTrue(exists1, "First dataset metadata key should exist");
        assertEq(storedMetadata1, string(metadataValues1[0]), "Stored metadata for first data set should match");

        // Verify metadata for second data set
        (bool exists2, string memory storedMetadata2) =
            pdpServiceWithPayments.getDataSetMetadata(dataSetId2, metadataKeys2[0]);
        assertTrue(exists2, "Second dataset metadata key should exist");
        assertEq(storedMetadata2, string(metadataValues2[0]), "Stored metadata for second data set should match");
    }

    function testDataSetMetadataKeyLengthBoundaries() public {
        // Test key lengths: just below max (31), at max (32), and exceeding max (33)
        uint256[] memory keyLengths = new uint256[](3);
        keyLengths[0] = 31; // Just below max
        keyLengths[1] = 32; // At max
        keyLengths[2] = 33; // Exceeds max

        for (uint256 i = 0; i < keyLengths.length; i++) {
            uint256 keyLength = keyLengths[i];
            (string[] memory metadataKeys, string[] memory metadataValues) =
                _getSingleMetadataKV(_makeStringOfLength(keyLength), "Test Metadata");

            if (keyLength <= 32) {
                // Should succeed for valid lengths
                uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

                // Verify the metadata is stored correctly
                (bool exists, string memory storedMetadata) =
                    pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[0]);
                assertTrue(exists, "Metadata key should exist");
                assertEq(
                    storedMetadata,
                    string(metadataValues[0]),
                    string.concat("Stored metadata value should match for key length ", Strings.toString(keyLength))
                );

                // Verify the metadata key is stored
                (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);
                assertEq(storedKeys.length, 1, "Should have one metadata key");
                assertEq(
                    storedKeys[0],
                    metadataKeys[0],
                    string.concat("Stored metadata key should match for key length ", Strings.toString(keyLength))
                );
            } else {
                // Should fail for exceeding max
                bytes memory encodedData = prepareDataSetForClient(sp1, client, metadataKeys, metadataValues);
                vm.prank(sp1);
                vm.expectRevert(abi.encodeWithSelector(Errors.MetadataKeyExceedsMaxLength.selector, 0, 32, keyLength));
                mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedData);
            }
        }
    }

    function testDataSetMetadataValueLengthBoundaries() public {
        // Test value lengths: just below max, at max, and exceeding max
        uint256[] memory valueLengths = new uint256[](3);
        valueLengths[0] = MAX_VALUE_LENGTH - 1; // Just below max
        valueLengths[1] = MAX_VALUE_LENGTH; // At max
        valueLengths[2] = MAX_VALUE_LENGTH + 1; // Exceeds max

        for (uint256 i = 0; i < valueLengths.length; i++) {
            uint256 valueLength = valueLengths[i];
            string[] memory metadataKeys = new string[](1);
            string[] memory metadataValues = new string[](1);
            metadataKeys[0] = "key";
            metadataValues[0] = _makeStringOfLength(valueLength);

            if (valueLength <= MAX_VALUE_LENGTH) {
                // Should succeed for valid lengths
                uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

                // Verify the metadata is stored correctly
                (bool exists, string memory storedMetadata) =
                    pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[0]);
                assertTrue(exists, "Metadata key should exist");
                assertEq(
                    storedMetadata,
                    metadataValues[0],
                    string.concat("Stored metadata value should match for value length ", Strings.toString(valueLength))
                );

                // Verify the metadata key is stored
                (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);
                assertEq(storedKeys.length, 1, "Should have one metadata key");
                assertEq(
                    storedKeys[0],
                    metadataKeys[0],
                    string.concat("Stored metadata key should match for value length ", Strings.toString(valueLength))
                );
            } else {
                // Should fail for exceeding max
                bytes memory encodedData = prepareDataSetForClient(sp1, client, metadataKeys, metadataValues);
                vm.prank(sp1);
                vm.expectRevert(
                    abi.encodeWithSelector(
                        Errors.MetadataValueExceedsMaxLength.selector, 0, MAX_VALUE_LENGTH, valueLength
                    )
                );
                mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedData);
            }
        }
    }

    function testDataSetMetadataKeyCountBoundaries() public {
        // Test key counts: just below max (MAX_KEYS_PER_DATASET - 1), at max, and exceeding max
        uint256[] memory keyCounts = new uint256[](3);
        keyCounts[0] = MAX_KEYS_PER_DATASET - 1; // Just below max
        keyCounts[1] = MAX_KEYS_PER_DATASET; // At max
        keyCounts[2] = MAX_KEYS_PER_DATASET + 1; // Exceeds max

        for (uint256 testIdx = 0; testIdx < keyCounts.length; testIdx++) {
            uint256 keyCount = keyCounts[testIdx];
            string[] memory metadataKeys = new string[](keyCount);
            string[] memory metadataValues = new string[](keyCount);

            for (uint256 i = 0; i < keyCount; i++) {
                metadataKeys[i] = string.concat("key", Strings.toString(i));
                metadataValues[i] = _makeStringOfLength(32);
            }

            if (keyCount <= MAX_KEYS_PER_DATASET) {
                // Should succeed for valid counts
                uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

                // Verify all metadata keys and values
                for (uint256 i = 0; i < metadataKeys.length; i++) {
                    (bool exists, string memory storedMetadata) =
                        pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[i]);
                    assertTrue(exists, string.concat("Key ", metadataKeys[i], " should exist"));
                    assertEq(
                        storedMetadata,
                        metadataValues[i],
                        string.concat("Stored metadata for ", metadataKeys[i], " should match")
                    );
                }

                (string[] memory storedKeys,) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId);
                assertEq(
                    storedKeys.length,
                    metadataKeys.length,
                    string.concat("Should have ", Strings.toString(keyCount), " metadata keys")
                );

                // Verify all keys are stored
                for (uint256 i = 0; i < metadataKeys.length; i++) {
                    bool found = false;
                    for (uint256 j = 0; j < storedKeys.length; j++) {
                        if (keccak256(bytes(storedKeys[j])) == keccak256(bytes(metadataKeys[i]))) {
                            found = true;
                            break;
                        }
                    }
                    assertTrue(found, string.concat("Metadata key ", metadataKeys[i], " should be stored"));
                }
            } else {
                // Should fail for exceeding max
                bytes memory encodedData = prepareDataSetForClient(sp1, client, metadataKeys, metadataValues);
                vm.prank(sp1);
                vm.expectRevert(
                    abi.encodeWithSelector(Errors.TooManyMetadataKeys.selector, MAX_KEYS_PER_DATASET, keyCount)
                );
                mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedData);
            }
        }
    }

    function testDataSetMetaDataWithAllBoundaries() public {
        // Create metadata with max keys, each with max key and value lengths
        uint256[] memory keyCounts = new uint256[](3);
        keyCounts[0] = MAX_KEYS_PER_DATASET - 1; // Just below max
        keyCounts[1] = MAX_KEYS_PER_DATASET; // At max
        keyCounts[2] = MAX_KEYS_PER_DATASET + 4; // Exceeds max

        for (uint256 testIdx = 0; testIdx < keyCounts.length; testIdx++) {
            uint256 keyCount = keyCounts[testIdx];
            string[] memory metadataKeys = new string[](keyCount);
            string[] memory metadataValues = new string[](keyCount);

            for (uint256 i = 0; i < keyCount; i++) {
                //key must be unique with length 32 bytes
                metadataKeys[i] = _generateKey(i);
                assertEq(bytes(metadataKeys[i]).length, 32, "Key length should be 32 bytes");
                // Max key and value lengths
                metadataValues[i] = _makeStringOfLength(MAX_VALUE_LENGTH);
            }

            if (keyCount <= MAX_KEYS_PER_DATASET) {
                // Should succeed for valid counts
                uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

                // Verify all metadata keys and values
                for (uint256 i = 0; i < metadataKeys.length; i++) {
                    (bool exists, string memory storedMetadata) =
                        pdpServiceWithPayments.getDataSetMetadata(dataSetId, metadataKeys[i]);
                    assertTrue(exists, string.concat("Key ", metadataKeys[i], " should exist"));
                    assertEq(
                        storedMetadata,
                        metadataValues[i],
                        string.concat("Stored metadata for ", metadataKeys[i], " should match")
                    );
                }
            } else {
                // Should fail for exceeding max
                bytes memory encodedData = prepareDataSetForClient(sp1, client, metadataKeys, metadataValues);
                vm.prank(sp1);
                vm.expectRevert(
                    abi.encodeWithSelector(Errors.TooManyMetadataKeys.selector, MAX_KEYS_PER_DATASET, keyCount)
                );
                mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedData);
            }
        }
    }

    function testPieceMetadataKeyLengthBoundaries() public {
        uint256 pieceId = 42;

        // Test key lengths: just below max (31), at max (32), and exceeding max (33)
        uint256[] memory keyLengths = new uint256[](3);
        keyLengths[0] = 31; // Just below max
        keyLengths[1] = 32; // At max
        keyLengths[2] = 33; // Exceeds max

        for (uint256 i = 0; i < keyLengths.length; i++) {
            uint256 keyLength = keyLengths[i];
            string[] memory keys = new string[](1);
            string[] memory values = new string[](1);
            keys[0] = _makeStringOfLength(keyLength);
            values[0] = "dog.jpg";

            // Create dataset
            (string[] memory metadataKeys, string[] memory metadataValues) =
                _getSingleMetadataKV("label", "Test Root Metadata");
            uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

            Cids.Cid[] memory pieceData = new Cids.Cid[](1);
            pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

            // Convert to per-piece format
            string[][] memory allKeys = new string[][](1);
            string[][] memory allValues = new string[][](1);
            allKeys[0] = keys;
            allValues[0] = values;
            bytes memory encodedData = abi.encode(pieceId + i + 3000, allKeys, allValues, FAKE_SIGNATURE);

            if (keyLength <= 32) {
                // Should succeed for valid lengths
                vm.expectEmit(true, false, false, true);
                emit FWSSAuthorizationModule.PieceAdded(dataSetId, pieceId + i, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(abi.encodeWithSelector(Errors.MetadataKeyExceedsMaxLength.selector, 0, 32, keyLength));
                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            }
        }
    }

    function testPieceMetadataValueLengthBoundaries() public {
        uint256 pieceId = 42;

        // Test value lengths: just below max, at max, and exceeding max
        uint256[] memory valueLengths = new uint256[](3);
        valueLengths[0] = MAX_VALUE_LENGTH - 1; // Just below max
        valueLengths[1] = MAX_VALUE_LENGTH; // At max
        valueLengths[2] = MAX_VALUE_LENGTH + 1; // Exceeds max

        for (uint256 i = 0; i < valueLengths.length; i++) {
            uint256 valueLength = valueLengths[i];
            string[] memory keys = new string[](1);
            string[] memory values = new string[](1);
            keys[0] = "filename";
            values[0] = _makeStringOfLength(valueLength);

            // Create dataset
            (string[] memory metadataKeys, string[] memory metadataValues) =
                _getSingleMetadataKV("label", "Test Root Metadata");
            uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

            Cids.Cid[] memory pieceData = new Cids.Cid[](1);
            pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

            // Convert to per-piece format
            string[][] memory allKeys = new string[][](1);
            string[][] memory allValues = new string[][](1);
            allKeys[0] = keys;
            allValues[0] = values;
            bytes memory encodedData = abi.encode(pieceId + i + 4000, allKeys, allValues, FAKE_SIGNATURE);

            if (valueLength <= MAX_VALUE_LENGTH) {
                // Should succeed for valid lengths
                vm.expectEmit(true, false, false, true);
                emit FWSSAuthorizationModule.PieceAdded(dataSetId, pieceId + i, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(
                    abi.encodeWithSelector(
                        Errors.MetadataValueExceedsMaxLength.selector, 0, MAX_VALUE_LENGTH, valueLength
                    )
                );
                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            }
        }
    }

    function testPieceMetadataKeyCountBoundaries() public {
        uint256 pieceId = 42;

        // Test key counts: just below max, at max, and exceeding max
        uint256[] memory keyCounts = new uint256[](3);
        keyCounts[0] = MAX_KEYS_PER_PIECE - 1; // Just below max
        keyCounts[1] = MAX_KEYS_PER_PIECE; // At max
        keyCounts[2] = MAX_KEYS_PER_PIECE + 1; // Exceeds max

        for (uint256 testIdx = 0; testIdx < keyCounts.length; testIdx++) {
            uint256 keyCount = keyCounts[testIdx];
            string[] memory keys = new string[](keyCount);
            string[] memory values = new string[](keyCount);

            for (uint256 i = 0; i < keyCount; i++) {
                keys[i] = string.concat("key", Strings.toString(i));
                values[i] = string.concat("value", Strings.toString(i));
            }

            // Create dataset
            (string[] memory metadataKeys, string[] memory metadataValues) =
                _getSingleMetadataKV("label", "Test Root Metadata");
            uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

            Cids.Cid[] memory pieceData = new Cids.Cid[](1);
            pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

            // Convert to per-piece format
            string[][] memory allKeys = new string[][](1);
            string[][] memory allValues = new string[][](1);
            allKeys[0] = keys;
            allValues[0] = values;
            bytes memory encodedData = abi.encode(pieceId + testIdx + 5000, allKeys, allValues, FAKE_SIGNATURE);

            if (keyCount <= MAX_KEYS_PER_PIECE) {
                // Should succeed for valid counts
                vm.expectEmit(true, false, false, true);
                emit FWSSAuthorizationModule.PieceAdded(dataSetId, pieceId + testIdx, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + testIdx, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(
                    abi.encodeWithSelector(Errors.TooManyMetadataKeys.selector, MAX_KEYS_PER_PIECE, keyCount)
                );
                vm.prank(address(mockPDPVerifier));
                FWSSAuthorizationModule(address(pdpServiceWithPayments))
                    .piecesAdded(dataSetId, pieceId + testIdx, pieceData, encodedData);
            }
        }
    }

    function testPieceMetadataAllBoundaries() public {
        uint256 pieceId = 42;

        // Helper to create a dataset
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Parameters
        uint256 totalPieces = 5;

        // --- Phase 1: all pieces within limits ---
        {
            Cids.Cid[] memory pieceData = new Cids.Cid[](totalPieces);
            string[][] memory allKeys = new string[][](totalPieces);
            string[][] memory allValues = new string[][](totalPieces);

            for (uint256 p = 0; p < totalPieces; p++) {
                pieceData[p] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file", Strings.toString(p))));

                uint256 keyCount = MAX_KEYS_PER_PIECE; // at the limit
                string[] memory keys = new string[](keyCount);
                string[] memory values = new string[](keyCount);

                for (uint256 k = 0; k < keyCount; k++) {
                    // Generate globally unique keys by combining piece index and key index
                    keys[k] = _generateKey(p * 1000 + k);
                    assertEq(bytes(keys[k]).length, 32, "Key length should be 32 bytes");
                    values[k] = _makeStringOfLength(MAX_VALUE_LENGTH);
                }

                allKeys[p] = keys;
                allValues[p] = values;
            }

            uint256 nonce = pieceId + 1000;
            bytes memory encodedData = abi.encode(nonce, allKeys, allValues, FAKE_SIGNATURE);
            // Expect success
            vm.expectEmit(true, false, false, true);
            emit FWSSAuthorizationModule.PieceAdded(dataSetId, pieceId, pieceData[0], allKeys[0], allValues[0]);

            vm.prank(address(mockPDPVerifier));
            FWSSAuthorizationModule(address(pdpServiceWithPayments))
                .piecesAdded(dataSetId, pieceId, pieceData, encodedData);
            console.log("encodedData length (within limits):", encodedData.length);
        }

        // --- Phase 2: one piece exceeds key limit and must revert ---
        {
            Cids.Cid[] memory pieceData = new Cids.Cid[](totalPieces);
            string[][] memory allKeys = new string[][](totalPieces);
            string[][] memory allValues = new string[][](totalPieces);

            for (uint256 p = 0; p < totalPieces; p++) {
                pieceData[p] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file-ex", Strings.toString(p))));

                // Make the last piece exceed the per-piece key limit
                uint256 keyCount = (p == totalPieces - 1) ? (MAX_KEYS_PER_PIECE + 1) : MAX_KEYS_PER_PIECE;
                string[] memory keys = new string[](keyCount);
                string[] memory values = new string[](keyCount);

                for (uint256 k = 0; k < keyCount; k++) {
                    // Ensure uniqueness across all pieces
                    keys[k] = _generateKey(p * 1000 + k + 1);
                    values[k] = _makeStringOfLength(MAX_VALUE_LENGTH);
                }

                allKeys[p] = keys;
                allValues[p] = values;
            }

            uint256 nonce = pieceId + 2000;
            bytes memory encodedData = abi.encode(nonce, allKeys, allValues, FAKE_SIGNATURE);

            // Expect revert when at least one piece has too many keys
            vm.prank(address(mockPDPVerifier));
            vm.expectRevert(
                abi.encodeWithSelector(Errors.TooManyMetadataKeys.selector, MAX_KEYS_PER_PIECE, MAX_KEYS_PER_PIECE + 1)
            );
            FWSSAuthorizationModule(address(pdpServiceWithPayments))
                .piecesAdded(dataSetId, pieceId + totalPieces, pieceData, encodedData);
            console.log("encodedData length (exceeding limits):", encodedData.length);
        }
    }

    function testPieceMetadataCannotBeAddedByNonPDPVerifier() public {
        uint256 pieceId = 42;

        // Set metadata for the piece
        string[] memory keys = new string[](2);
        string[] memory values = new string[](2);
        keys[0] = "filename";
        values[0] = "dog.jpg";
        keys[1] = "contentType";
        values[1] = "image/jpeg";

        setupDataSetWithPieceMetadata(pieceId, keys, values, FAKE_SIGNATURE, address(this));
    }

    function testPieceMetadataRejectsDuplicateKeys() public {
        uint256 pieceId = 42;
        string[] memory keys = new string[](2);
        string[] memory values = new string[](2);
        keys[0] = "filename";
        values[0] = "dog.jpg";
        keys[1] = "filename";
        values[1] = "cat.jpg";

        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = keys;
        allValues[0] = values;
        bytes memory encodedData = abi.encode(pieceId + 6000, allKeys, allValues, FAKE_SIGNATURE);

        vm.expectRevert(abi.encodeWithSelector(Errors.DuplicateMetadataKey.selector, dataSetId, keys[1]));
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).piecesAdded(dataSetId, pieceId, pieceData, encodedData);
    }

    function testPieceMetadataCannotBeCalledWithMoreValues() public {
        uint256 pieceId = 42;

        // Set metadata for the piece with more values than keys
        string[] memory keys = new string[](2);
        string[] memory values = new string[](3); // One extra value

        keys[0] = "filename";
        values[0] = "dog.jpg";
        keys[1] = "contentType";
        values[1] = "image/jpeg";
        values[2] = "extraValue"; // Extra value

        // Create dataset first
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

        // Convert to per-piece format with mismatched arrays
        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = keys;
        allValues[0] = values;

        // Encode extraData with mismatched keys/values
        bytes memory encodedData = abi.encode(pieceId + 6000, allKeys, allValues, FAKE_SIGNATURE);

        // Expect revert due to key/value mismatch
        vm.expectRevert(
            abi.encodeWithSelector(Errors.MetadataKeyAndValueLengthMismatch.selector, keys.length, values.length)
        );
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).piecesAdded(dataSetId, pieceId, pieceData, encodedData);
    }

    function testPieceMetadataCannotBeCalledWithMoreKeys() public {
        uint256 pieceId = 42;

        // Set metadata for the piece with more keys than values
        string[] memory keys = new string[](3); // One extra key
        string[] memory values = new string[](2);

        keys[0] = "filename";
        values[0] = "dog.jpg";
        keys[1] = "contentType";
        values[1] = "image/jpeg";
        keys[2] = "extraKey"; // Extra key

        // Create dataset first
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

        // Convert to per-piece format with mismatched arrays
        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = keys;
        allValues[0] = values;

        // Encode extraData with mismatched keys/values
        bytes memory encodedData = abi.encode(pieceId + 7000, allKeys, allValues, FAKE_SIGNATURE);

        // Expect revert due to key/value mismatch
        vm.expectRevert(
            abi.encodeWithSelector(Errors.MetadataKeyAndValueLengthMismatch.selector, keys.length, values.length)
        );
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).piecesAdded(dataSetId, pieceId, pieceData, encodedData);
    }

    function testPieceMetadataPerPieceDifferentMetadata() public {
        // Test different metadata for multiple pieces
        uint256 firstPieceId = 100;
        uint256 numPieces = 3;

        // Create dataset
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Create multiple pieces with different metadata
        Cids.Cid[] memory pieceData = new Cids.Cid[](numPieces);
        for (uint256 i = 0; i < numPieces; i++) {
            pieceData[i] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file", i)));
        }

        // Prepare different metadata for each piece
        string[][] memory allKeys = new string[][](numPieces);
        string[][] memory allValues = new string[][](numPieces);

        // Piece 0: filename and contentType
        allKeys[0] = new string[](2);
        allValues[0] = new string[](2);
        allKeys[0][0] = "filename";
        allValues[0][0] = "document.pdf";
        allKeys[0][1] = "contentType";
        allValues[0][1] = "application/pdf";

        // Piece 1: filename, size, and compression
        allKeys[1] = new string[](3);
        allValues[1] = new string[](3);
        allKeys[1][0] = "filename";
        allValues[1][0] = "image.jpg";
        allKeys[1][1] = "size";
        allValues[1][1] = "1024000";
        allKeys[1][2] = "compression";
        allValues[1][2] = "jpeg";

        // Piece 2: just filename
        allKeys[2] = new string[](1);
        allValues[2] = new string[](1);
        allKeys[2][0] = "filename";
        allValues[2][0] = "data.json";

        bytes memory encodedData = abi.encode(firstPieceId + 2000, allKeys, allValues, FAKE_SIGNATURE);

        // Expect events for each piece with their specific metadata
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId, pieceData[0], allKeys[0], allValues[0]);
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId + 1, pieceData[1], allKeys[1], allValues[1]);
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId + 2, pieceData[2], allKeys[2], allValues[2]);

        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

        for (uint256 i = 0; i < numPieces; i++) {
            assertEq(
                _legacyPieceMetadataKeysLength(dataSetId, firstPieceId + i),
                0,
                "New piece metadata must not be stored on-chain"
            );
            for (uint256 j = 0; j < allKeys[i].length; j++) {
                assertEq(
                    _legacyPieceMetadataValue(dataSetId, firstPieceId + i, allKeys[i][j]),
                    "",
                    "New piece metadata values must not be stored on-chain"
                );
            }
        }
    }

    function testEmptyStringMetadata() public {
        // Create data set with empty string metadata
        string[] memory metadataKeys = new string[](2);
        metadataKeys[0] = "withCDN";
        metadataKeys[1] = "description";

        string[] memory metadataValues = new string[](2);
        metadataValues[0] = ""; // Empty string for withCDN
        metadataValues[1] = "Test dataset"; // Non-empty for description

        // Create dataset using the helper function
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Test that empty string is stored and retrievable
        (bool existsCDN, string memory withCDN) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        assertTrue(existsCDN, "withCDN key should exist");
        assertEq(withCDN, "", "Empty string should be stored and retrievable");

        // Test that non-existent key returns false
        (bool existsNonExistent, string memory nonExistent) =
            pdpServiceWithPayments.getDataSetMetadata(dataSetId, "nonExistentKey");
        assertFalse(existsNonExistent, "Non-existent key should not exist");
        assertEq(nonExistent, "", "Non-existent key returns empty string");

        // Distinguish between these two cases:
        // - Empty value: exists=true, value=""
        // - Non-existent: exists=false, value=""

        // Also test for piece metadata with empty strings
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));

        string[] memory pieceKeys = new string[](2);
        pieceKeys[0] = "filename";
        pieceKeys[1] = "contentType";

        string[] memory pieceValues = new string[](2);
        pieceValues[0] = ""; // Empty filename
        pieceValues[1] = "application/octet-stream";

        makeSignaturePass(client);
        uint256 pieceId = 0; // First piece in this dataset
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            pieceId,
            pieces,
            1,
            FAKE_SIGNATURE,
            pieceKeys,
            pieceValues
        );
    }

    function testPieceMetadataArrayMismatchErrors() public {
        uint256 pieceId = 42;

        // Create dataset
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Create 2 pieces
        Cids.Cid[] memory pieceData = new Cids.Cid[](2);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file1")));
        pieceData[1] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file2")));

        // Test case 1: Wrong number of key arrays (only 1 for 2 pieces)
        string[][] memory wrongKeys = new string[][](1);
        string[][] memory correctValues = new string[][](2);
        wrongKeys[0] = new string[](1);
        wrongKeys[0][0] = "filename";
        correctValues[0] = new string[](1);
        correctValues[0][0] = "file1.txt";
        correctValues[1] = new string[](1);
        correctValues[1][0] = "file2.txt";

        bytes memory encodedData1 = abi.encode(pieceId + 9000, wrongKeys, correctValues, FAKE_SIGNATURE);

        vm.expectRevert(abi.encodeWithSelector(Errors.MetadataArrayCountMismatch.selector, 1, 2));
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, pieceId, pieceData, encodedData1);

        // Test case 2: Wrong number of value arrays (only 1 for 2 pieces)
        string[][] memory correctKeys = new string[][](2);
        string[][] memory wrongValues = new string[][](1);
        correctKeys[0] = new string[](1);
        correctKeys[0][0] = "filename";
        correctKeys[1] = new string[](1);
        correctKeys[1][0] = "filename";
        wrongValues[0] = new string[](1);
        wrongValues[0][0] = "file1.txt";

        bytes memory encodedData2 = abi.encode(pieceId + 9001, correctKeys, wrongValues, FAKE_SIGNATURE);

        vm.expectRevert(abi.encodeWithSelector(Errors.MetadataArrayCountMismatch.selector, 1, 2));
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, pieceId, pieceData, encodedData2);
    }

    function testPieceMetadataEmptyMetadataForAllPieces() public {
        uint256 firstPieceId = 200;
        uint256 numPieces = 2;

        // Create dataset
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Create multiple pieces with no metadata
        Cids.Cid[] memory pieceData = new Cids.Cid[](numPieces);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file1")));
        pieceData[1] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file2")));

        // Create empty metadata arrays for each piece
        string[][] memory allKeys = new string[][](numPieces); // Empty arrays
        string[][] memory allValues = new string[][](numPieces); // Empty arrays

        bytes memory encodedData = abi.encode(firstPieceId + 8000, allKeys, allValues, FAKE_SIGNATURE);

        // Expect events with empty metadata arrays
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId, pieceData[0], allKeys[0], allValues[0]);
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId + 1, pieceData[1], allKeys[1], allValues[1]);

        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);
    }

    function testPieceMetadataCompactEmptyMetadataForAllPieces() public {
        uint256 firstPieceId = 300;
        uint256 numPieces = 2;

        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](numPieces);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("compact-file1")));
        pieceData[1] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("compact-file2")));

        string[][] memory allKeys = new string[][](0);
        string[][] memory allValues = new string[][](0);
        string[] memory emptyMetadata = new string[](0);
        bytes memory encodedData = abi.encode(firstPieceId + 8000, allKeys, allValues, FAKE_SIGNATURE);

        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId, pieceData[0], emptyMetadata, emptyMetadata);
        vm.expectEmit(true, false, false, true);
        emit FWSSAuthorizationModule.PieceAdded(dataSetId, firstPieceId + 1, pieceData[1], emptyMetadata, emptyMetadata);

        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

        assertEq(
            _legacyPieceMetadataKeysLength(dataSetId, firstPieceId), 0, "Piece 0 metadata must not be stored on-chain"
        );
        assertEq(
            _legacyPieceMetadataKeysLength(dataSetId, firstPieceId + 1),
            0,
            "Piece 1 metadata must not be stored on-chain"
        );
    }

    function testPieceMetadataCompactEmptyMetadataRequiresBothArraysEmpty() public {
        uint256 firstPieceId = 400;
        uint256 numPieces = 2;

        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](numPieces);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("asymmetric-file1")));
        pieceData[1] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("asymmetric-file2")));

        string[][] memory emptyMetadata = new string[][](0);
        string[][] memory perPieceMetadata = new string[][](numPieces);

        bytes memory encodedData = abi.encode(firstPieceId + 8000, emptyMetadata, perPieceMetadata, FAKE_SIGNATURE);
        vm.expectRevert(abi.encodeWithSelector(Errors.MetadataArrayCountMismatch.selector, 0, numPieces));
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

        encodedData = abi.encode(firstPieceId + 8001, perPieceMetadata, emptyMetadata, FAKE_SIGNATURE);
        vm.expectRevert(abi.encodeWithSelector(Errors.MetadataArrayCountMismatch.selector, 0, numPieces));
        vm.prank(address(mockPDPVerifier));
        FWSSAuthorizationModule(address(pdpServiceWithPayments))
            .piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);
    }

    function testCreateDataSetWithCDN_VerifyDefaultBehavior() public {
        // Test that CDN datasets now have lockup values: 0.7 USDFC for CDN, 0.3 USDFC for cache-miss
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "true");

        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            clientDataSetId: 0,
            payer: client,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            signature: FAKE_SIGNATURE
        });

        extraData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        uint256 depositAmount = LIFECYCLE_RESERVE_TARGET + 1e18 + defaultTotalCDNLockup;
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Expect CDNPaymentRailsToppedUp event when creating the data set with CDN enabled
        vm.expectEmit(true, false, false, true);
        emit CDNPaymentRailsToppedUp(
            1, defaultCDNLockup, defaultCDNLockup, defaultCacheMissLockup, defaultCacheMissLockup
        );

        makeSignaturePass(client);
        vm.startPrank(serviceProvider);
        uint256 newDataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
        vm.stopPrank();

        // Verify CDN rails were created with default zero lockup
        DataSetInfoView memory dataSet = pdpServiceWithPayments.getDataSet(newDataSetId);
        assertTrue(dataSet.cacheMissRailId > 0, "Cache Miss Rail ID should be non-zero");
        assertTrue(dataSet.cdnRailId > 0, "CDN Rail ID should be non-zero");

        // Verify lockup amounts are set to the expected values
        FilecoinPayV1.RailView memory cacheMissRail = payments.getRail(dataSet.cacheMissRailId);
        FilecoinPayV1.RailView memory cdnRail = payments.getRail(dataSet.cdnRailId);
        assertEq(cacheMissRail.lockupFixed, defaultCacheMissLockup, "Cache miss lockup should be 0.3 USDFC");
        assertEq(cdnRail.lockupFixed, defaultCDNLockup, "CDN lockup should be 0.7 USDFC");
        // Verify that CDN rails have no validator
        assertEq(cacheMissRail.validator, address(0), "Cache miss rail should have no validator");
        assertEq(cdnRail.validator, address(0), "CDN rail should have no validator");
    }

    function testCreateDataSetWithCDN_EmitsCDNPaymentRailsToppedUp() public {
        // Test that creating a dataset with CDN enabled emits CDNPaymentRailsToppedUp event
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "true");

        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            clientDataSetId: 0,
            payer: client,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            signature: FAKE_SIGNATURE
        });

        extraData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        uint256 depositAmount = LIFECYCLE_RESERVE_TARGET + 1e18 + defaultTotalCDNLockup;
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Expect the CDNPaymentRailsToppedUp event with correct parameters
        // Event signature: CDNPaymentRailsToppedUp(uint256 indexed dataSetId, uint256 cdnAmountAdded, uint256 totalCdnLockup, uint256 cacheMissAmountAdded, uint256 totalCacheMissLockup)
        vm.expectEmit(true, false, false, true);
        emit CDNPaymentRailsToppedUp(
            1, // dataSetId will be 1 (first dataset created)
            defaultCDNLockup, // CDN amount added (0.7 USDFC)
            defaultCDNLockup, // Total CDN lockup (0.7 USDFC)
            defaultCacheMissLockup, // Cache miss amount added (0.3 USDFC)
            defaultCacheMissLockup // Total cache miss lockup (0.3 USDFC)
        );

        // Create the dataset
        makeSignaturePass(client);
        vm.startPrank(serviceProvider);
        uint256 newDataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
        vm.stopPrank();

        // Verify the dataset was created with CDN rails
        DataSetInfoView memory dataSet = pdpServiceWithPayments.getDataSet(newDataSetId);
        assertTrue(dataSet.cacheMissRailId > 0, "Cache Miss Rail ID should be non-zero");
        assertTrue(dataSet.cdnRailId > 0, "CDN Rail ID should be non-zero");
    }

    function testCreateDataSetWithoutCDN_NoCDNPaymentRailsToppedUpEvent() public {
        // Test that creating a dataset without CDN does not emit CDNPaymentRailsToppedUp event
        string[] memory metadataKeys = new string[](0);
        string[] memory metadataValues = new string[](0);

        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            clientDataSetId: 0,
            payer: client,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            signature: FAKE_SIGNATURE
        });

        extraData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        uint256 depositAmount = 10e18;
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Record logs to verify CDNPaymentRailsToppedUp event is NOT emitted
        vm.recordLogs();

        // Create the dataset
        makeSignaturePass(client);
        vm.startPrank(serviceProvider);
        uint256 newDataSetId = mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), extraData);
        vm.stopPrank();

        // Check that CDNPaymentRailsToppedUp event was NOT emitted
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 cdnEventSignature = keccak256("CDNPaymentRailsToppedUp(uint256,uint256,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            assertNotEq(
                logs[i].topics[0], cdnEventSignature, "CDNPaymentRailsToppedUp should not be emitted without CDN"
            );
        }

        // Verify the dataset was created without CDN rails
        DataSetInfoView memory dataSet = pdpServiceWithPayments.getDataSet(newDataSetId);
        assertEq(dataSet.cacheMissRailId, 0, "Cache Miss Rail ID should be zero");
        assertEq(dataSet.cdnRailId, 0, "CDN Rail ID should be zero");
    }

    function _makeStringOfLength(uint256 len) internal pure returns (string memory s) {
        s = string(_makeBytesOfLength(len));
    }

    function _makeBytesOfLength(uint256 len) internal pure returns (bytes memory b) {
        b = new bytes(len);
        for (uint256 i = 0; i < len; i++) {
            b[i] = "a";
        }
    }

    /**
     * @notice Regression test for: CDN data set clean up
     * @dev Tests that railToDataSet mappings are properly cleaned up when dataSetDeleted is called
     * This test ensures that the fix prevents rail mapping leaks after dataset deletion
     */
    function testRegression_CDNDataSetCleanup() public {
        console.log("=== Regression Test: CDN Data Set Clean Up Fix ===");

        // Test 1: CDN dataset cleanup
        console.log("1. Testing CDN dataset rail mapping cleanup");
        _testCDNDatasetRailMappingCleanup();

        // Test 2: Non-CDN dataset cleanup
        console.log("2. Testing non-CDN dataset rail mapping cleanup");
        _testNonCDNDatasetRailMappingCleanup();

        // Test 3: Complete dataSetDeleted cleanup verification
        console.log("3. Testing complete dataSetDeleted cleanup verification");
        _testCompleteDataSetDeletedCleanup();

        console.log("=== Regression test completed successfully! ===");
    }

    function _testCDNDatasetRailMappingCleanup() internal {
        // Create a dataset with CDN enabled
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, metadataKeys, metadataValues);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Verify CDN rails were created
        assertTrue(info.cacheMissRailId != 0, "Cache miss rail should be created for CDN dataset");
        assertTrue(info.cdnRailId != 0, "CDN rail should be created for CDN dataset");

        // Verify rail mappings exist before deletion
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == dataSetId, "PDP rail mapping should exist");

        // Terminate the service
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get updated info after termination to get pdpEndEpoch
        info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Wait for payment end epoch to elapse
        vm.roll(info.pdpEndEpoch + 1);

        // Settle the rail before deletion
        FilecoinPayV1.RailView memory pdpRail = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, pdpRail.endEpoch);

        // Call dataSetDeleted to trigger cleanup
        vm.prank(address(mockPDPVerifier));
        FWSSDataSetModule(address(pdpServiceWithPayments)).dataSetDeleted(dataSetId, 10, bytes(""));

        // Verify all rail mappings are cleaned up (this is the fix from issue #269)
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == 0, "PDP rail mapping should be cleaned up");
        assertTrue(
            pdpServiceWithPayments.railToDataSet(info.cacheMissRailId) == 0,
            "Cache miss rail mapping should be cleaned up"
        );
        assertTrue(pdpServiceWithPayments.railToDataSet(info.cdnRailId) == 0, "CDN rail mapping should be cleaned up");
    }

    function _testNonCDNDatasetRailMappingCleanup() internal {
        // Create a dataset without CDN
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("label", "test");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, metadataKeys, metadataValues);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Verify CDN rails were NOT created
        assertTrue(info.cacheMissRailId == 0, "Cache miss rail should NOT be created for non-CDN dataset");
        assertTrue(info.cdnRailId == 0, "CDN rail should NOT be created for non-CDN dataset");

        // Verify only PDP rail mapping exists before deletion
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == dataSetId, "PDP rail mapping should exist");

        // Terminate the service to set pdpEndEpoch
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get updated info after termination to get pdpEndEpoch
        info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Wait for payment end epoch to elapse
        vm.roll(info.pdpEndEpoch + 1);

        // Settle the rail before deletion
        FilecoinPayV1.RailView memory pdpRail = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, pdpRail.endEpoch);

        // Call dataSetDeleted to trigger cleanup
        vm.prank(address(mockPDPVerifier));
        FWSSDataSetModule(address(pdpServiceWithPayments)).dataSetDeleted(dataSetId, 10, bytes(""));

        // Verify PDP rail mapping is cleaned up
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == 0, "PDP rail mapping should be cleaned up");
    }

    function _testCompleteDataSetDeletedCleanup() internal {
        // Create a dataset with CDN and multiple metadata keys
        string[] memory metadataKeys = new string[](3);
        string[] memory metadataValues = new string[](3);
        metadataKeys[0] = "withCDN";
        metadataValues[0] = "";
        metadataKeys[1] = "label";
        metadataValues[1] = "test-dataset";
        metadataKeys[2] = "description";
        metadataValues[2] = "A test dataset for cleanup verification";

        uint256 dataSetId = createDataSetForClient(serviceProvider, client, metadataKeys, metadataValues);

        // Get initial dataset info
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Verify initial state exists
        assertTrue(info.pdpRailId != 0, "PDP rail should exist");

        // Verify rail mappings exist
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == dataSetId, "PDP rail mapping should exist");

        // Verify metadata exists
        (bool withCDNExists,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        (bool labelExists,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "label");
        (bool descriptionExists,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "description");
        assertTrue(withCDNExists, "withCDN metadata should exist");
        assertTrue(labelExists, "label metadata should exist");
        assertTrue(descriptionExists, "description metadata should exist");

        // Verify dataset info exists
        assertTrue(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId != 0, "Dataset info should exist");

        // Set up proving state to test cleanup by calling nextProvingPeriod via mock PDP verifier
        // From setUp(): maxProvingPeriod = 2880, challengeWindowSize = 60
        uint256 currentBlock = block.number;
        uint256 firstDeadline = currentBlock + 2880; // maxProvingPeriod
        uint256 validChallengeEpoch = firstDeadline - 60 + 1;

        mockPDPVerifier.nextProvingPeriod(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, validChallengeEpoch, 10, bytes("")
        );

        // Verify proving-related fields have non-zero values before deletion
        uint256 provingDeadlineBefore = pdpServiceWithPayments.provingDeadline(dataSetId);
        bool provenThisPeriodBefore = pdpServiceWithPayments.provenThisPeriod(dataSetId);
        uint256 provingActivationEpochBefore = pdpServiceWithPayments.provingActivationEpoch(dataSetId);

        assertTrue(provingDeadlineBefore != 0, "provingDeadline should be non-zero after nextProvingPeriod");
        assertFalse(provenThisPeriodBefore, "provenThisPeriod should be false after nextProvingPeriod");
        assertTrue(
            provingActivationEpochBefore != 0, "provingActivationEpoch should be non-zero after nextProvingPeriod"
        );

        // Verify client dataset list includes this dataset
        DataSetInfoView[] memory clientDataSets = pdpServiceWithPayments.getClientDataSets(client);
        bool foundInList = false;
        for (uint256 i = 0; i < clientDataSets.length; i++) {
            if (clientDataSets[i].dataSetId == dataSetId) {
                foundInList = true;
                break;
            }
        }
        assertTrue(foundInList, "Dataset should be in client dataset list");

        // Terminate the service
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get updated info after termination
        info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Wait for payment end epoch to elapse plus extra for proving deadline
        (uint64 maxProvingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        vm.roll(info.pdpEndEpoch + maxProvingPeriod + 1);

        // Settle the rail before deletion
        FilecoinPayV1.RailView memory pdpRail = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, pdpRail.endEpoch);

        // Call dataSetDeleted to trigger complete cleanup
        vm.prank(address(mockPDPVerifier));
        FWSSDataSetModule(address(pdpServiceWithPayments)).dataSetDeleted(dataSetId, 10, bytes(""));

        // Verify ALL mappings are cleaned up

        // Rail mappings should be cleaned up
        assertTrue(pdpServiceWithPayments.railToDataSet(info.pdpRailId) == 0, "PDP rail mapping should be cleaned up");

        // Metadata mappings should be cleaned up
        (bool withCDNExistsAfter,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        (bool labelExistsAfter,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "label");
        (bool descriptionExistsAfter,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "description");
        assertFalse(withCDNExistsAfter, "withCDN metadata key should be cleaned up");
        assertFalse(labelExistsAfter, "label metadata key should be cleaned up");
        assertFalse(descriptionExistsAfter, "description metadata key should be cleaned up");

        // Check that metadata values are also cleaned up from storage using internal function
        string memory withCDNValueAfter = FilecoinWarmStorageServiceStateLibrary._getDataSetMetadataValue(
            pdpServiceWithPayments, dataSetId, "withCDN"
        );
        string memory labelValueAfter =
            FilecoinWarmStorageServiceStateLibrary._getDataSetMetadataValue(pdpServiceWithPayments, dataSetId, "label");
        string memory descriptionValueAfter = FilecoinWarmStorageServiceStateLibrary._getDataSetMetadataValue(
            pdpServiceWithPayments, dataSetId, "description"
        );
        assertEq(withCDNValueAfter, "", "withCDN metadata value should be cleaned up from storage");
        assertEq(labelValueAfter, "", "label metadata value should be cleaned up from storage");
        assertEq(descriptionValueAfter, "", "description metadata value should be cleaned up from storage");

        // Proving-related fields should be cleaned up
        assertTrue(pdpServiceWithPayments.provingDeadline(dataSetId) == 0, "provingDeadline should be cleaned up");
        assertFalse(pdpServiceWithPayments.provenThisPeriod(dataSetId), "provenThisPeriod should be cleaned up");
        assertTrue(
            pdpServiceWithPayments.provingActivationEpoch(dataSetId) == 0, "provingActivationEpoch should be cleaned up"
        );

        // Dataset info should be cleaned up
        DataSetInfoView memory dataSetInfo = pdpServiceWithPayments.getDataSet(dataSetId);
        assertTrue(dataSetInfo.pdpRailId == 0, "pdpRailId should be cleaned up");
        assertTrue(dataSetInfo.cacheMissRailId == 0, "cacheMissRailId should be cleaned up in DataSetInfoView");
        assertTrue(dataSetInfo.cdnRailId == 0, "cdnRailId should be cleaned up in DataSetInfoView");
        assertTrue(dataSetInfo.payer == address(0), "payer should be cleaned up");
        assertTrue(dataSetInfo.payee == address(0), "payee should be cleaned up");
        assertTrue(dataSetInfo.serviceProvider == address(0), "serviceProvider should be cleaned up");
        assertTrue(dataSetInfo.commissionBps == 0, "commissionBps should be cleaned up");
        assertTrue(dataSetInfo.clientDataSetId == 0, "clientDataSetId should be cleaned up");
        assertTrue(dataSetInfo.pdpEndEpoch == 0, "pdpEndEpoch should be cleaned up");
        assertTrue(dataSetInfo.providerId == 0, "providerId should be cleaned up");
        assertTrue(dataSetInfo.dataSetId == dataSetId, "dataSetId should remain unchanged");

        // Client dataset list should not include this dataset
        clientDataSets = pdpServiceWithPayments.getClientDataSets(client);
        foundInList = false;
        for (uint256 i = 0; i < clientDataSets.length; i++) {
            if (clientDataSets[i].dataSetId == dataSetId) {
                foundInList = true;
                break;
            }
        }
        assertTrue(!foundInList, "Dataset should be removed from client dataset list");
    }

    function testAddPiecesNonceReplayProtection() public {
        // Setup: Create a dataset
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Nonce Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 100,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });
        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Setup approvals and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 10e18);
        payments.deposit(mockUSDFC, client, 10e18);
        vm.stopPrank();

        // Create dataset
        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // First add with nonce 1 should succeed
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, 1, FAKE_SIGNATURE, keys, values
        );

        // Attempt to reuse nonce 1 should fail
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 1));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 1, pieceData, 1, FAKE_SIGNATURE, keys, values
        );
    }

    function testAddPiecesNonceIndependentFromFirstAdded() public {
        // Setup: Create a dataset
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Nonce Independence");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 200,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });
        bytes memory encodedCreateData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Setup approvals and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 10e18);
        payments.deposit(mockUSDFC, client, 10e18);
        vm.stopPrank();

        // Create dataset
        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), encodedCreateData);

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // Use nonce 999 with firstAdded 0 - should succeed
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, 999, FAKE_SIGNATURE, keys, values
        );

        // Use nonce 1 with firstAdded 1 - should succeed (nonce != firstAdded is fine)
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 1, pieceData, 1, FAKE_SIGNATURE, keys, values
        );
    }

    function testAddPiecesNonceUniquePerPayer() public {
        // Setup approvals and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 20e18);
        payments.deposit(mockUSDFC, client, 20e18);
        vm.stopPrank();

        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Dataset 1");
        FWSSDataSetModule.DataSetCreateData memory createData1 = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 300,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        FWSSDataSetModule.DataSetCreateData memory createData2 = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 301,
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        // Create first dataset
        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId1 = mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)),
            abi.encode(
                createData1.payer,
                createData1.clientDataSetId,
                createData1.metadataKeys,
                createData1.metadataValues,
                createData1.signature
            )
        );

        // Create second dataset
        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId2 = mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)),
            abi.encode(
                createData2.payer,
                createData2.clientDataSetId,
                createData2.metadataKeys,
                createData2.metadataValues,
                createData2.signature
            )
        );

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // Use nonce 42 on first dataset
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId1, 0, pieceData, 42, FAKE_SIGNATURE, keys, values
        );

        // Attempt to reuse nonce 42 on second dataset (same client) - should fail
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 42));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId2, 0, pieceData, 42, FAKE_SIGNATURE, keys, values
        );
    }

    function testNonceCannotBeReusedAcrossOperations() public {
        // Setup: Approvals and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 10e18);
        payments.deposit(mockUSDFC, client, 10e18);
        vm.stopPrank();

        // Use nonce 777 to create a dataset
        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Nonce Isolation Test");
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            payer: client,
            clientDataSetId: 777, // This uses nonce 777 in the clientNonces mapping
            metadataKeys: dsKeys,
            metadataValues: dsValues,
            signature: FAKE_SIGNATURE
        });

        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId = mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)),
            abi.encode(
                createData.payer,
                createData.clientDataSetId,
                createData.metadataKeys,
                createData.metadataValues,
                createData.signature
            )
        );

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // Attempt to use same nonce (777) for AddPieces - should fail
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 777));
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, 777, FAKE_SIGNATURE, keys, values
        );

        // Different nonce should work
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, 888, FAKE_SIGNATURE, keys, values
        );
    }

    function testDataSetAuthorizerCanBeSetClearedAndRead() public {
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);

        vm.prank(serviceProvider);
        vm.expectRevert(abi.encodeWithSelector(Errors.OnlyDataSetPayer.selector, dataSetId, serviceProvider));
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        vm.prank(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidDataSetAuthorizer.selector, sessionKey1));
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, sessionKey1);

        vm.expectEmit(true, true, false, true);
        emit FWSSAuthorizationModule.DataSetAuthorizerSet(dataSetId, address(authorizer));
        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));
        assertEq(pdpServiceWithPayments.getDataSetAuthorizer(dataSetId), address(authorizer));

        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(0));
        assertEq(pdpServiceWithPayments.getDataSetAuthorizer(dataSetId), address(0));
    }

    function testDataSetAuthorizerIsOptionalAndAllowsDelegatedAddPieces() public {
        uint256 clientDataSetId = nextClientDataSetId;
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        address bob = address(0xb0b);

        makeSignaturePass(bob);
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignature.selector, client, bob));
        _addAuthorizerTestPiece(dataSetId, 1);

        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);
        authorizer.allow(dataSetId, bob);

        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        makeSignaturePass(bob);
        _addAuthorizerTestPiece(dataSetId, 2);

        // End-to-end with a genuine signature: clear the ecrecover mock and drive the full
        // FWSS -> authorizer -> recoverSigner path through a real vm.sign over the EIP-712 digest.
        vm.clearMockedCalls();
        uint256 signerKey = 0xA11CE;
        address realSigner = vm.addr(signerKey);
        authorizer.allow(dataSetId, realSigner);

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("acl_real_sig")));
        string[] memory emptyMeta = new string[](0);
        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = emptyMeta;
        allValues[0] = emptyMeta;

        bytes32 digest = _eip712Digest(
            LibSignatureVerification.addPiecesStructHash(clientDataSetId, 3, pieceData, allKeys, allValues)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);

        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            0,
            pieceData,
            3,
            abi.encodePacked(r, s, v),
            emptyMeta,
            emptyMeta
        );
    }

    function testDataSetAuthorizerTreatsAuthorizedAccountSessionKeysAsAuthorized() public {
        uint256 clientDataSetId = nextClientDataSetId;
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        address bob = address(0xb0b);

        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);
        authorizer.allow(dataSetId, bob);
        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        bytes32[] memory permissions = new bytes32[](1);
        permissions[0] = ADD_PIECES_TYPEHASH;
        vm.prank(bob);
        sessionKeyRegistry.login(sessionKey1, block.timestamp, permissions, "FilecoinWarmStorageServiceTest");

        makeSignaturePass(sessionKey1);
        _addAuthorizerTestPiece(dataSetId, 1);

        permissions[0] = SCHEDULE_PIECE_REMOVALS_TYPEHASH;
        vm.prank(bob);
        sessionKeyRegistry.login(sessionKey2, block.timestamp, permissions, "FilecoinWarmStorageServiceTest");

        // The authorizer returns false for sessionKey2 (wrong permission), so FWSS reverts Unauthorized.
        Cids.Cid[] memory rejectedPieceData = new Cids.Cid[](1);
        rejectedPieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("acl_piece", uint256(2))));
        string[] memory emptyMeta = new string[](0);
        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = emptyMeta;
        allValues[0] = emptyMeta;
        bytes32 rejectedDigest = _eip712Digest(
            LibSignatureVerification.addPiecesStructHash(clientDataSetId, 2, rejectedPieceData, allKeys, allValues)
        );

        makeSignaturePass(sessionKey2);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.Unauthorized.selector, client, ADD_PIECES_TYPEHASH, rejectedDigest, FAKE_SIGNATURE
            )
        );
        _addAuthorizerTestPiece(dataSetId, 2);
    }

    function testDataSetAuthorizerAllowsDelegatedScheduleRemovals() public {
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        address bob = address(0xb0b);
        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);
        authorizer.allow(dataSetId, bob);
        // Once an authorizer is attached it is the sole gate, so the payer must be allowed explicitly.
        authorizer.allow(dataSetId, client);

        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        makeSignaturePass(client);
        _addAuthorizerTestPiece(dataSetId, 1);

        makeSignaturePass(bob);
        _scheduleAuthorizerTestPieceRemoval(dataSetId);
    }

    function testDataSetAuthorizerRevertBlocksAllWritesIncludingPayer() public {
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        RevertingDataSetAuthorizer authorizer = new RevertingDataSetAuthorizer();

        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        // A delegated signer is rejected: the authorizer is the sole gate and its revert bubbles up.
        makeSignaturePass(sessionKey1);
        vm.expectRevert(bytes("authorizer called"));
        _addAuthorizerTestPiece(dataSetId, 1);

        // The payer is no longer special-cased. Attaching an authorizer delegates every write
        // decision to it, so a reverting authorizer locks out the payer too.
        makeSignaturePass(client);
        vm.expectRevert(bytes("authorizer called"));
        _addAuthorizerTestPiece(dataSetId, 2);
    }

    function testDataSetAuthorizerReceivesOperationDataForEachWrite() public {
        uint256 clientDataSetId = nextClientDataSetId;
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);
        address bob = address(0xb0b);
        OperationDataCheckingAuthorizer authorizer = new OperationDataCheckingAuthorizer(bob);

        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("acl_signed_data")));
        (string[] memory pieceKeys, string[] memory pieceValues) = _getSingleMetadataKV("path", "/acl/piece");

        // Authorizer returns false (nonce mismatch), so FWSS reverts with Errors.Unauthorized,
        // distinct from an authorizer that itself reverts (whose revert would bubble up instead).
        string[][] memory addKeys = new string[][](1);
        string[][] memory addValues = new string[][](1);
        addKeys[0] = pieceKeys;
        addValues[0] = pieceValues;
        bytes32 addDigest = _eip712Digest(
            LibSignatureVerification.addPiecesStructHash(clientDataSetId, 99, pieceData, addKeys, addValues)
        );

        authorizer.expectAdd(dataSetId, clientDataSetId, 100, keccak256(pieceData[0].data));
        makeSignaturePass(bob);
        vm.expectRevert(
            abi.encodeWithSelector(Errors.Unauthorized.selector, client, ADD_PIECES_TYPEHASH, addDigest, FAKE_SIGNATURE)
        );
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            0,
            pieceData,
            99,
            FAKE_SIGNATURE,
            pieceKeys,
            pieceValues
        );

        authorizer.expectAdd(dataSetId, clientDataSetId, 99, keccak256(pieceData[0].data));
        makeSignaturePass(bob);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            0,
            pieceData,
            99,
            FAKE_SIGNATURE,
            pieceKeys,
            pieceValues
        );

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        authorizer.expectRemoval(dataSetId, clientDataSetId, pieceIds[0]);
        makeSignaturePass(bob);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        authorizer.expectTerminate(dataSetId);
        makeSignaturePass(bob);
        vm.prank(serviceProvider);
        pdpServiceWithPayments.terminateService(dataSetId, abi.encode(FAKE_SIGNATURE));
    }

    function testDataSetAuthorizerCanMutateStateDuringAuthorization() public {
        (string[] memory keys, string[] memory values) = _getSingleMetadataKV("label", "acl");
        uint256 dataSetId = createDataSetForClient(serviceProvider, client, keys, values);

        StatefulDataSetAuthorizer authorizer = new StatefulDataSetAuthorizer();
        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));

        // The authorizer writes to its own storage while deciding. This succeeds only because the
        // authorizer is invoked with a CALL, not a STATICCALL — the old `view` surface would revert.
        makeSignaturePass(client);
        _addAuthorizerTestPiece(dataSetId, 1);
        assertEq(authorizer.callCount(), 1, "authorizer should have mutated state once");

        makeSignaturePass(client);
        _addAuthorizerTestPiece(dataSetId, 2);
        assertEq(authorizer.callCount(), 2, "authorizer state should accumulate across writes");
    }

    function _addAuthorizerTestPiece(uint256 dataSetId, uint256 nonce) internal {
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("acl_piece", nonce)));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, 0, pieceData, nonce, FAKE_SIGNATURE, keys, values
        );
    }

    function _scheduleAuthorizerTestPieceRemoval(uint256 dataSetId) internal {
        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
    }

    // Wraps an EIP-712 struct hash with the live FWSS domain separator, matching _hashTypedDataV4.
    function _eip712Digest(bytes32 structHash) internal view returns (bytes32) {
        (, string memory name, string memory version, uint256 chainId, address verifyingContract,,) =
            pdpServiceWithPayments.eip712Domain();
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
        return keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash));
    }

    /**
     * @notice Test: Dataset deletion reverts if rail is not fully settled
     * @dev Verifies that dataSetDeleted requires rail.settledUpTo >= rail.endEpoch
     */
    function testDataSetDeleted_RevertsIfRailNotSettled() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Terminate the dataset
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get termination info
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertTrue(info.pdpEndEpoch > 0, "Dataset should be terminated");

        // Advance past the lockup period but DON'T settle the rail
        vm.roll(info.pdpEndEpoch + 1);

        // Get rail info to check settlement status
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        assertTrue(rail.settledUpTo < rail.endEpoch, "Rail should not be fully settled yet");

        // Attempt to delete - should revert because rail is not settled
        vm.expectRevert(
            abi.encodeWithSelector(Errors.RailNotFullySettled.selector, info.pdpRailId, rail.settledUpTo, rail.endEpoch)
        );
        vm.prank(sp1);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, bytes(""));
    }

    /**
     * @notice Test: Dataset deletion succeeds after rail is fully settled
     * @dev Verifies that dataSetDeleted succeeds when rail.settledUpTo >= rail.endEpoch
     */
    function testDataSetDeleted_SucceedsAfterRailSettled() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Attach an authorizer so we can confirm it is cleared on deletion
        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);
        vm.prank(client);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).setDataSetAuthorizer(dataSetId, address(authorizer));
        assertEq(pdpServiceWithPayments.getDataSetAuthorizer(dataSetId), address(authorizer));

        // Start proving so we can settle with validated payments
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(
            PDPListener(address(pdpServiceWithPayments)), dataSetId, challengeEpoch, 100, ""
        );

        // Submit proof for first period
        vm.roll(challengeEpoch);
        vm.prank(address(mockPDPVerifier));
        FWSSProvingModule(address(pdpServiceWithPayments)).possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Terminate the dataset
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get termination info
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertTrue(info.pdpEndEpoch > 0, "Dataset should be terminated");

        // Advance past the lockup period AND past the last proving period deadline
        // Settlement requires all period deadlines to have passed for unproven periods
        vm.roll(info.pdpEndEpoch + maxProvingPeriod + 1);

        // Settle the rail to completion
        // After full settlement, the rail gets finalized and zeroed out, so we can't access it via getRail()
        FilecoinPayV1.RailView memory railBefore = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, railBefore.endEpoch);

        // Deletion should succeed (rail is either fully settled or finalized)
        vm.prank(sp1);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, bytes(""));

        // Verify dataset is deleted (pdpRailId == 0 indicates deleted/unregistered)
        DataSetInfoView memory deletedInfo = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(deletedInfo.pdpRailId, 0, "Dataset should be deleted");
        assertEq(
            pdpServiceWithPayments.getDataSetAuthorizer(dataSetId),
            address(0),
            "Authorizer should be cleared on deletion"
        );
    }

    /**
     * @notice Test: Dataset deletion leaves legacy piece metadata and its removal queue to the cleanup
     * @dev The legacy queue can be too long to clear in one transaction, so deletion must not walk it.
     */
    function testDataSetDeleted_LeavesLegacyPieceMetadataRemovalsUntouched() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        Cids.Cid[] memory pieceData = new Cids.Cid[](2);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256("piece-0"));
        pieceData[1] = Cids.CommPv2FromDigest(0, 4, keccak256("piece-1"));

        string[] memory pieceMetadataKeys = new string[](1);
        string[] memory pieceMetadataValues = new string[](1);
        pieceMetadataKeys[0] = "filename";
        pieceMetadataValues[0] = "test.bin";

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            0,
            pieceData,
            7777,
            FAKE_SIGNATURE,
            pieceMetadataKeys,
            pieceMetadataValues
        );

        // Both pieces were scheduled for removal by the pre-flag implementation, which queued them with metadata.
        uint256[] memory pieceIds = new uint256[](2);
        pieceIds[0] = 0;
        pieceIds[1] = 1;
        _seedLegacyPieceMetadata(dataSetId, 0, pieceMetadataKeys, pieceMetadataValues);
        _seedLegacyPieceMetadata(dataSetId, 1, pieceMetadataKeys, pieceMetadataValues);
        _seedLegacyPieceMetadataRemovals(dataSetId, pieceIds);

        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        vm.roll(info.pdpEndEpoch + 1);

        FilecoinPayV1.RailView memory railBefore = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, railBefore.endEpoch);

        vm.prank(sp1);
        mockPDPVerifier.deleteDataSet(PDPListener(address(pdpServiceWithPayments)), dataSetId, bytes(""));

        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0, "Dataset should be deleted");
        assertEq(_legacyPieceMetadataRemovals(dataSetId), pieceIds, "Legacy queue should stay for the cleanup");
        for (uint256 pieceId = 0; pieceId < pieceIds.length; pieceId++) {
            assertEq(_legacyPieceMetadataKeysLength(dataSetId, pieceId), 1, "Legacy metadata keys should stay");
            assertEq(_legacyPieceMetadataValue(dataSetId, pieceId, "filename"), "test.bin");
        }
    }

    function setupDataSetWithPieceMetadata(
        uint256 pieceId,
        string[] memory keys,
        string[] memory values,
        bytes memory signature,
        address caller
    ) internal returns (PieceMetadataSetup memory setup) {
        (string[] memory metadataKeys, string[] memory metadataValues) =
            _getSingleMetadataKV("label", "Test Root Metadata");
        uint256 dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("file")));

        // Convert to per-piece format: each piece gets same metadata
        string[][] memory allKeys = new string[][](1);
        string[][] memory allValues = new string[][](1);
        allKeys[0] = keys;
        allValues[0] = values;

        // Encode extraData: (nonce, metadataKeys, metadataValues, signature)
        uint256 nonce = pieceId + 1000; // Use unique nonce based on pieceId
        extraData = abi.encode(nonce, allKeys, allValues, signature);

        if (caller == address(mockPDPVerifier)) {
            vm.expectEmit(true, false, false, true);
            emit FWSSAuthorizationModule.PieceAdded(dataSetId, pieceId, pieceData[0], keys, values);
        } else {
            // Handle case where caller is not the PDP verifier
            vm.expectRevert(
                abi.encodeWithSelector(Errors.OnlyPDPVerifierAllowed.selector, address(mockPDPVerifier), caller)
            );
        }
        vm.prank(caller);
        FWSSAuthorizationModule(address(pdpServiceWithPayments)).piecesAdded(dataSetId, pieceId, pieceData, extraData);

        setup = PieceMetadataSetup({dataSetId: dataSetId, pieceId: pieceId, pieceData: pieceData, extraData: extraData});
    }

    /// @dev Creates a live CDN data set worked and paid by `sp1`, then rotates the registry payee
    ///      away from it so `retargetDataSetPayee` has something to move the rails to.
    function _createCDNDataSetWithRotatedPayee()
        internal
        returns (uint256 dataSetId, DataSetInfoView memory before, address newPayee)
    {
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "true");
        dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);
        before = pdpServiceWithPayments.getDataSet(dataSetId);

        newPayee = address(0xbeef);
        serviceProviderRegistry.changePayee(before.providerId, newPayee);
    }

    /// @dev Asserts the PDP rail was replaced by one paying `newPayee` carrying the lifecycle reserve.
    function _assertPdpRailRetargeted(uint256 dataSetId, DataSetInfoView memory before, address newPayee)
        internal
        view
    {
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.payee, newPayee, "data set payee should be the registry payee");
        assertTrue(info.pdpRailId != before.pdpRailId, "PDP rail should be replaced");
        assertEq(pdpServiceWithPayments.railToDataSet(before.pdpRailId), dataSetId, "old PDP rail should stay mapped");
        assertEq(pdpServiceWithPayments.railToDataSet(info.pdpRailId), dataSetId, "new PDP rail should be mapped");

        FilecoinPayV1.RailView memory newPdp = payments.getRail(info.pdpRailId);
        assertEq(newPdp.to, newPayee, "new PDP rail should pay the new payee");
        assertEq(newPdp.endEpoch, 0, "new PDP rail should be live");
        assertEq(newPdp.lockupFixed, before.lifecycleReserveBalance, "lifecycle reserve should carry over");
        assertEq(payments.getRail(before.pdpRailId).lockupFixed, 0, "old PDP rail should be drained");
    }

    function _networkFee(uint256 amount) internal view returns (uint256) {
        uint256 denominator = payments.NETWORK_FEE_DENOMINATOR();
        return (amount * payments.NETWORK_FEE_NUMERATOR() + denominator - 1) / denominator;
    }

    /// @dev Settles one-time CDN and cache-miss egress as FilBeam, asserting the call still goes
    ///      through after a payee retarget and that each rail credits its own payee net of the
    ///      network fee. `settleFilBeamPaymentRails` needs both rail ids, so dropping the
    ///      cache-miss rail from storage would lock FilBeam out of the CDN rail too.
    function _assertFilBeamSettles(
        uint256 dataSetId,
        uint256 cdnAmount,
        uint256 cacheMissAmount,
        address expectedCacheMissPayee
    ) internal {
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(
            payments.getRail(info.cdnRailId).to, filBeamBeneficiary, "CDN egress always pays the FilBeam beneficiary"
        );
        assertEq(
            payments.getRail(info.cacheMissRailId).to,
            expectedCacheMissPayee,
            "cache-miss rail should pay the expected payee"
        );
        assertTrue(expectedCacheMissPayee != filBeamBeneficiary, "test needs distinct payees to read credits apart");

        (uint256 cdnFundsBefore,,,) = payments.accounts(mockUSDFC, filBeamBeneficiary);
        (uint256 cacheMissFundsBefore,,,) = payments.accounts(mockUSDFC, expectedCacheMissPayee);
        uint256 cdnLockupBefore = payments.getRail(info.cdnRailId).lockupFixed;
        uint256 cacheMissLockupBefore = payments.getRail(info.cacheMissRailId).lockupFixed;

        vm.prank(filBeamController);
        pdpServiceWithPayments.settleFilBeamPaymentRails(dataSetId, cdnAmount, cacheMissAmount);

        (uint256 cdnFundsAfter,,,) = payments.accounts(mockUSDFC, filBeamBeneficiary);
        (uint256 cacheMissFundsAfter,,,) = payments.accounts(mockUSDFC, expectedCacheMissPayee);
        assertEq(
            cdnFundsAfter - cdnFundsBefore, cdnAmount - _networkFee(cdnAmount), "FilBeam beneficiary should be credited"
        );
        assertEq(
            cacheMissFundsAfter - cacheMissFundsBefore,
            cacheMissAmount - _networkFee(cacheMissAmount),
            "cache-miss egress should be credited to the expected payee"
        );
        assertEq(
            payments.getRail(info.cdnRailId).lockupFixed,
            cdnLockupBefore - cdnAmount,
            "CDN settlement should draw down its lockup"
        );
        assertEq(
            payments.getRail(info.cacheMissRailId).lockupFixed,
            cacheMissLockupBefore - cacheMissAmount,
            "cache-miss settlement should draw down its lockup"
        );
    }

    /// @dev Creates a data set for `sp1` that proved `provenPeriods` full periods and settled none of them,
    ///      and stops `openEpochs` into the next period.
    function _createDataSetWithUnsettledProofs(uint256 provenPeriods, uint256 openEpochs)
        internal
        returns (uint256 dataSetId, uint256 leafCount, uint256 openPeriodStart)
    {
        (uint64 maxProvingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("label", "retarget");
        dataSetId = createDataSetForClient(sp1, client, metadataKeys, metadataValues);
        _addPiece(dataSetId, 0, "piece");
        leafCount = Cids.leafCount(0, 35);

        openPeriodStart = vm.getBlockNumber();
        _nextProvingPeriod(dataSetId, openPeriodStart + maxProvingPeriod, leafCount);
        for (uint256 i = 0; i < provenPeriods; i++) {
            openPeriodStart += maxProvingPeriod;
            vm.roll(openPeriodStart);
            _provePossession(dataSetId, leafCount);
            vm.roll(openPeriodStart + 1);
            _nextProvingPeriod(dataSetId, openPeriodStart + maxProvingPeriod, leafCount);
        }
        vm.roll(openPeriodStart + openEpochs);
    }

    function _provePossession(uint256 dataSetId, uint256 leafCount) internal {
        vm.prank(address(mockPDPVerifier));
        FWSSProvingModule(address(pdpServiceWithPayments))
            .possessionProven(dataSetId, leafCount, 1, CHALLENGES_PER_PROOF);
    }

    function _retargetTo(uint256 dataSetId, address newPayee) internal {
        serviceProviderRegistry.changePayee(pdpServiceWithPayments.getDataSet(dataSetId).providerId, newPayee);
        vm.prank(sp1);
        pdpServiceWithPayments.retargetDataSetPayee(dataSetId);
    }

    function _payFunds(address owner) internal view returns (uint256 funds) {
        (funds,,,) = payments.accounts(mockUSDFC, owner);
    }

    function testRetargetDataSetPayee_paysUnsettledProvenEpochs() public {
        (uint64 maxProvingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        (uint256 dataSetId,,) = _createDataSetWithUnsettledProofs(3, 100);
        DataSetInfoView memory before = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 earned = payments.getRail(before.pdpRailId).paymentRate * 3 * maxProvingPeriod;
        uint256 fundsBefore = _payFunds(sp1);

        _retargetTo(dataSetId, address(0xbeef));

        _assertPdpRailRetargeted(dataSetId, before, address(0xbeef));
        assertEq(_payFunds(sp1) - fundsBefore, earned - _networkFee(earned), "old payee should be paid at retarget");
        assertEq(_payFunds(address(0xbeef)), 0, "new payee should not be paid for earlier epochs");
    }

    function testRetargetDataSetPayee_openPeriodSplitsBetweenPayees() public {
        (uint64 maxProvingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 openEpochs = 1000;
        (uint256 dataSetId, uint256 leafCount, uint256 openPeriodStart) =
            _createDataSetWithUnsettledProofs(1, openEpochs);
        uint256 oldRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        uint256 rate = payments.getRail(oldRailId).paymentRate;

        // Nothing can settle until the open period resolves, and that must not block the retarget.
        payments.settleRail(oldRailId, openPeriodStart);
        vm.expectPartialRevert(PaymentsErrors.NoProgressInSettlement.selector);
        payments.settleRail(oldRailId, block.number);
        _retargetTo(dataSetId, address(0xbeef));

        uint256 deadline = openPeriodStart + maxProvingPeriod;
        vm.roll(deadline);
        _provePossession(dataSetId, leafCount);

        uint256 oldPayeeFunds = _payFunds(sp1);
        payments.settleRail(oldRailId, deadline);
        uint256 oldShare = rate * openEpochs;
        assertEq(_payFunds(sp1) - oldPayeeFunds, oldShare - _networkFee(oldShare), "old payee share");

        payments.settleRail(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, deadline);
        uint256 newShare = rate * (maxProvingPeriod - openEpochs);
        assertEq(_payFunds(address(0xbeef)), newShare - _networkFee(newShare), "new payee share");
    }

    function testRetargetDataSetPayee_faultedOpenPeriodPaysNobody() public {
        (uint64 maxProvingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        (uint256 dataSetId,, uint256 openPeriodStart) = _createDataSetWithUnsettledProofs(1, 1000);
        uint256 oldRailId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        _retargetTo(dataSetId, address(0xbeef));

        uint256 deadline = openPeriodStart + maxProvingPeriod;
        vm.roll(deadline + 1);
        uint256 oldPayeeFunds = _payFunds(sp1);
        payments.settleRail(oldRailId, deadline);
        payments.settleRail(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, deadline);

        assertEq(_payFunds(sp1), oldPayeeFunds, "old payee should not be paid without a proof");
        assertEq(_payFunds(address(0xbeef)), 0, "new payee should not be paid without a proof");
    }

    function testRetargetDataSetPayee_liveCacheMissRail() public {
        (uint256 dataSetId, DataSetInfoView memory before, address newPayee) = _createCDNDataSetWithRotatedPayee();
        FilecoinPayV1.RailView memory oldCacheMiss = payments.getRail(before.cacheMissRailId);
        assertEq(oldCacheMiss.endEpoch, 0, "cache-miss rail should still be live");
        assertEq(oldCacheMiss.lockupFixed, defaultCacheMissLockup, "cache-miss rail should hold its lockup");

        vm.prank(sp1);
        pdpServiceWithPayments.retargetDataSetPayee(dataSetId);

        _assertPdpRailRetargeted(dataSetId, before, newPayee);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertTrue(info.cacheMissRailId != 0, "live cache-miss rail should be replaced, not dropped");
        assertTrue(info.cacheMissRailId != before.cacheMissRailId, "cache-miss rail should be replaced");
        assertEq(info.cdnRailId, before.cdnRailId, "CDN rail should be left unchanged");

        FilecoinPayV1.RailView memory newCacheMiss = payments.getRail(info.cacheMissRailId);
        assertEq(newCacheMiss.to, newPayee, "new cache-miss rail should pay the new payee");
        assertEq(newCacheMiss.endEpoch, 0, "new cache-miss rail should be live");
        assertEq(newCacheMiss.lockupPeriod, CDN_LOCKUP_PERIOD, "new cache-miss rail should keep the CDN period");
        assertEq(newCacheMiss.lockupFixed, oldCacheMiss.lockupFixed, "cache-miss lockup should carry over");
        assertEq(newCacheMiss.paymentRate, 0, "cache-miss rails settle by one-time payment only");

        FilecoinPayV1.RailView memory drained = payments.getRail(before.cacheMissRailId);
        assertEq(drained.lockupFixed, 0, "old cache-miss rail should be drained");
        assertEq(drained.endEpoch, 0, "old cache-miss rail should not be terminated");

        // FilBeam keeps settling egress; cache-miss revenue now follows the new payee.
        _assertFilBeamSettles(dataSetId, 50000, 25000, newPayee);
    }

    function testRetargetDataSetPayee_terminatedCacheMissRail() public {
        (uint256 dataSetId, DataSetInfoView memory before, address newPayee) = _createCDNDataSetWithRotatedPayee();

        // FilBeam or the payer cancelled CDN service: the cache-miss rail is terminated but not yet settled.
        vm.prank(address(pdpServiceWithPayments));
        payments.terminateRail(before.cacheMissRailId);
        FilecoinPayV1.RailView memory terminated = payments.getRail(before.cacheMissRailId);
        assertTrue(terminated.endEpoch > 0, "cache-miss rail should be terminated");

        vm.prank(sp1);
        pdpServiceWithPayments.retargetDataSetPayee(dataSetId);

        _assertPdpRailRetargeted(dataSetId, before, newPayee);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(
            info.cacheMissRailId,
            before.cacheMissRailId,
            "terminated cache-miss rail should be retained so FilBeam can still settle it"
        );

        FilecoinPayV1.RailView memory untouched = payments.getRail(before.cacheMissRailId);
        assertEq(untouched.endEpoch, terminated.endEpoch, "terminated cache-miss rail should be left alone");
        assertEq(untouched.lockupFixed, terminated.lockupFixed, "terminated cache-miss lockup should be left alone");
        assertEq(untouched.to, before.payee, "terminated cache-miss rail should still pay the old payee");

        // Egress accrued before cancellation is still owed to the old payee, and the live CDN rail
        // is only reachable through the same call, so both must stay settleable.
        assertTrue(block.number < terminated.endEpoch, "settlement window should still be open");
        _assertFilBeamSettles(dataSetId, 50000, 25000, before.payee);
    }

    function testRetargetDataSetPayee_finalizedCacheMissRail() public {
        (uint256 dataSetId, DataSetInfoView memory before, address newPayee) = _createCDNDataSetWithRotatedPayee();

        // CDN service was cancelled long enough ago that the rail settled out and was deleted.
        vm.prank(address(pdpServiceWithPayments));
        payments.terminateRail(before.cacheMissRailId);
        uint256 endEpoch = payments.getRail(before.cacheMissRailId).endEpoch;
        vm.roll(endEpoch + 1);
        payments.settleRail(before.cacheMissRailId, endEpoch);
        vm.expectRevert();
        payments.getRail(before.cacheMissRailId);

        vm.prank(sp1);
        pdpServiceWithPayments.retargetDataSetPayee(dataSetId);

        _assertPdpRailRetargeted(dataSetId, before, newPayee);
        assertEq(
            pdpServiceWithPayments.getDataSet(dataSetId).cacheMissRailId,
            0,
            "finalized cache-miss rail should be dropped, not replaced"
        );

        // Nothing is left to settle on a finalized cache-miss rail, and because
        // settleFilBeamPaymentRails requires both rail ids, dropping it also ends FilBeam's
        // settlement of the CDN rail for this data set.
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidDataSetId.selector, dataSetId));
        vm.prank(filBeamController);
        pdpServiceWithPayments.settleFilBeamPaymentRails(dataSetId, 50000, 0);
    }

    function testGetServicePriceValues() public view {
        // Test the values returned by getServicePrice
        FWSSDataSetModule.ServicePricing memory pricing = pdpServiceWithPayments.getServicePrice();

        assertEq(pricing.pricePerTiBPerMonthNoCDN, STORAGE_PRICE_PER_TIB_PER_MONTH, "No CDN price should be 2.5 USDFC");
        assertEq(pricing.pricePerTiBCdnEgress, CDN_EGRESS_PRICE_PER_TIB, "CDN egress price should be 7 USDFC per TiB");
        assertEq(
            pricing.pricePerTiBCacheMissEgress,
            CACHE_MISS_EGRESS_PRICE_PER_TIB,
            "Cache miss egress price should be 7 USDFC per TiB"
        );
        assertEq(address(pricing.tokenAddress), address(mockUSDFC), "Token address should match USDFC");
        assertEq(pricing.epochsPerMonth, EPOCHS_PER_MONTH, "Epochs per month should be 86400");
        assertEq(pricing.datasetFeePerMonth, DATASET_FEE_PER_MONTH, "Dataset fee should be 0.12 USDFC");

        // Verify the values are in expected range
        assert(pricing.pricePerTiBPerMonthNoCDN < 10 ** 20); // Less than 10^20
        assert(pricing.pricePerTiBCdnEgress < 10 ** 20); // Less than 10^20
        assert(pricing.pricePerTiBCacheMissEgress < 10 ** 20); // Less than 10^20
    }

    function testGetEffectiveRatesValues() public view {
        // Test the values returned by getEffectiveRates
        (uint256 serviceFee, uint256 spPayment) = pdpServiceWithPayments.getEffectiveRates();

        uint256 decimals = 18; // MockUSDFC uses 18 decimals in tests
        // Total is 2.5 USDFC with 18 decimals
        uint256 expectedTotal = 25 * 10 ** (decimals - 1);

        // Test setup uses 0% commission
        uint256 expectedServiceFee = 0; // 0% commission
        uint256 expectedSpPayment = expectedTotal; // 100% goes to SP

        assertEq(serviceFee, expectedServiceFee, "Service fee should be 0 with 0% commission");
        assertEq(spPayment, expectedSpPayment, "SP payment should be 2.5 * 10^18");
        assertEq(serviceFee + spPayment, expectedTotal, "Total should equal 2.5 * 10^18");

        // Verify the values are in expected range
        assert(serviceFee + spPayment < 10 ** 20); // Less than 10^20
    }
}
