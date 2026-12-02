// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {console, Test, Vm} from "forge-std/Test.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Cids} from "@pdp/Cids.sol";
import {MyERC1967Proxy} from "@pdp/ERC1967Proxy.sol";
import {SessionKeyRegistry} from "@session-key-registry/SessionKeyRegistry.sol";

import {IFilecoinWarmStorageService} from "../src/interfaces/IFilecoinWarmStorageService.sol";
import {CHALLENGES_PER_PROOF} from "../src/lib/FWSSConstants.sol";
import {FWSSDataSetModule} from "../src/modules/FWSSDataSetModule.sol";
import {DataSetInfoView, DataSetStatus} from "../src/lib/FWSSViewTypes.sol";
import {IFilecoinServiceMetadata} from "../src/IFilecoinServiceMetadata.sol";
import {IDataSetAuthorizer} from "../src/interfaces/IDataSetAuthorizer.sol";
import {LibSignatureVerification} from "../src/lib/LibSignatureVerification.sol";
import {FilecoinWarmStorageServiceStateLibrary} from "../src/lib/FilecoinWarmStorageServiceStateLibrary.sol";
import {FilecoinPayV1, IValidator} from "@fws-payments/FilecoinPayV1.sol";
import {MockERC20, MockPDPVerifier} from "./mocks/SharedMocks.sol";
import {Errors} from "../src/Errors.sol";
import {DATASET_FEE_PER_MONTH, LIFECYCLE_RESERVE_TARGET} from "../src/lib/PriceListUSDFC.sol";

import {PDPOffering} from "./PDPOffering.sol";
import {ServiceProviderRegistry} from "../src/ServiceProviderRegistry.sol";
import {FilecoinWarmStorageServiceFixture} from "./helpers/FilecoinWarmStorageServiceFixture.sol";
import {_combinedMonthlyStorageRate} from "./helpers/StoragePricingHelpers.sol";
import {FWSSDeployer} from "../script/lib/FWSSDeployer.sol";

contract TestDataSetAuthorizer is IDataSetAuthorizer {
    SessionKeyRegistry internal immutable sessionKeyRegistry;
    mapping(uint256 => mapping(address => bool)) public allowed;
    mapping(uint256 => address[]) internal allowedAccounts;

    constructor(SessionKeyRegistry _sessionKeyRegistry) {
        sessionKeyRegistry = _sessionKeyRegistry;
    }

    function allow(uint256 dataSetId, address account) external {
        if (!allowed[dataSetId][account]) {
            allowed[dataSetId][account] = true;
            allowedAccounts[dataSetId].push(account);
        }
    }

    function isAuthorized(
        uint256 dataSetId,
        address, // payer
        bytes32 operation,
        bytes32 digest,
        bytes calldata signature,
        bytes calldata // operationData
    ) external view returns (bool) {
        address signer = LibSignatureVerification.recoverSigner(digest, signature);
        if (allowed[dataSetId][signer]) {
            return true;
        }

        address[] storage accounts = allowedAccounts[dataSetId];
        for (uint256 i = 0; i < accounts.length; i++) {
            if (sessionKeyRegistry.authorizationExpiry(accounts[i], signer, operation) >= block.timestamp) {
                return true;
            }
        }
        return false;
    }
}

contract RevertingDataSetAuthorizer is IDataSetAuthorizer {
    function isAuthorized(uint256, address, bytes32, bytes32, bytes calldata, bytes calldata)
        external
        pure
        returns (bool)
    {
        revert("authorizer called");
    }
}

contract OperationDataCheckingAuthorizer is IDataSetAuthorizer {
    bytes32 private constant ADD_PIECES_TYPEHASH = keccak256(
        "AddPieces(uint256 clientDataSetId,uint256 nonce,Cid[] pieceData,PieceMetadata[] pieceMetadata)"
        "Cid(bytes data)" "MetadataEntry(string key,string value)"
        "PieceMetadata(uint256 pieceIndex,MetadataEntry[] metadata)"
    );
    bytes32 private constant SCHEDULE_PIECE_REMOVALS_TYPEHASH =
        keccak256("SchedulePieceRemovals(uint256 clientDataSetId,uint256[] pieceIds)");
    bytes32 private constant TERMINATE_SERVICE_TYPEHASH = keccak256("TerminateService(uint256 dataSetId)");

    address internal immutable signer;
    bytes32 internal expectedOperation;
    uint256 internal expectedDataSetId;
    uint256 internal expectedClientDataSetId;
    uint256 internal expectedNonce;
    bytes32 internal expectedCidDataHash;
    uint256 internal expectedPieceId;

    constructor(address _signer) {
        signer = _signer;
    }

    function expectAdd(uint256 dataSetId, uint256 clientDataSetId, uint256 nonce, bytes32 cidDataHash) external {
        expectedOperation = ADD_PIECES_TYPEHASH;
        expectedDataSetId = dataSetId;
        expectedClientDataSetId = clientDataSetId;
        expectedNonce = nonce;
        expectedCidDataHash = cidDataHash;
    }

    function expectRemoval(uint256 dataSetId, uint256 clientDataSetId, uint256 pieceId) external {
        expectedOperation = SCHEDULE_PIECE_REMOVALS_TYPEHASH;
        expectedDataSetId = dataSetId;
        expectedClientDataSetId = clientDataSetId;
        expectedPieceId = pieceId;
    }

    function expectTerminate(uint256 dataSetId) external {
        expectedOperation = TERMINATE_SERVICE_TYPEHASH;
        expectedDataSetId = dataSetId;
    }

    function isAuthorized(
        uint256 dataSetId,
        address, // payer
        bytes32 operation,
        bytes32 digest,
        bytes calldata signature,
        bytes calldata operationData
    ) external view returns (bool) {
        if (
            dataSetId != expectedDataSetId || operation != expectedOperation
                || LibSignatureVerification.recoverSigner(digest, signature) != signer
        ) {
            return false;
        }

        if (operation == ADD_PIECES_TYPEHASH) {
            (
                uint256 clientDataSetId,
                uint256 nonce,
                Cids.Cid[] memory pieces,
                string[][] memory keys,
                string[][] memory values
            ) = abi.decode(operationData, (uint256, uint256, Cids.Cid[], string[][], string[][]));
            return clientDataSetId == expectedClientDataSetId && nonce == expectedNonce && pieces.length == 1
                && keccak256(pieces[0].data) == expectedCidDataHash && keys.length == 1 && keys[0].length == 1
                && values.length == 1 && values[0].length == 1
                && keccak256(bytes(keys[0][0])) == keccak256(bytes("path"))
                && keccak256(bytes(values[0][0])) == keccak256(bytes("/acl/piece"));
        }

        if (operation == SCHEDULE_PIECE_REMOVALS_TYPEHASH) {
            (uint256 clientDataSetId, uint256[] memory pieceIds) = abi.decode(operationData, (uint256, uint256[]));
            return clientDataSetId == expectedClientDataSetId && pieceIds.length == 1 && pieceIds[0] == expectedPieceId;
        }

        // Terminate carries no operationData; dataSetId is passed directly and already checked above.
        return dataSetId == expectedDataSetId;
    }
}

/// Mutates its own storage while deciding. Only succeeds because `isAuthorized` is now a CALL:
/// under the old `view` surface FWSS STATICCALL'd it and any SSTORE would revert.
contract StatefulDataSetAuthorizer is IDataSetAuthorizer {
    uint256 public callCount;

    function isAuthorized(uint256, address, bytes32, bytes32, bytes calldata, bytes calldata) external returns (bool) {
        callCount++;
        return true;
    }
}

/// Calls the library exactly as FWSS does. The library is inlined, so the transient reentrancy latch
/// lives in this harness's context and spans the whole call frame.
contract VerifyAuthorizerHarness {
    address internal constant PAYER = address(0xBEEF);

    function callVerify(address authorizer, uint256 dataSetId) external returns (address) {
        return LibSignatureVerification.verifyTerminateServiceAuthorization(
            PAYER, dataSetId, authorizer, "", bytes32(0), SessionKeyRegistry(address(0))
        );
    }
}

/// Re-enters the authorization path from inside `isAuthorized`. With a harness set, the nested
/// authorization must trip the latch; with none it is a plain always-authorize implementation.
contract ReenteringDataSetAuthorizer is IDataSetAuthorizer {
    VerifyAuthorizerHarness public harness;

    function setHarness(VerifyAuthorizerHarness _harness) external {
        harness = _harness;
    }

    function isAuthorized(uint256 dataSetId, address, bytes32, bytes32, bytes calldata, bytes calldata)
        external
        returns (bool)
    {
        if (address(harness) != address(0)) {
            harness.callVerify(address(this), dataSetId);
        }
        return true;
    }
}

contract FilecoinWarmStorageServiceTest is FilecoinWarmStorageServiceFixture {
    using SafeERC20 for MockERC20;
    using PDPOffering for PDPOffering.Schema;

    function testInitialState() public view {
        assertEq(
            pdpServiceWithPayments.pdpVerifierAddress(),
            address(mockPDPVerifier),
            "PDP verifier address should be set correctly"
        );
        assertEq(
            pdpServiceWithPayments.paymentsContractAddress(),
            address(payments),
            "FilecoinPayV1 contract address should be set correctly"
        );
        assertEq(
            address(pdpServiceWithPayments.usdfcTokenAddress()),
            address(mockUSDFC),
            "USDFC token address should be set correctly"
        );
        assertEq(
            pdpServiceWithPayments.filBeamControllerAddress(),
            filBeamController,
            "FilBeam address should be set correctly"
        );
        assertEq(
            pdpServiceWithPayments.serviceCommissionBps(),
            0, // 0%
            "Service commission should be set correctly"
        );
        (uint64 maxProvingPeriod, uint256 challengeWindow, uint256 challengesPerProof,) =
            pdpServiceWithPayments.getPDPConfig();
        assertEq(maxProvingPeriod, 2880, "Max proving period should be set correctly");
        assertEq(challengeWindow, 60, "Challenge window size should be set correctly");
        assertEq(challengesPerProof, 5, "Challenges per proof should be 5");
    }

    function testFilecoinServiceDeployedEvent() public {
        vm.recordLogs();
        IFilecoinServiceMetadata metadata = IFilecoinServiceMetadata(
            address(
                _deployFWSS(
                    FWSSDeployment({
                        payments: address(payments),
                        pdpVerifier: address(mockPDPVerifier),
                        usdfc: address(mockUSDFC),
                        filBeamBeneficiary: filBeamBeneficiary,
                        serviceProviderRegistry: address(serviceProviderRegistry),
                        sessionKeyRegistry: address(sessionKeyRegistry),
                        maxProvingPeriod: 2880,
                        challengeWindowSize: 60,
                        filBeamController: filBeamController
                    })
                )
            )
        );

        Vm.Log[] memory entries = vm.getRecordedLogs();
        bytes32 eventSignature = keccak256("FilecoinServiceDeployed(string,string)");
        bool found;
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics.length == 1 && entries[i].topics[0] == eventSignature) {
                (string memory emittedName, string memory emittedDescription) =
                    abi.decode(entries[i].data, (string, string));
                assertEq(emittedName, metadata.name(), "Event name should match metadata");
                assertEq(emittedDescription, metadata.description(), "Event description should match metadata");
                found = true;
            }
        }

        assertTrue(found, "FilecoinServiceDeployed event should be emitted");
    }

    function testServiceMetadata() public view {
        IFilecoinServiceMetadata metadata = IFilecoinServiceMetadata(address(pdpServiceWithPayments));
        string memory serviceName = metadata.name();
        string memory serviceDescription = metadata.description();
        string memory serviceHomepage = metadata.homepage();

        assertEq(serviceName, "Filecoin Warm Storage Service", "Service name should match");
        assertEq(
            serviceDescription,
            "Warm storage service for the Filecoin Onchain Cloud. Manages PDP-backed datasets, Filecoin Pay storage rails, lifecycle fees, and optional CDN payment rails.",
            "Service description should match"
        );
        assertEq(serviceHomepage, "https://github.com/FilOzone/filecoin-services", "Service homepage should match");
        assertLe(bytes(serviceDescription).length, 256, "Service description should not exceed 256 bytes");
        assertLe(bytes(serviceHomepage).length, 256, "Service homepage should not exceed 256 bytes");
    }

    // Constants for calculations
    function testGlobalParameters() public view {
        // These parameters should be the same as in SimplePDPService
        (uint64 maxProvingPeriod, uint256 challengeWindow, uint256 challengesPerProof,) =
            pdpServiceWithPayments.getPDPConfig();
        assertEq(maxProvingPeriod, 2880, "Max proving period should be 2880 epochs");
        assertEq(challengeWindow, 60, "Challenge window should be 60 epochs");
        assertEq(challengesPerProof, 5, "Challenges per proof should be 5");
    }

    // Pricing Tests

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
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedCreateData);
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
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, largePieceData, 1, FAKE_SIGNATURE, keys, values);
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
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedCreateData);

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
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, pieceData, 1, FAKE_SIGNATURE, keys, values);

        // Get rate after adding piece - should be updated immediately, not waiting for nextProvingPeriod
        FilecoinPayV1.RailView memory railAfterAdd = payments.getRail(railId);
        uint256 rateAfterAdd = railAfterAdd.paymentRate;

        // Rate should have increased (1 TiB costs ~2.5 USDFC/month, much more than minimum 0.06)
        assertGt(rateAfterAdd, initialRate, "Rate should increase immediately after adding piece");
    }

    // Per-byte rate calculation: leafCount is in Fr32-expanded leaves and must be reduced by
    // the 127/128 expansion ratio before pricing. See FilOzone/filecoin-services#451.

    function testUpdatePaymentRates_NextProvingPeriodAfterRemovalUsesRawSize() public {
        address payer = makeAddr("rawSizeRemovalClient");
        mockUSDFC.safeTransfer(payer, 100e18);
        vm.startPrank(payer);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        mockUSDFC.approve(address(payments), 100e18);
        payments.deposit(mockUSDFC, payer, 100e18);
        vm.stopPrank();

        (string[] memory dsKeys, string[] memory dsValues) = _getSingleMetadataKV("label", "Removal Raw Size Test");
        bytes memory createData = abi.encode(payer, uint256(7002), dsKeys, dsValues, FAKE_SIGNATURE);
        makeSignaturePass(payer);
        vm.prank(serviceProvider);
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, createData);

        // Two pieces; we'll remove one and verify nextProvingPeriod recomputes on the remaining.
        Cids.Cid[] memory pieceData = new Cids.Cid[](2);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("piece_a"));
        pieceData[1] = Cids.CommPv2FromDigest(0, 35, keccak256("piece_b"));
        uint256 perPieceLeaves = Cids.leafCount(0, 35);

        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments, dataSetId, 0, pieceData, 1, FAKE_SIGNATURE, new string[](0), new string[](0)
        );

        (uint64 provingPeriod,,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstDeadline = block.number + provingPeriod;
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, 2 * perPieceLeaves, "");

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 1;
        makeSignaturePass(payer);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        // Advance past the deadline and call nextProvingPeriod with the post-removal leaf count.
        vm.roll(firstDeadline + 1);
        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, firstDeadline + provingPeriod, perPieceLeaves, ""
        );

        uint256 actualRate = payments.getRail(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId).paymentRate;
        uint256 expectedRate = _combinedMonthlyStorageRate(Cids.leafCountToRawSize(perPieceLeaves));
        assertEq(actualRate, expectedRate, "post-removal rate should use combined monthly raw-size pricing");
    }

    function testGetDataSetSizeInBytes_ReturnsRawSize() public pure {
        // Deprecated helper now returns an upper-bound raw size (was previously Fr32-expanded size).
        assertEq(FilecoinWarmStorageServiceStateLibrary.getDataSetSizeInBytes(0), 0);
        assertEq(FilecoinWarmStorageServiceStateLibrary.getDataSetSizeInBytes(4), 127);
        uint256 leaves1GiB = 1 << 25;
        assertEq(
            FilecoinWarmStorageServiceStateLibrary.getDataSetSizeInBytes(leaves1GiB),
            Cids.leafCountToRawSize(leaves1GiB)
        );
    }

    function deleteDataSetForClient(
        address provider,
        address,
        /* clientAddress */
        uint256 dataSetId
    )
        internal
    {
        // Delete the data set as the provider
        vm.prank(provider);
        mockPDPVerifier.deleteDataSet(pdpServiceWithPayments, dataSetId, bytes(""));
    }

    function testGetClientDataSets_EmptyClient() public view {
        // Test with a client that has no data sets
        DataSetInfoView[] memory dataSets = pdpServiceWithPayments.getClientDataSets(client);

        assertEq(dataSets.length, 0, "Should return empty array for client with no data sets");
    }

    function testGetClientDataSets_SingleDataSet() public {
        // Create a single data set for the client
        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("label", "Test Data Set");

        createDataSetForClient(sp1, client, metadataKeys, metadataValues);

        // Get data sets
        DataSetInfoView[] memory dataSets = pdpServiceWithPayments.getClientDataSets(client);

        // Verify results
        assertEq(dataSets.length, 1, "Should return one data set");
        assertEq(dataSets[0].payer, client, "Payer should match");
        assertEq(dataSets[0].payee, sp1, "Payee should match");
        assertEq(dataSets[0].clientDataSetId, 0, "First data set ID should be 0");
        assertGt(dataSets[0].pdpRailId, 0, "Rail ID should be set");
    }

    function testGetClientDataSets_MultipleDataSets() public {
        // Create multiple data sets for the client
        (string[] memory metadataKeys1, string[] memory metadataValues1) = _getSingleMetadataKV("label", "Metadata 1");
        (string[] memory metadataKeys2, string[] memory metadataValues2) = _getSingleMetadataKV("label", "Metadata 2");

        createDataSetForClient(sp1, client, metadataKeys1, metadataValues1);
        createDataSetForClient(sp2, client, metadataKeys2, metadataValues2);

        // Get data sets
        DataSetInfoView[] memory dataSets = pdpServiceWithPayments.getClientDataSets(client);

        // Verify results
        assertEq(dataSets.length, 2, "Should return two data sets");

        // Check first data set
        assertEq(dataSets[0].payer, client, "First data set payer should match");
        assertEq(dataSets[0].payee, sp1, "First data set payee should match");
        assertEq(dataSets[0].clientDataSetId, 0, "First data set ID should be 0");

        // Check second data set
        assertEq(dataSets[1].payer, client, "Second data set payer should match");
        assertEq(dataSets[1].payee, sp2, "Second data set payee should match");
        assertEq(dataSets[1].clientDataSetId, 1, "Second data set ID should be 1");
    }

    function testGetClientDataSets_TerminatedDataSets() public {
        (string[] memory metadataKeys1, string[] memory metadataValues1) = _getSingleMetadataKV("label", "Metadata 1");
        (string[] memory metadataKeys2, string[] memory metadataValues2) = _getSingleMetadataKV("label", "Metadata 2");
        (string[] memory metadataKeys3, string[] memory metadataValues3) = _getSingleMetadataKV("label", "Metadata 3");

        // Create multiple data sets for the client
        createDataSetForClient(sp1, client, metadataKeys1, metadataValues1);
        uint256 dataSet2 = createDataSetForClient(sp2, client, metadataKeys2, metadataValues2);
        createDataSetForClient(sp1, client, metadataKeys3, metadataValues3);

        // Verify we have 3 datasets initially
        DataSetInfoView[] memory dataSets = pdpServiceWithPayments.getClientDataSets(client);
        assertEq(dataSets.length, 3, "Should return three data sets initially");

        // Terminate the second dataset (dataSet2) - client terminates
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSet2);

        // Verify the dataset is now terminated (paymentEndEpoch > 0)
        DataSetInfoView memory terminatedInfo = pdpServiceWithPayments.getDataSet(dataSet2);
        assertTrue(terminatedInfo.pdpEndEpoch > 0, "Dataset 2 should have paymentEndEpoch set after termination");

        // Verify getClientDataSets still returns all 3 datasets (termination doesn't exclude from list)
        dataSets = pdpServiceWithPayments.getClientDataSets(client);
        assertEq(dataSets.length, 3, "Should return all three data sets after termination");

        // Verify the terminated dataset has correct status
        assertTrue(dataSets[1].pdpEndEpoch > 0, "Dataset 2 should have paymentEndEpoch > 0");
    }

    function testGetClientDataSets_ExcludesDeletedDataSets() public {
        // Create multiple data sets for the client
        (string[] memory metadataKeys1, string[] memory metadataValues1) = _getSingleMetadataKV("label", "Metadata 1");
        (string[] memory metadataKeys2, string[] memory metadataValues2) = _getSingleMetadataKV("label", "Metadata 2");
        (string[] memory metadataKeys3, string[] memory metadataValues3) = _getSingleMetadataKV("label", "Metadata 3");

        createDataSetForClient(sp1, client, metadataKeys1, metadataValues1);
        uint256 dataSet2 = createDataSetForClient(sp2, client, metadataKeys2, metadataValues2);
        createDataSetForClient(sp1, client, metadataKeys3, metadataValues3);

        // Verify we have 3 datasets initially
        DataSetInfoView[] memory dataSets = pdpServiceWithPayments.getClientDataSets(client);
        assertEq(dataSets.length, 3, "Should return three data sets initially");

        // Terminate the second dataset (dataSet2)
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSet2);

        // Verify termination status
        DataSetInfoView memory terminatedInfo = pdpServiceWithPayments.getDataSet(dataSet2);
        assertTrue(terminatedInfo.pdpEndEpoch > 0, "Dataset 2 should be terminated");

        // Advance block number to be greater than the end epoch to allow deletion
        vm.roll(terminatedInfo.pdpEndEpoch + 1);

        // Settle the rail before deletion (required by the settlement check)
        FilecoinPayV1.RailView memory rail = payments.getRail(terminatedInfo.pdpRailId);
        payments.settleRail(terminatedInfo.pdpRailId, rail.endEpoch);

        // Delete the second dataset (dataSet2) - this should completely remove it
        deleteDataSetForClient(sp2, client, dataSet2);

        // Verify getClientDataSets now only returns 2 datasets (the deleted one is completely gone)
        dataSets = pdpServiceWithPayments.getClientDataSets(client);
        assertEq(dataSets.length, 2, "Should return only 2 data sets after deletion");

        // Verify the deleted dataset is completely gone
        for (uint256 i = 0; i < dataSets.length; i++) {
            assertTrue(dataSets[i].clientDataSetId != 1, "Deleted dataset should not be in returned array");
        }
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
        pdpServiceWithPayments.storageProviderChanged(testDataSetId, sp2, sp2, testExtraData);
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
        pdpServiceWithPayments.storageProviderChanged(testDataSetId, sp1, sp2, testExtraData);
    }

    // Data Set Payment Termination Tests

    function testTerminateServiceLifecycle() public {
        console.log("=== Test: Data Set Payment Termination Lifecycle ===");

        // 0. Verify that DataSet with ID 1 is not found
        DataSetStatus status = pdpServiceWithPayments.getDataSetStatus(1);
        assertEq(uint256(status), uint256(DataSetStatus.Inactive), "expected Inactive");

        // 1. Setup: Create a dataset with CDN enabled.
        console.log("1. Setting up: Creating dataset with service provider");

        (string[] memory metadataKeys, string[] memory metadataValues) = _getSingleMetadataKV("withCDN", "");

        // Prepare data set creation data
        FWSSDataSetModule.DataSetCreateData memory createData = FWSSDataSetModule.DataSetCreateData({
            clientDataSetId: 0,
            metadataKeys: metadataKeys,
            metadataValues: metadataValues,
            payer: client,
            signature: FAKE_SIGNATURE
        });

        bytes memory encodedData = abi.encode(
            createData.payer,
            createData.clientDataSetId,
            createData.metadataKeys,
            createData.metadataValues,
            createData.signature
        );

        // Setup client payment approval and deposit
        vm.startPrank(client);
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true,
            1000e18, // rate allowance
            1000e18, // lockup allowance
            365 days // max lockup period
        );
        uint256 depositAmount = 100e18;
        mockUSDFC.approve(address(payments), depositAmount);
        payments.deposit(mockUSDFC, client, depositAmount);
        vm.stopPrank();

        // Create data set
        makeSignaturePass(client);
        vm.prank(serviceProvider);
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedData);
        console.log("Created data set with ID:", dataSetId);

        status = pdpServiceWithPayments.getDataSetStatus(dataSetId);
        assertEq(uint256(status), uint256(DataSetStatus.Inactive), "expected Inactive (no pieces yet)");

        // 2. Submit a valid proof.
        console.log("\n2. Starting proving period and submitting proof");
        // Start proving period
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), block.number);

        // Warp to challenge window
        uint256 provingDeadline = pdpServiceWithPayments.provingDeadline(dataSetId);
        vm.roll(provingDeadline - (challengeWindow / 2));

        assertFalse(
            pdpServiceWithPayments.provenPeriods(
                dataSetId, pdpServiceWithPayments.getProvingPeriodForEpoch(dataSetId, block.number)
            )
        );

        // Submit proof
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, 5);
        assertTrue(
            pdpServiceWithPayments.provenPeriods(
                dataSetId, pdpServiceWithPayments.getProvingPeriodForEpoch(dataSetId, block.number)
            )
        );
        console.log("Proof submitted successfully");

        status = pdpServiceWithPayments.getDataSetStatus(dataSetId);
        assertEq(uint256(status), uint256(DataSetStatus.Active), "expected Active");

        // 3. Terminate payment
        console.log("\n3. Terminating payment rails");
        console.log("Current block:", block.number);
        vm.prank(client); // client terminates
        pdpServiceWithPayments.terminateService(dataSetId);

        // 4. Assertions
        // Check pdpEndEpoch is set
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertTrue(info.pdpEndEpoch > 0, "pdpEndEpoch should be set after termination");
        console.log("PDP termination successful. PDP end epoch:", info.pdpEndEpoch);
        // CDN service persists through the lockup window — metadata and rails still active
        (bool exists, string memory withCDN) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        assertTrue(exists, "withCDN metadata should still exist after terminateService");
        assertEq(withCDN, "", "withCDN value should be empty string");
        FilecoinPayV1.RailView memory cdnRailView = payments.getRail(info.cdnRailId);
        assertEq(cdnRailView.endEpoch, 0, "CDN rail should still be active after terminateService");
        FilecoinPayV1.RailView memory cacheMissRailView = payments.getRail(info.cacheMissRailId);
        assertEq(cacheMissRailView.endEpoch, 0, "Cache miss rail should still be active after terminateService");

        // check status remains active (terminated datasets are still Active)
        status = pdpServiceWithPayments.getDataSetStatus(dataSetId);
        assertEq(uint256(status), uint256(DataSetStatus.Active), "expected Active (terminating)");

        // Ensure piecesAdded reverts
        console.log("\n4. Testing operations after termination");
        console.log("Testing piecesAdded - should revert (payment terminated)");
        vm.prank(address(mockPDPVerifier));
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        bytes32 pieceData = hex"010203";
        pieces[0] = Cids.CommPv2FromDigest(0, 4, pieceData);

        bytes memory addPiecesExtraData = abi.encode(FAKE_SIGNATURE, metadataKeys, metadataValues);
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, dataSetId));
        pdpServiceWithPayments.piecesAdded(dataSetId, 0, pieces, addPiecesExtraData);
        console.log("[OK] piecesAdded correctly reverted after termination");

        console.log("Testing dataSetDeleted - should revert (in grace period)");
        vm.prank(address(mockPDPVerifier));
        vm.expectRevert(abi.encodeWithSelector(Errors.PaymentRailsNotFinalized.selector, dataSetId, info.pdpEndEpoch));
        pdpServiceWithPayments.dataSetDeleted(dataSetId, 10, bytes(""));

        // Wait for payment end epoch to elapse
        console.log("\n5. Rolling past payment end epoch");
        console.log("Current block:", block.number);
        console.log("Rolling to block:", info.pdpEndEpoch + 1);
        vm.roll(info.pdpEndEpoch + 1);

        // check status is still Active as data set is not yet deleted from PDP
        status = pdpServiceWithPayments.getDataSetStatus(dataSetId);
        assertEq(uint256(status), uint256(DataSetStatus.Active), "expected Active (terminating)");

        // Ensure other functions also revert now
        console.log("\n6. Testing operations after payment end epoch");
        // piecesScheduledRemove
        console.log("Testing piecesScheduledRemove - should revert (beyond payment end epoch)");
        vm.prank(address(mockPDPVerifier));
        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        bytes memory scheduleRemoveData = abi.encode(FAKE_SIGNATURE);
        makeSignaturePass(client);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.DataSetPaymentBeyondEndEpoch.selector, dataSetId, info.pdpEndEpoch, block.number
            )
        );
        mockPDPVerifier.piecesScheduledRemove(dataSetId, pieceIds, address(pdpServiceWithPayments), scheduleRemoveData);
        console.log("[OK] piecesScheduledRemove correctly reverted");

        // possessionProven
        console.log("Testing possessionProven - should revert (beyond payment end epoch)");
        vm.prank(address(mockPDPVerifier));
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.DataSetPaymentBeyondEndEpoch.selector, dataSetId, info.pdpEndEpoch, block.number
            )
        );
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, 5);
        console.log("[OK] possessionProven correctly reverted");

        // nextProvingPeriod
        console.log("Testing nextProvingPeriod - should revert (beyond payment end epoch)");
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.DataSetPaymentBeyondEndEpoch.selector, dataSetId, info.pdpEndEpoch, block.number
            )
        );
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, block.number + maxProvingPeriod, 100, "");
        console.log("[OK] nextProvingPeriod correctly reverted");

        // Roll past the last period deadline to allow settlement
        vm.roll(info.pdpEndEpoch + maxProvingPeriod + 1);

        // Settle the rail before deletion
        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, rail.endEpoch);

        console.log("\n7. Testring dataSetDeleted");
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.dataSetDeleted(dataSetId, 10, bytes(""));

        status = pdpServiceWithPayments.getDataSetStatus(dataSetId);
        assertEq(uint256(status), uint256(DataSetStatus.Inactive), "expected Inactive (deleted)");

        // CDN rails terminated in dataSetDeleted
        FilecoinPayV1.RailView memory cdnRailAfter = payments.getRail(info.cdnRailId);
        assertTrue(cdnRailAfter.endEpoch > 0, "CDN rail should be terminated after dataSetDeleted");
        FilecoinPayV1.RailView memory cacheMissRailAfter = payments.getRail(info.cacheMissRailId);
        assertTrue(cacheMissRailAfter.endEpoch > 0, "Cache miss rail should be terminated after dataSetDeleted");

        // withCDN metadata cleared as part of dataset cleanup
        (exists,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        assertFalse(exists, "withCDN metadata should be cleared after dataSetDeleted");

        console.log("\n=== Test completed successfully! ===");
    }

    // ============================================================
    // terminateService extraData / session-key tests
    // ============================================================

    function testMetadataQueries() public {
        // Test 1: Dataset with no metadata
        string[] memory emptyKeys = new string[](0);
        string[] memory emptyValues = new string[](0);
        uint256 dataSetId1 = createDataSetForClient(sp1, client, emptyKeys, emptyValues);

        // Test 2: Dataset with CDN metadata
        (string[] memory cdnKeys, string[] memory cdnValues) = _getSingleMetadataKV("withCDN", "true");
        uint256 dataSetId2 = createDataSetForClient(sp1, client, cdnKeys, cdnValues);

        // Test 3: Dataset with regular metadata
        string[] memory metaKeys = new string[](1);
        string[] memory metaValues = new string[](1);
        metaKeys[0] = "label";
        metaValues[0] = "test";
        uint256 dataSetId3 = createDataSetForClient(sp1, client, metaKeys, metaValues);

        // Test 4: Dataset with multiple metadata including CDN
        string[] memory bothKeys = new string[](2);
        string[] memory bothValues = new string[](2);
        bothKeys[0] = "label";
        bothValues[0] = "test";
        bothKeys[1] = "withCDN";
        bothValues[1] = "true";
        uint256 dataSetId4 = createDataSetForClient(sp1, client, bothKeys, bothValues);

        // Verify dataset with multiple metadata keys
        (bool exists1, string memory value) = pdpServiceWithPayments.getDataSetMetadata(dataSetId4, "label");
        assertTrue(exists1, "label key should exist");
        assertEq(value, "test", "label value should be 'test' for dataset 4");
        (bool exists2,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId4, "withCDN");
        (, value) = pdpServiceWithPayments.getDataSetMetadata(dataSetId4, "withCDN");
        assertTrue(exists2, "withCDN key should exist");
        assertEq(value, "true", "withCDN value should be 'true' for dataset 4");

        // Verify CDN metadata queries work correctly
        (bool exists3,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId2, "withCDN");
        (, value) = pdpServiceWithPayments.getDataSetMetadata(dataSetId2, "withCDN");
        assertTrue(exists3, "withCDN key should exist");
        assertEq(value, "true", "withCDN value should be 'true' for dataset 2");

        (bool exists4,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId1, "withCDN");
        (, value) = pdpServiceWithPayments.getDataSetMetadata(dataSetId1, "withCDN");
        assertFalse(exists4, "withCDN key should not exist");
        assertEq(value, "", "withCDN key should not exist in dataset 1");

        // Test getAllDataSetMetadata with no metadata
        (string[] memory keys, string[] memory values) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId1);
        assertEq(keys.length, 0, "Should return empty arrays for no metadata");
        assertEq(values.length, 0, "Should return empty arrays for no metadata");

        // Test getAllDataSetMetadata with metadata
        (keys, values) = pdpServiceWithPayments.getAllDataSetMetadata(dataSetId3);
        assertEq(keys.length, 1, "Should have one key");
        assertEq(keys[0], "label", "Key should be label");
        assertEq(values[0], "test", "Value should be test");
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
                emit IFilecoinWarmStorageService.PieceAdded(dataSetId, pieceId + i, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(abi.encodeWithSelector(Errors.MetadataKeyExceedsMaxLength.selector, 0, 32, keyLength));
                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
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
                emit IFilecoinWarmStorageService.PieceAdded(dataSetId, pieceId + i, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(
                    abi.encodeWithSelector(
                        Errors.MetadataValueExceedsMaxLength.selector, 0, MAX_VALUE_LENGTH, valueLength
                    )
                );
                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + i, pieceData, encodedData);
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
                emit IFilecoinWarmStorageService.PieceAdded(dataSetId, pieceId + testIdx, pieceData[0], keys, values);

                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + testIdx, pieceData, encodedData);
            } else {
                // Should fail for exceeding max
                vm.expectRevert(
                    abi.encodeWithSelector(Errors.TooManyMetadataKeys.selector, MAX_KEYS_PER_PIECE, keyCount)
                );
                vm.prank(address(mockPDPVerifier));
                pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + testIdx, pieceData, encodedData);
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
            emit IFilecoinWarmStorageService.PieceAdded(dataSetId, pieceId, pieceData[0], allKeys[0], allValues[0]);

            vm.prank(address(mockPDPVerifier));
            pdpServiceWithPayments.piecesAdded(dataSetId, pieceId, pieceData, encodedData);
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
            pdpServiceWithPayments.piecesAdded(dataSetId, pieceId + totalPieces, pieceData, encodedData);
            console.log("encodedData length (exceeding limits):", encodedData.length);
        }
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
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId, pieceData[0], allKeys[0], allValues[0]);
        vm.expectEmit(true, false, false, true);
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId + 1, pieceData[1], allKeys[1], allValues[1]);
        vm.expectEmit(true, false, false, true);
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId + 2, pieceData[2], allKeys[2], allValues[2]);

        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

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
        pdpServiceWithPayments.piecesAdded(dataSetId, pieceId, pieceData, encodedData1);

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
        pdpServiceWithPayments.piecesAdded(dataSetId, pieceId, pieceData, encodedData2);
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
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId, pieceData[0], allKeys[0], allValues[0]);
        vm.expectEmit(true, false, false, true);
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId + 1, pieceData[1], allKeys[1], allValues[1]);

        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);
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
        emit IFilecoinWarmStorageService.PieceAdded(dataSetId, firstPieceId, pieceData[0], emptyMetadata, emptyMetadata);
        vm.expectEmit(true, false, false, true);
        emit IFilecoinWarmStorageService.PieceAdded(
            dataSetId, firstPieceId + 1, pieceData[1], emptyMetadata, emptyMetadata
        );

        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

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
        pdpServiceWithPayments.piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);

        encodedData = abi.encode(firstPieceId + 8001, perPieceMetadata, emptyMetadata, FAKE_SIGNATURE);
        vm.expectRevert(abi.encodeWithSelector(Errors.MetadataArrayCountMismatch.selector, 0, numPieces));
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.piecesAdded(dataSetId, firstPieceId, pieceData, encodedData);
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

    // =========================================================================
    // Nonce Tests
    // =========================================================================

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
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedCreateData);

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // First add with nonce 1 should succeed
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, pieceData, 1, FAKE_SIGNATURE, keys, values);

        // Attempt to reuse nonce 1 should fail
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 1));
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 1, pieceData, 1, FAKE_SIGNATURE, keys, values);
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
        uint256 dataSetId = mockPDPVerifier.createDataSet(pdpServiceWithPayments, encodedCreateData);

        // Prepare piece data
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("test_piece_1")));
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);

        // Use nonce 999 with firstAdded 0 - should succeed
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, pieceData, 999, FAKE_SIGNATURE, keys, values);

        // Use nonce 1 with firstAdded 1 - should succeed (nonce != firstAdded is fine)
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 1, pieceData, 1, FAKE_SIGNATURE, keys, values);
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
            pdpServiceWithPayments,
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
            pdpServiceWithPayments,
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
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId1, 0, pieceData, 42, FAKE_SIGNATURE, keys, values);

        // Attempt to reuse nonce 42 on second dataset (same client) - should fail
        makeSignaturePass(client);
        vm.expectRevert(abi.encodeWithSelector(Errors.ClientDataSetAlreadyRegistered.selector, 42));
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId2, 0, pieceData, 42, FAKE_SIGNATURE, keys, values);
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
            pdpServiceWithPayments,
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
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, pieceData, 777, FAKE_SIGNATURE, keys, values);

        // Different nonce should work
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(pdpServiceWithPayments, dataSetId, 0, pieceData, 888, FAKE_SIGNATURE, keys, values);
    }

    function testAuthorizerReentrancyLatchBlocksReentry() public {
        VerifyAuthorizerHarness harness = new VerifyAuthorizerHarness();
        ReenteringDataSetAuthorizer authorizer = new ReenteringDataSetAuthorizer();
        authorizer.setHarness(harness);

        // isAuthorized re-enters authorization in the same (harness) transient context. The latch is
        // already held, so the nested call reverts and that revert bubbles out through the outer call.
        vm.expectRevert(Errors.AuthorizerReentrancy.selector);
        harness.callVerify(address(authorizer), 1);
    }

    function testAuthorizerReentrancyLatchClearsBetweenCalls() public {
        VerifyAuthorizerHarness harness = new VerifyAuthorizerHarness();
        ReenteringDataSetAuthorizer authorizer = new ReenteringDataSetAuthorizer(); // no harness -> no reentry

        // Two independent authorizations in one transaction both succeed: the latch is released after
        // each call and does not leak into the next.
        assertEq(harness.callVerify(address(authorizer), 1), address(0xBEEF));
        assertEq(harness.callVerify(address(authorizer), 2), address(0xBEEF));
    }
}

contract SignatureCheckingService {
    function doRecoverSigner(bytes32 messageHash, bytes memory signature) public pure returns (address) {
        return LibSignatureVerification.recoverSigner(messageHash, signature);
    }

    function doVerifyCreateDataSetSignature(
        address payer,
        bytes memory signature,
        bytes32 digest,
        SessionKeyRegistry sessionKeyRegistry
    ) public view {
        LibSignatureVerification.verifyCreateDataSetSignature(payer, signature, digest, sessionKeyRegistry);
    }
}

contract FilecoinWarmStorageServiceSignatureTest is Test {
    using SafeERC20 for MockERC20;

    // Contracts
    SignatureCheckingService public pdpService;
    MockPDPVerifier public mockPDPVerifier;
    FilecoinPayV1 public payments;
    MockERC20 public mockUSDFC;
    ServiceProviderRegistry public serviceProviderRegistry;

    // Test accounts with known private keys
    address public payer;
    uint256 public payerPrivateKey;
    address public creator;
    address public wrongSigner;
    uint256 public wrongSignerPrivateKey;
    uint256 public filBeamControllerPrivateKey;
    address public filBeamController;
    uint256 public filBeamBeneficiaryPrivateKey;
    address public filBeamBeneficiary;

    SessionKeyRegistry sessionKeyRegistry = new SessionKeyRegistry();

    function setUp() public {
        // Set up test accounts with known private keys
        payerPrivateKey = 0x1234567890123456789012345678901234567890123456789012345678901234;
        payer = vm.addr(payerPrivateKey);

        wrongSignerPrivateKey = 0x9876543210987654321098765432109876543210987654321098765432109876;
        wrongSigner = vm.addr(wrongSignerPrivateKey);

        filBeamControllerPrivateKey = 0xabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdef;
        filBeamController = vm.addr(filBeamControllerPrivateKey);

        filBeamBeneficiaryPrivateKey = 0x133713371337133713371337133713371337133713371337133713371337;
        filBeamBeneficiary = vm.addr(filBeamBeneficiaryPrivateKey);

        creator = address(0xf2);

        // Deploy mock contracts
        mockUSDFC = new MockERC20();
        mockPDPVerifier = new MockPDPVerifier();

        // Deploy actual ServiceProviderRegistry
        ServiceProviderRegistry registryImpl = new ServiceProviderRegistry(2);
        bytes memory registryInitData = abi.encodeWithSelector(ServiceProviderRegistry.initialize.selector);
        MyERC1967Proxy registryProxy = new MyERC1967Proxy(address(registryImpl), registryInitData);
        serviceProviderRegistry = ServiceProviderRegistry(address(registryProxy));

        // Deploy FilecoinPayV1 contract (no longer upgradeable)
        payments = new FilecoinPayV1();

        // Deploy the signature checking service (standalone, no proxy needed)
        pdpService = new SignatureCheckingService();

        // Fund the payer
        mockUSDFC.safeTransfer(payer, 1000 * 10 ** 18); // 1000 USDFC
    }

    // Test the recoverSigner function indirectly through signature verification
    function testRecoverSignerWithValidSignature() public view {
        // Create the message hash that should be signed
        bytes32 messageHash = keccak256(abi.encode(42));

        // Sign the message hash with the payer's private key
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(payerPrivateKey, messageHash);
        bytes memory validSignature = abi.encodePacked(r, s, v);

        // Test that the signature verifies correctly
        address recoveredSigner = pdpService.doRecoverSigner(messageHash, validSignature);
        assertEq(recoveredSigner, payer, "Should recover the correct signer address");
    }

    function testRecoverSignerWithWrongSigner() public view {
        // Create the message hash
        bytes32 messageHash = keccak256(abi.encode(42));

        // Sign with wrong signer's private key
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(wrongSignerPrivateKey, messageHash);
        bytes memory wrongSignature = abi.encodePacked(r, s, v);

        // Test that the signature recovers the wrong signer (not the expected payer)
        address recoveredSigner = pdpService.doRecoverSigner(messageHash, wrongSignature);
        assertEq(recoveredSigner, wrongSigner, "Should recover the wrong signer address");
        assertTrue(recoveredSigner != payer, "Should not recover the expected payer address");
    }

    function testRecoverSignerInvalidLength() public {
        bytes32 messageHash = keccak256(abi.encode(42));
        bytes memory invalidSignature = abi.encodePacked(bytes32(0), bytes16(0)); // Wrong length (48 bytes instead of 65)

        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidSignatureLength.selector, 65, invalidSignature.length));
        pdpService.doRecoverSigner(messageHash, invalidSignature);
    }

    function testRecoverSignerInvalidValue() public {
        bytes32 messageHash = keccak256(abi.encode(42));

        // Create signature with invalid v value
        bytes32 r = bytes32(uint256(1));
        bytes32 s = bytes32(uint256(2));
        uint8 v = 25; // Invalid v value (should be 27 or 28)
        bytes memory invalidSignature = abi.encodePacked(r, s, v);

        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedSignatureV.selector, 25));
        pdpService.doRecoverSigner(messageHash, invalidSignature);
    }

    // ecrecover returns address(0) for a well-formed signature that recovers to no key.
    bytes private constant ZERO_RECOVERING_SIGNATURE = abi.encodePacked(bytes32(0), bytes32(0), uint8(27));

    function testRecoverSignerRejectsZeroAddress() public {
        vm.expectRevert(Errors.SignatureRecoveryFailed.selector);
        pdpService.doRecoverSigner(keccak256(abi.encode(42)), ZERO_RECOVERING_SIGNATURE);
    }

    function testVerifyRejectsZeroSignerEvenWhenPayerAuthorizedIt() public {
        bytes32[] memory permissions = new bytes32[](1);
        permissions[0] = LibSignatureVerification.CREATE_DATA_SET_TYPEHASH;
        vm.prank(payer);
        sessionKeyRegistry.login(address(0), type(uint256).max, permissions, "test");

        vm.expectRevert(Errors.SignatureRecoveryFailed.selector);
        pdpService.doVerifyCreateDataSetSignature(
            payer, ZERO_RECOVERING_SIGNATURE, keccak256(abi.encode(42)), sessionKeyRegistry
        );
    }

    function testVerifyAcceptsPayerAndAuthorizedSessionKey() public {
        bytes32 digest = keccak256(abi.encode(42));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(payerPrivateKey, digest);
        pdpService.doVerifyCreateDataSetSignature(payer, abi.encodePacked(r, s, v), digest, sessionKeyRegistry);

        bytes32[] memory permissions = new bytes32[](1);
        permissions[0] = LibSignatureVerification.CREATE_DATA_SET_TYPEHASH;
        vm.prank(payer);
        sessionKeyRegistry.login(wrongSigner, type(uint256).max, permissions, "test");
        (v, r, s) = vm.sign(wrongSignerPrivateKey, digest);
        pdpService.doVerifyCreateDataSetSignature(payer, abi.encodePacked(r, s, v), digest, sessionKeyRegistry);
    }
}

// Test contract for upgrade scenarios
contract FilecoinWarmStorageServiceUpgradeTest is Test, FWSSDeployer {
    IFilecoinWarmStorageService public warmStorageService;
    MockPDPVerifier public mockPDPVerifier;
    FilecoinPayV1 public payments;
    MockERC20 public mockUSDFC;
    ServiceProviderRegistry public serviceProviderRegistry;

    address public deployer;
    address public filBeamController;
    address public filBeamBeneficiary;

    SessionKeyRegistry sessionKeyRegistry = new SessionKeyRegistry();

    function setUp() public {
        deployer = address(this);
        filBeamController = address(0xf2);
        filBeamBeneficiary = address(0xf3);

        // Deploy mock contracts
        mockUSDFC = new MockERC20();
        mockPDPVerifier = new MockPDPVerifier();

        // Deploy actual ServiceProviderRegistry
        ServiceProviderRegistry registryImpl = new ServiceProviderRegistry(2);
        bytes memory registryInitData = abi.encodeWithSelector(ServiceProviderRegistry.initialize.selector);
        MyERC1967Proxy registryProxy = new MyERC1967Proxy(address(registryImpl), registryInitData);
        serviceProviderRegistry = ServiceProviderRegistry(address(registryProxy));

        // Deploy FilecoinPayV1 contract (no longer upgradeable)
        payments = new FilecoinPayV1();

        warmStorageService = _deployFWSS(
            FWSSDeployment({
                payments: address(payments),
                pdpVerifier: address(mockPDPVerifier),
                usdfc: address(mockUSDFC),
                filBeamBeneficiary: filBeamBeneficiary,
                serviceProviderRegistry: address(serviceProviderRegistry),
                sessionKeyRegistry: address(sessionKeyRegistry),
                maxProvingPeriod: 2880,
                challengeWindowSize: 60,
                filBeamController: filBeamController
            })
        );
    }

    function testConfigureProvingPeriod() public {
        // Test that we can call configureProvingPeriod to set new proving period parameters
        uint64 newMaxProvingPeriod = 120; // 2 hours
        uint256 newChallengeWindowSize = 30;

        // This should work since we're using reinitializer(2)
        warmStorageService.configureProvingPeriod(newMaxProvingPeriod, newChallengeWindowSize);

        // Verify the values were set correctly
        (uint64 updatedMaxProvingPeriod, uint256 updatedChallengeWindow,,) = warmStorageService.getPDPConfig();
        assertEq(updatedMaxProvingPeriod, newMaxProvingPeriod, "Max proving period should be updated");
        assertEq(updatedChallengeWindow, newChallengeWindowSize, "Challenge window size should be updated");
    }

    function testNextPDPChallengeWindowStartRevertsWithoutProvingPeriod() public {
        // This should revert since no data set exists with proving period initialized
        vm.expectRevert(abi.encodeWithSelector(Errors.ProvingPeriodNotInitialized.selector, 999));
        warmStorageService.nextPDPChallengeWindowStart(999);

        // Note: We can't fully test nextPDPChallengeWindowStart without creating a data set
        // and initializing its proving period, which requires the full PDP system setup.
        // The function is tested indirectly through the PDP system integration tests.
    }

    function testConfigureProvingPeriodWithInvalidParameters() public {
        // Test that configureChallengePeriod validates parameters correctly

        // Test zero max proving period
        vm.expectRevert(abi.encodeWithSelector(Errors.MaxProvingPeriodZero.selector));
        warmStorageService.configureProvingPeriod(0, 30);

        // Test zero challenge window size
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidChallengeWindowSize.selector, 120, 0));
        warmStorageService.configureProvingPeriod(120, 0);

        // Test challenge window size >= max proving period
        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidChallengeWindowSize.selector, 120, 120));
        warmStorageService.configureProvingPeriod(120, 120);

        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidChallengeWindowSize.selector, 120, 150));
        warmStorageService.configureProvingPeriod(120, 150);
    }
}

contract ValidatePaymentTest is FilecoinWarmStorageServiceFixture {
    /**
     * @notice Test: All epochs proven - should pay full amount
     */
    function testValidatePayment_AllEpochsProven() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();

        // Capture activation epoch BEFORE calling nextProvingPeriod
        uint256 _activationEpoch = vm.getBlockNumber();
        uint256 firstChallengeEpoch = _activationEpoch + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstChallengeEpoch, 100, "");

        uint256 firstDeadline = _activationEpoch + maxProvingPeriod;

        // Submit proof for period 0
        vm.roll(firstChallengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Move just past the first deadline
        vm.roll(firstDeadline + 1);

        uint256 secondDeadline = firstDeadline + maxProvingPeriod;
        uint256 challengeEpoch1 = secondDeadline - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch1, 100, "");

        // Submit proof for period 1
        vm.roll(challengeEpoch1);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Move to period 2
        vm.roll(secondDeadline + 1);
        uint256 thirdDeadline = secondDeadline + maxProvingPeriod;
        uint256 challengeEpoch2 = thirdDeadline - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch2, 100, "");

        // Submit proof for period 2
        vm.roll(challengeEpoch2);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Now validate payment for epochs within these proven periods
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = _activationEpoch; // exclusive start
        uint256 toEpoch = _activationEpoch + (maxProvingPeriod * 3); // inclusive end, all 3 periods
        uint256 proposedAmount = 1000e6;

        // Move past the periods we're validating, so that toEpoch becomes less than block.number
        vm.roll(toEpoch);
        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Should pay full amount since all epochs are proven
        assertEq(result.modifiedAmount, proposedAmount, "Should pay full amount");
        assertEq(result.settleUpto, toEpoch, "Should settle to end epoch");
    }

    /**
     * @notice Test: No epochs proven - should pay nothing
     */
    function testValidatePayment_NoEpochsProven() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving but don't submit any proofs
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Move forward 3 periods without submitting proofs
        vm.roll(activationEpoch + (maxProvingPeriod * 3));

        // Validate payment
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch; // exclusive
        uint256 toEpoch = vm.getBlockNumber() - 1;
        uint256 proposedAmount = 1000e6;

        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Should settle two unproven periods
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, activationEpoch + (maxProvingPeriod * 2), "Should not settle last period");
        assertEq(result.note, "No proven epochs in the requested range");

        mockPDPVerifier.nextProvingPeriod(
            pdpServiceWithPayments, dataSetId, challengeEpoch + maxProvingPeriod * 2, 100, ""
        );

        // Should settle up to start of current period
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, activationEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, activationEpoch + (maxProvingPeriod * 2), "Should not settle last period");
        assertEq(result.note, "No proven epochs in the requested range");

        // For partial first period, settlement doesn't advance until deadline passed
        vm.roll(activationEpoch + maxProvingPeriod);
        toEpoch = activationEpoch + 1;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, activationEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, activationEpoch, "Should not settle partial first period");
        assertEq(result.note, "No proven epochs in the requested range");

        // Never settle less than 1 proving period when that period is unproven
        vm.roll(activationEpoch + (maxProvingPeriod * 3));
        fromEpoch = activationEpoch + maxProvingPeriod * 2;
        toEpoch = activationEpoch + maxProvingPeriod * 2 + 1;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, fromEpoch, "Should not settle");
        assertEq(result.note, "No proven epochs in the requested range");

        // Settle only up to the start of current period
        fromEpoch = activationEpoch + maxProvingPeriod * 2 - 2;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, activationEpoch + maxProvingPeriod * 2, "Should not settle into last period");
        assertEq(result.note, "No proven epochs in the requested range");

        // Settle only up to the start of current period
        fromEpoch = activationEpoch + maxProvingPeriod / 2;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, activationEpoch + maxProvingPeriod * 2, "Should not settle into last period");
        assertEq(result.note, "No proven epochs in the requested range");
    }

    /**
     * @notice Test: Some epochs proven - should pay proportionally
     */
    function testValidatePayment_SomeEpochsProven() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstChallengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstChallengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Submit proof for period 0
        vm.roll(firstChallengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Move to period 1 - DON'T submit proof
        uint256 deadline0 = activationEpoch + maxProvingPeriod;
        vm.roll(deadline0 + 1);
        uint256 challengeEpoch1 = deadline0 + 1 + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch1, 100, "");

        // Skip proof for period 1

        // Move to period 2 and submit proof
        uint256 deadline1 = deadline0 + maxProvingPeriod;
        vm.roll(deadline1 + 1);
        uint256 challengeEpoch2 = deadline1 + 1 + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch2, 100, "");

        vm.roll(challengeEpoch2);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Validate payment for all 3 periods
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch;
        uint256 toEpoch = activationEpoch + (maxProvingPeriod * 3);
        uint256 proposedAmount = 3000e6;

        vm.roll(toEpoch + 1);

        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Should pay 2/3 of amount (2 proven periods out of 3)
        uint256 totalEpochs = toEpoch - fromEpoch;
        uint256 provenEpochs = maxProvingPeriod * 2;
        uint256 expectedAmount = (proposedAmount * provenEpochs) / totalEpochs;

        assertEq(result.modifiedAmount, expectedAmount, "Should pay for 2/3 of epochs");
        assertTrue(result.settleUpto > fromEpoch, "Should settle past start");
    }

    function testValidatePayment_FirstPeriodUnproven() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstChallengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstChallengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();
        assertEq(activationEpoch, pdpServiceWithPayments.provingActivationEpoch(dataSetId));

        // Skip proof for period 0

        // Move to period 1
        uint256 deadline0 = activationEpoch + maxProvingPeriod;
        vm.roll(deadline0 + 1);
        uint256 challengeEpoch1 = deadline0 + 1 + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch1, 100, "");

        // Prove period 1
        vm.roll(challengeEpoch1);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Move to period 2 and submit proof
        uint256 deadline1 = deadline0 + maxProvingPeriod;
        vm.roll(deadline1 + 1);
        uint256 challengeEpoch2 = deadline1 + 1 + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch2, 100, "");

        vm.roll(challengeEpoch2);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        assertFalse(pdpServiceWithPayments.provenPeriods(dataSetId, 0));
        assertTrue(pdpServiceWithPayments.provenPeriods(dataSetId, 1));
        assertTrue(pdpServiceWithPayments.provenPeriods(dataSetId, 2));

        // Validate payment for all 3 periods
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch;
        uint256 toEpoch = activationEpoch + (maxProvingPeriod * 3);
        uint256 proposedAmount = 3000e6;

        vm.roll(toEpoch + 1);

        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        assertTrue(result.settleUpto == toEpoch, "Should settle toEpoch");
        // Should pay 2/3 of amount (2 proven periods out of 3)
        uint256 totalEpochs = toEpoch - fromEpoch;
        uint256 provenEpochs = maxProvingPeriod * 2;
        uint256 expectedAmount = (proposedAmount * provenEpochs) / totalEpochs;

        assertEq(result.modifiedAmount, expectedAmount, "Should pay for 2/3 of epochs");

        // Verify can settle unproven period if that period has passed
        fromEpoch = activationEpoch;
        toEpoch = activationEpoch + maxProvingPeriod / 2;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0);
        assertEq(result.settleUpto, toEpoch, "Should partial-settle faulted period");

        // Verify cannot settle unproven period on deadline
        vm.roll(activationEpoch + maxProvingPeriod);
        toEpoch = activationEpoch + maxProvingPeriod;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0);
        assertEq(result.settleUpto, fromEpoch, "Should not partial-settle current unproven period");

        // Verify can settle through fault period that just ended
        vm.roll(activationEpoch + maxProvingPeriod + 1);
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, 0);
        assertEq(result.settleUpto, toEpoch, "Should partial-settle previous fault period");

        // Verify can settle past fault for partial payment of proven period
        toEpoch = activationEpoch + maxProvingPeriod + 1;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        expectedAmount = proposedAmount / (1 + maxProvingPeriod);
        assertEq(result.modifiedAmount, expectedAmount);
        assertEq(result.settleUpto, toEpoch, "Should partial-settle beyond fault period");

        // Settle first epoch in proven period after fault
        fromEpoch = activationEpoch + maxProvingPeriod;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        expectedAmount = proposedAmount;
        assertEq(result.modifiedAmount, expectedAmount);
        assertEq(result.settleUpto, toEpoch, "Should first proven epoch after fault period");

        // Settle last epoch in fault period
        fromEpoch = activationEpoch + maxProvingPeriod - 1;
        toEpoch = activationEpoch + maxProvingPeriod;
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        expectedAmount = 0;
        assertEq(result.modifiedAmount, expectedAmount);
        assertEq(result.settleUpto, toEpoch, "Should settle last epoch in fault period");
    }

    /**
     * @notice After all pieces are removed the dataset becomes empty. The PDPVerifier signals
     * this by passing NO_CHALLENGE_SCHEDULED (0) to nextProvingPeriod, which resets
     * provingDeadlines to 0. Subsequent possessionProven calls must revert, and
     * validatePayment must return 0 for epochs that fall in the now-empty period.
     */
    function testEmptyDataset_CannotProveAfterAllPiecesRemoved() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "WillEmpty");

        // Add a single piece so the dataset is non-empty and proving can start
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("piece_to_remove"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        // Start the first proving period
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstDeadline = block.number + maxProvingPeriod;
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, leafCount, "");

        uint256 activationEpoch = block.number;

        // Submit a valid proof for period 0
        vm.roll(firstDeadline - (challengeWindow / 2));
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, leafCount, 12345, CHALLENGES_PER_PROOF);

        // Schedule removal of the only piece
        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        // Advance past the first deadline; PDPVerifier signals the dataset is now empty by
        // passing challengeEpoch = NO_CHALLENGE_SCHEDULED (0).
        vm.roll(firstDeadline + 1);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, 0, 0, "");

        // provingDeadlines is now 0 — possessionProven must revert
        vm.prank(address(mockPDPVerifier));
        vm.expectRevert(abi.encodeWithSelector(Errors.ProvingNotStarted.selector, dataSetId));
        pdpServiceWithPayments.possessionProven(dataSetId, 0, 12345, CHALLENGES_PER_PROOF);

        // validatePayment for an epoch range that falls entirely in the empty period must
        // return 0 (the period is faulted — no proof was submitted before proving stopped).
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 emptyFrom = activationEpoch + maxProvingPeriod; // start of the now-empty period
        uint256 emptyTo = activationEpoch + maxProvingPeriod * 2; // one full period later

        vm.roll(emptyTo + 1);
        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, 1000e18, emptyFrom, emptyTo, 0);

        assertEq(result.modifiedAmount, 0, "No payment to SP for empty period after all pieces removed");
    }

    function testEmptyDataset_ReactivationPreservesProvingTimeline() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Reactivated");
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("original-piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstDeadline = block.number + maxProvingPeriod;
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, leafCount, "");
        uint256 activationEpoch = vm.getBlockNumber();

        vm.roll(firstDeadline - (challengeWindow / 2));
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, leafCount, 12345, CHALLENGES_PER_PROOF);

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );

        vm.roll(firstDeadline + 1);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, 0, 0, "");
        mockPDPVerifier.setDataSetLeafCount(dataSetId, 0);

        assertEq(pdpServiceWithPayments.provingDeadline(dataSetId), 0, "Empty dataset should suspend proving");
        assertEq(
            pdpServiceWithPayments.provingActivationEpoch(dataSetId),
            activationEpoch,
            "Empty dataset should retain its activation epoch"
        );

        vm.roll(activationEpoch + maxProvingPeriod * 3 + (maxProvingPeriod / 2));
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("reactivated-piece"));
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            1,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
        uint256 additionEpoch = vm.getBlockNumber();

        uint256 challengeWindowStart = pdpServiceWithPayments.nextPDPChallengeWindowStart(dataSetId);
        uint256 reactivationDeadline = challengeWindowStart + challengeWindow;
        uint256 challengeEpoch = challengeWindowStart + (challengeWindow / 2);
        assertEq(
            (reactivationDeadline - activationEpoch) % maxProvingPeriod,
            0,
            "Reactivation deadline should remain aligned to original activation"
        );
        assertGe(
            challengeEpoch - additionEpoch,
            maxProvingPeriod - (challengeWindow / 2),
            "Challenge should retain finality headroom"
        );
        assertLt(
            challengeEpoch - additionEpoch, maxProvingPeriod * 2, "Challenge should remain within two proving periods"
        );

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, leafCount, "");

        assertEq(
            pdpServiceWithPayments.provingActivationEpoch(dataSetId),
            activationEpoch,
            "Reactivation should preserve the original activation epoch"
        );
        assertEq(
            pdpServiceWithPayments.provingDeadline(dataSetId),
            reactivationDeadline,
            "Callback should accept the deadline returned by the state view"
        );
        assertTrue(pdpServiceWithPayments.provenPeriods(dataSetId, 0), "Original proven period should remain recorded");

        uint256 reactivationPeriod = pdpServiceWithPayments.getProvingPeriodForEpoch(dataSetId, challengeEpoch);
        assertFalse(
            pdpServiceWithPayments.provenPeriods(dataSetId, reactivationPeriod),
            "Reactivated period should not inherit an old proof bit"
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        (uint256 oldSettlementAmount,,,, uint256 oldSettlementEpoch,) =
            payments.settleRail(info.pdpRailId, firstDeadline);
        assertGt(oldSettlementAmount, 0, "Original proven period should remain payable");
        assertEq(oldSettlementEpoch, firstDeadline, "Original period should settle after reactivation");

        vm.roll(challengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, leafCount, 67890, CHALLENGES_PER_PROOF);
        assertTrue(
            pdpServiceWithPayments.provenPeriods(dataSetId, reactivationPeriod),
            "Reactivated proof should use its canonical period ID"
        );

        uint256 reactivationPeriodStart = reactivationDeadline - maxProvingPeriod;
        uint256 requestedEpochs = challengeEpoch - additionEpoch;
        uint256 provenEpochs = challengeEpoch - reactivationPeriodStart;
        uint256 proposedAmount = requestedEpochs * 1e6;
        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, additionEpoch, challengeEpoch, 0);
        assertEq(
            result.modifiedAmount,
            provenEpochs * 1e6,
            "Payment should cover only the proven canonical portion after reactivation"
        );
        assertEq(result.settleUpto, challengeEpoch, "Proven reactivation period should settle normally");
    }

    function testEmptyDataset_ReactivationRejectsPreviouslyProvenPeriod() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Reactivated");
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("original-piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstDeadline = block.number + maxProvingPeriod;
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, leafCount, "");

        vm.roll(firstDeadline - (challengeWindow / 2));
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, leafCount, 12345, CHALLENGES_PER_PROOF);

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, 0, 0, "");
        mockPDPVerifier.setDataSetLeafCount(dataSetId, 0);

        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("reactivated-piece"));
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            1,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        uint256 firstAllowedDeadline = firstDeadline + maxProvingPeriod;
        uint256 firstAllowedWindowStart = firstAllowedDeadline - challengeWindow;
        assertEq(
            pdpServiceWithPayments.nextPDPChallengeWindowStart(dataSetId),
            firstAllowedWindowStart,
            "State view should skip the previously proven period"
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InvalidChallengeEpoch.selector,
                dataSetId,
                firstAllowedWindowStart,
                firstAllowedDeadline,
                firstDeadline
            )
        );
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, leafCount, "");

        uint256 challengeEpoch = firstAllowedWindowStart + (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, leafCount, "");

        assertTrue(pdpServiceWithPayments.provenPeriods(dataSetId, 0), "Original period should remain proven");
        assertFalse(pdpServiceWithPayments.provenPeriods(dataSetId, 1), "Reactivated period should require a new proof");
        assertEq(
            pdpServiceWithPayments.provingDeadline(dataSetId),
            firstAllowedDeadline,
            "Reactivation should resume at the first safe deadline"
        );
    }

    function testEmptyDataset_ReactivationRejectsFarFutureChallengeEpoch() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Reactivated");
        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("original-piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstDeadline = block.number + maxProvingPeriod;
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstDeadline, leafCount, "");

        vm.roll(firstDeadline - (challengeWindow / 2));
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, leafCount, 12345, CHALLENGES_PER_PROOF);

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 0;
        makeSignaturePass(client);
        mockPDPVerifier.piecesScheduledRemove(
            dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, 0, 0, "");
        mockPDPVerifier.setDataSetLeafCount(dataSetId, 0);

        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("reactivated-piece"));
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            1,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        uint256 firstAllowedDeadline = firstDeadline + maxProvingPeriod;
        uint256 firstAllowedWindowStart = firstAllowedDeadline - challengeWindow;

        // A challengeEpoch landing in the period *after* the earliest allowed one must still be
        // rejected -- the SP cannot defer resumed proving by picking a later canonical period.
        uint256 farFutureChallengeEpoch = firstAllowedDeadline + maxProvingPeriod - (challengeWindow / 2);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InvalidChallengeEpoch.selector,
                dataSetId,
                firstAllowedWindowStart,
                firstAllowedDeadline,
                farFutureChallengeEpoch
            )
        );
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, farFutureChallengeEpoch, leafCount, "");
    }

    /**
     * @notice Test: Request range before activation - should advance without payment
     */
    function testValidatePayment_BeforeActivationSettlesWithZeroPayment() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        vm.roll(block.number + 1000);

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch - 500;
        uint256 toEpoch = activationEpoch - 100;

        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, 1000e6, fromEpoch, toEpoch, 0);

        assertEq(result.modifiedAmount, 0, "Pre-activation epochs should not be payable");
        assertEq(result.settleUpto, toEpoch, "Settlement should consume the pre-activation range");
    }

    function testValidatePayment_ActivationBoundarySettlesWithZeroPayment() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 proposedAmount = 1000e6;

        vm.prank(address(payments));
        IValidator.ValidationResult memory result = pdpServiceWithPayments.validatePayment(
            info.pdpRailId, proposedAmount, activationEpoch - 1, activationEpoch, 0
        );

        assertEq(result.modifiedAmount, 0, "Activation boundary should not be payable");
        assertEq(result.settleUpto, activationEpoch, "Should settle to activation boundary");
        assertEq(result.note, "No proving activity");
    }

    function testSettleRail_EndEpochAtActivationBoundaryFinalizes() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("activation-boundary-piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        FilecoinPayV1.RailView memory railBeforeActivation = payments.getRail(info.pdpRailId);

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        vm.roll(block.number + 3);
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, leafCount, "");

        uint256 activationEpoch = vm.getBlockNumber();
        assertEq(pdpServiceWithPayments.provingActivationEpoch(dataSetId), activationEpoch, "Activation epoch mismatch");
        assertLt(railBeforeActivation.settledUpTo, activationEpoch, "Rail should need activation-boundary settlement");

        bytes memory sig = abi.encode(FAKE_SIGNATURE);
        makeSignaturePass(client);
        vm.prank(sp1);
        pdpServiceWithPayments.terminateService(dataSetId, sig);

        DataSetInfoView memory terminatedInfo = pdpServiceWithPayments.getDataSet(dataSetId);
        FilecoinPayV1.RailView memory terminatedRail = payments.getRail(terminatedInfo.pdpRailId);
        assertEq(terminatedRail.lockupPeriod, 0, "Immediate termination should use zero lockup period");
        assertEq(terminatedRail.endEpoch, activationEpoch, "End epoch should equal activation epoch");

        (uint256 settledAmount,,,, uint256 finalEpoch,) =
            payments.settleRail(terminatedInfo.pdpRailId, terminatedRail.endEpoch);

        assertEq(settledAmount, 0, "Pre-activation settlement should not pay");
        assertEq(finalEpoch, activationEpoch, "Rail should settle to activation boundary");

        vm.roll(activationEpoch + 1);
        vm.prank(sp1);
        mockPDPVerifier.deleteDataSet(pdpServiceWithPayments, dataSetId, "");
        assertEq(
            pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0, "Dataset should be deleted after finalization"
        );
    }

    function testSettleRail_MultiplePreActivationRateSegmentsSettleWithZeroPayment() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        Cids.Cid[] memory pieceData = new Cids.Cid[](1);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("first-pre-activation-piece"));
        uint256 leafCount = Cids.leafCount(0, 35);

        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            0,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        vm.roll(block.number + 3);
        pieceData[0] = Cids.CommPv2FromDigest(0, 35, keccak256("second-pre-activation-piece"));
        makeSignaturePass(client);
        mockPDPVerifier.addPieces(
            pdpServiceWithPayments,
            dataSetId,
            1,
            pieceData,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        FilecoinPayV1.RailView memory railBeforeActivation = payments.getRail(info.pdpRailId);
        assertLt(
            railBeforeActivation.settledUpTo, block.number, "Second addition should leave a pre-activation rate segment"
        );

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        vm.roll(block.number + 3);
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);
        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, leafCount * 2, "");

        uint256 activationEpoch = vm.getBlockNumber();
        (uint256 settledAmount,,,, uint256 finalEpoch,) = payments.settleRail(info.pdpRailId, activationEpoch);

        assertEq(settledAmount, 0, "Pre-activation rate segments should not be payable");
        assertEq(finalEpoch, activationEpoch, "Settlement should consume every pre-activation rate segment");
        assertEq(
            payments.getRail(info.pdpRailId).settledUpTo,
            activationEpoch,
            "Rail should be settled to the activation boundary"
        );
    }

    /**
     * @notice Test: Partial period coverage - epochs span within a proven period
     */
    function testValidatePayment_PartialPeriodCoverage() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Submit proof for period 0
        vm.roll(challengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Validate payment for middle portion of period 0
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch + 100; // Start 100 epochs into period
        uint256 toEpoch = activationEpoch + maxProvingPeriod - 100; // End 100 epochs before period ends
        uint256 proposedAmount = 1000e6;

        vm.roll(toEpoch + 1);

        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Since the period is proven, should pay full amount for the requested range
        assertEq(result.modifiedAmount, proposedAmount, "Should pay full amount for proven period");
        assertEq(result.settleUpto, toEpoch, "Should settle to end of range");

        vm.roll(activationEpoch + maxProvingPeriod + 1);
        result = pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);
        assertEq(result.modifiedAmount, proposedAmount, "Should pay full amount for proven period");
        assertEq(result.settleUpto, toEpoch, "Should settle to end of range");
    }

    /**
     * @notice Test: toEpoch lands exactly on period deadline with fromEpoch mid-period
     * to ensure we settle using the single-period path rather than multi-period which would
     * incur double-counting.
     */
    function testValidatePayment_ToEpochExactlyOnDeadline() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Prove period 0
        vm.roll(challengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        // fromEpoch mid-period, toEpoch exactly on the deadline, should only settle via
        // single-period logic
        uint256 fromEpoch = activationEpoch + 100;
        uint256 toEpoch = activationEpoch + maxProvingPeriod; // == period 0 deadline
        uint256 proposedAmount = 1000e6;

        // Roll past the deadline so the period is resolved
        vm.roll(toEpoch + 1);

        vm.prank(address(payments));
        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        assertEq(result.modifiedAmount, proposedAmount, "Should pay exactly full amount");
        assertEq(result.settleUpto, toEpoch, "Should settle to deadline");
    }

    // ===== Settlement with Passed Deadlines Tests =====

    /**
     * @notice Test: Settlement advances past unproven periods when deadlines have passed
     * @dev Verifies that validatePayment advances settleUpTo for periods with passed deadlines
     */
    function testValidatePayment_AdvancesPastUnprovenPeriodsWithPassedDeadlines() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Move forward 3 periods without submitting any proofs
        // All 3 period deadlines will have passed
        vm.roll(activationEpoch + (maxProvingPeriod * 3) + 1);

        // Validate payment - should advance settleUpTo to cover all passed periods
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch;
        uint256 toEpoch = activationEpoch + (maxProvingPeriod * 3);
        uint256 proposedAmount = 1000e6;

        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // With the fix, settlement should advance to toEpoch even with no proofs
        // because all period deadlines have passed
        assertEq(result.modifiedAmount, 0, "Should pay nothing for unproven epochs");
        assertEq(result.settleUpto, toEpoch, "Should advance settleUpTo to toEpoch since all deadlines passed");
    }

    /**
     * @notice Test: Settlement blocks on current period if deadline hasn't passed
     * @dev Verifies that validatePayment blocks on unproven period if deadline is still open
     */
    function testValidatePayment_BlocksOnUnprovenPeriodWithOpenDeadline() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Move forward only halfway through the first period (deadline hasn't passed)
        vm.roll(activationEpoch + (maxProvingPeriod / 2));

        // Validate payment - should NOT advance because deadline hasn't passed
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch;
        uint256 toEpoch = activationEpoch + (maxProvingPeriod / 2);
        uint256 proposedAmount = 1000e6;

        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Settlement should block because the period isn't proven and deadline hasn't passed
        assertEq(result.modifiedAmount, 0, "Should pay nothing");
        assertEq(result.settleUpto, fromEpoch, "Should not advance since deadline hasn't passed");
    }

    /**
     * @notice Test: Mixed proven and unproven periods with passed deadlines
     * @dev Verifies correct payment calculation when some periods are proven and others have passed deadlines
     */
    function testValidatePayment_MixedProvenAndUnprovenWithPassedDeadlines() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 firstChallengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, firstChallengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // Submit proof for period 0 only
        vm.roll(firstChallengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

        // Move forward past 3 periods (only period 0 is proven)
        vm.roll(activationEpoch + (maxProvingPeriod * 3) + 1);

        // Validate payment
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        uint256 fromEpoch = activationEpoch;
        uint256 toEpoch = activationEpoch + (maxProvingPeriod * 3);
        uint256 proposedAmount = 3000e6; // 1000 per period

        IValidator.ValidationResult memory result =
            pdpServiceWithPayments.validatePayment(info.pdpRailId, proposedAmount, fromEpoch, toEpoch, 0);

        // Should pay for period 0 only, but advance to toEpoch since all deadlines passed
        // Note: provenEpochs is maxProvingPeriod + 1 because of how the first period calculation
        // includes epochs from (fromEpoch, startingPeriodDeadline] which is M + 1 epochs
        uint256 totalEpochs = toEpoch - fromEpoch;
        uint256 provenEpochs = maxProvingPeriod; // Period 0 from (A, A+M]
        uint256 expectedAmount = (proposedAmount * provenEpochs) / totalEpochs;

        assertEq(result.modifiedAmount, expectedAmount, "Should pay for proven period only");
        assertEq(result.settleUpto, toEpoch, "Should advance to toEpoch since all deadlines passed");
    }

    // ===== Dataset Deletion with Settlement Check Tests =====

    /**
     * @notice Test: Dataset deletion succeeds after rail is fully settled
     * @dev Verifies that dataSetDeleted succeeds when rail.settledUpTo >= rail.endEpoch
     */
    function testDataSetDeleted_SucceedsAfterRailSettled() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Attach an authorizer so we can confirm it is cleared on deletion
        TestDataSetAuthorizer authorizer = new TestDataSetAuthorizer(sessionKeyRegistry);
        vm.prank(client);
        pdpServiceWithPayments.setDataSetAuthorizer(dataSetId, address(authorizer));
        assertEq(pdpServiceWithPayments.getDataSetAuthorizer(dataSetId), address(authorizer));

        // Start proving so we can settle with validated payments
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        // Submit proof for first period
        vm.roll(challengeEpoch);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(dataSetId, 100, 12345, CHALLENGES_PER_PROOF);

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
        mockPDPVerifier.deleteDataSet(pdpServiceWithPayments, dataSetId, bytes(""));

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
     * @notice Test: Full flow - SP abandons service, client can still settle and cleanup
     * @dev Simulates the scenario from issue #375 where SP fails to prove
     */
    function testFullFlow_SPAbandonsService_ClientCanSettleAndCleanup() public {
        uint256 dataSetId = createDataSetForServiceProviderTest(sp1, client, "Test");

        // Start proving
        (uint64 maxProvingPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 challengeEpoch = block.number + maxProvingPeriod - (challengeWindow / 2);

        mockPDPVerifier.nextProvingPeriod(pdpServiceWithPayments, dataSetId, challengeEpoch, 100, "");

        uint256 activationEpoch = vm.getBlockNumber();

        // SP abandons - no proofs submitted
        // Move past the first period deadline
        vm.roll(activationEpoch + maxProvingPeriod + 1);

        // Terminate the dataset (by client since SP abandoned)
        vm.prank(client);
        pdpServiceWithPayments.terminateService(dataSetId);

        // Get termination info
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        // Advance past the lockup period AND past the last proving period deadline
        // Settlement requires all period deadlines to have passed for unproven periods
        vm.roll(info.pdpEndEpoch + maxProvingPeriod + 1);

        // With the fix, client can now settle the rail even with no proofs
        // because all proving deadlines have passed
        FilecoinPayV1.RailView memory railBefore = payments.getRail(info.pdpRailId);
        (, uint256 clientBalanceBefore,,) = payments.getAccountInfoIfSettled(mockUSDFC, client);

        // Settle the rail - should succeed and pay nothing (no proofs)
        // After full settlement, the rail gets finalized and zeroed out
        payments.settleRail(info.pdpRailId, railBefore.endEpoch);

        (, uint256 clientBalanceAfter,,) = payments.getAccountInfoIfSettled(mockUSDFC, client);

        // Client should not have lost money (SP got nothing because no proofs)
        assertGe(clientBalanceAfter, clientBalanceBefore, "Client should not have paid for unproven service");

        // SP can delete the dataset (rail is fully settled/finalized)
        vm.prank(sp1);
        mockPDPVerifier.deleteDataSet(pdpServiceWithPayments, dataSetId, bytes(""));

        // Verify dataset is deleted (pdpRailId == 0 indicates deleted/unregistered)
        DataSetInfoView memory deletedInfo = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(deletedInfo.pdpRailId, 0, "Dataset should be deleted");
    }
}

// ===== Client Data Set Pagination Tests =====

contract ClientDataSetPaginationTest is FilecoinWarmStorageServiceFixture {
    // Helper to create N datasets for the default client, alternating between sp1 and sp2
    function _createNDataSets(uint256 n) internal returns (uint256[] memory dataSetIds) {
        dataSetIds = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            (string[] memory keys, string[] memory values) =
                _getSingleMetadataKV("label", string.concat("DataSet ", Strings.toString(i)));
            address provider = (i % 2 == 0) ? sp1 : sp2;
            dataSetIds[i] = createDataSetForClient(provider, client, keys, values);
        }
    }

    // --- getClientDataSetsLength ---

    function testGetClientDataSetsLength_Empty() public view {
        assertEq(pdpServiceWithPayments.getClientDataSetsLength(client), 0, "Empty client should have 0 data sets");
    }

    function testGetClientDataSetsLength_AfterCreation() public {
        _createNDataSets(5);
        assertEq(pdpServiceWithPayments.getClientDataSetsLength(client), 5, "Should report 5 data sets");
    }

    // --- clientDataSets (paginated) ---

    function testClientDataSetsPaginated_Empty() public view {
        uint256[] memory ids = pdpServiceWithPayments.clientDataSets(client, 0, 10);
        assertEq(ids.length, 0, "Empty client should return empty array");
    }

    function testClientDataSetsPaginated_FullPage() public {
        uint256[] memory created = _createNDataSets(5);

        uint256[] memory page = pdpServiceWithPayments.clientDataSets(client, 0, 3);
        assertEq(page.length, 3, "Should return 3 IDs");
        assertEq(page[0], created[0], "First ID should match");
        assertEq(page[1], created[1], "Second ID should match");
        assertEq(page[2], created[2], "Third ID should match");
    }

    function testClientDataSetsPaginated_SecondPage() public {
        uint256[] memory created = _createNDataSets(5);

        uint256[] memory page = pdpServiceWithPayments.clientDataSets(client, 3, 3);
        assertEq(page.length, 2, "Should return remaining 2 IDs");
        assertEq(page[0], created[3], "First ID should match");
        assertEq(page[1], created[4], "Second ID should match");
    }

    function testClientDataSetsPaginated_OffsetBeyondLength() public {
        _createNDataSets(3);

        uint256[] memory page = pdpServiceWithPayments.clientDataSets(client, 10, 5);
        assertEq(page.length, 0, "Offset beyond length should return empty array");
    }

    function testClientDataSetsPaginated_LimitZeroReturnsAll() public {
        uint256[] memory created = _createNDataSets(5);

        // limit=0 from offset 0 returns all
        uint256[] memory all = pdpServiceWithPayments.clientDataSets(client, 0, 0);
        assertEq(all.length, 5, "limit=0 should return all data sets");

        // limit=0 from offset 2 returns remaining
        uint256[] memory remaining = pdpServiceWithPayments.clientDataSets(client, 2, 0);
        assertEq(remaining.length, 3, "limit=0 from offset 2 should return 3");
        assertEq(remaining[0], created[2], "First remaining ID should match");
    }

    function testClientDataSetsPaginated_LimitExceedsRemaining() public {
        uint256[] memory created = _createNDataSets(3);

        uint256[] memory page = pdpServiceWithPayments.clientDataSets(client, 1, 100);
        assertEq(page.length, 2, "Should clamp to remaining items");
        assertEq(page[0], created[1], "First ID should match");
        assertEq(page[1], created[2], "Second ID should match");
    }

    function testClientDataSetsPaginated_ConsistencyWithUnpaginated() public {
        _createNDataSets(7);

        // Get all using unpaginated
        uint256[] memory all = pdpServiceWithPayments.clientDataSets(client);

        // Get all using paginated in chunks of 3
        uint256[] memory reconstructed = new uint256[](7);
        uint256 idx = 0;
        for (uint256 offset = 0; offset < 7; offset += 3) {
            uint256[] memory chunk = pdpServiceWithPayments.clientDataSets(client, offset, 3);
            for (uint256 i = 0; i < chunk.length; i++) {
                reconstructed[idx++] = chunk[i];
            }
        }

        assertEq(all.length, reconstructed.length, "Lengths should match");
        for (uint256 i = 0; i < all.length; i++) {
            assertEq(all[i], reconstructed[i], "IDs should match at each position");
        }
    }

    // --- getClientDataSets (paginated, enriched) ---

    function testGetClientDataSetsPaginated_Empty() public view {
        DataSetInfoView[] memory infos = pdpServiceWithPayments.getClientDataSets(client, 0, 10);
        assertEq(infos.length, 0, "Empty client should return empty array");
    }

    function testGetClientDataSetsPaginated_FullPage() public {
        _createNDataSets(5);

        DataSetInfoView[] memory page = pdpServiceWithPayments.getClientDataSets(client, 0, 3);
        assertEq(page.length, 3, "Should return 3 enriched data sets");
        assertEq(page[0].payer, client, "First data set payer should match");
        assertEq(page[1].payer, client, "Second data set payer should match");
        assertEq(page[2].payer, client, "Third data set payer should match");
        // Verify provider alternation
        assertEq(page[0].payee, sp1, "First data set payee should be sp1");
        assertEq(page[1].payee, sp2, "Second data set payee should be sp2");
        assertEq(page[2].payee, sp1, "Third data set payee should be sp1");
    }

    function testGetClientDataSetsPaginated_SecondPage() public {
        _createNDataSets(5);

        DataSetInfoView[] memory page = pdpServiceWithPayments.getClientDataSets(client, 3, 3);
        assertEq(page.length, 2, "Should return remaining 2 enriched data sets");
        assertEq(page[0].payee, sp2, "Fourth data set payee should be sp2");
        assertEq(page[1].payee, sp1, "Fifth data set payee should be sp1");
    }

    function testGetClientDataSetsPaginated_OffsetBeyondLength() public {
        _createNDataSets(3);

        DataSetInfoView[] memory page = pdpServiceWithPayments.getClientDataSets(client, 10, 5);
        assertEq(page.length, 0, "Offset beyond length should return empty array");
    }

    function testGetClientDataSetsPaginated_LimitZeroReturnsAll() public {
        _createNDataSets(4);

        DataSetInfoView[] memory all = pdpServiceWithPayments.getClientDataSets(client, 0, 0);
        assertEq(all.length, 4, "limit=0 should return all enriched data sets");
    }

    function testGetClientDataSetsPaginated_ConsistencyWithUnpaginated() public {
        _createNDataSets(6);

        // Get all using unpaginated
        DataSetInfoView[] memory all = pdpServiceWithPayments.getClientDataSets(client);

        // Get all using paginated in chunks of 2
        DataSetInfoView[] memory page1 = pdpServiceWithPayments.getClientDataSets(client, 0, 2);
        DataSetInfoView[] memory page2 = pdpServiceWithPayments.getClientDataSets(client, 2, 2);
        DataSetInfoView[] memory page3 = pdpServiceWithPayments.getClientDataSets(client, 4, 2);

        assertEq(page1.length + page2.length + page3.length, all.length, "Total across pages should match");

        // Verify each page matches the corresponding slice of the full result
        assertEq(page1[0].dataSetId, all[0].dataSetId, "Page 1 item 0 should match");
        assertEq(page1[1].dataSetId, all[1].dataSetId, "Page 1 item 1 should match");
        assertEq(page2[0].dataSetId, all[2].dataSetId, "Page 2 item 0 should match");
        assertEq(page2[1].dataSetId, all[3].dataSetId, "Page 2 item 1 should match");
        assertEq(page3[0].dataSetId, all[4].dataSetId, "Page 3 item 0 should match");
        assertEq(page3[1].dataSetId, all[5].dataSetId, "Page 3 item 1 should match");

        // Verify rail IDs match too (confirms full struct fidelity)
        for (uint256 i = 0; i < 2; i++) {
            assertEq(page1[i].pdpRailId, all[i].pdpRailId, "Rail IDs should match in page 1");
        }
        for (uint256 i = 0; i < 2; i++) {
            assertEq(page2[i].pdpRailId, all[i + 2].pdpRailId, "Rail IDs should match in page 2");
        }
    }

    function testGetClientDataSetsPaginated_IncludesTerminatedDataSets() public {
        uint256[] memory ids = _createNDataSets(3);

        // Terminate the middle dataset
        vm.prank(client);
        pdpServiceWithPayments.terminateService(ids[1]);

        // Paginated result should still include the terminated dataset
        DataSetInfoView[] memory page = pdpServiceWithPayments.getClientDataSets(client, 0, 3);
        assertEq(page.length, 3, "Terminated datasets should still appear in paginated results");
        assertTrue(page[1].pdpEndEpoch > 0, "Middle dataset should show as terminated");
    }

    function testGetClientDataSetsPaginated_ExcludesDeletedDataSets() public {
        uint256[] memory ids = _createNDataSets(4);

        // Terminate and delete dataset at index 1
        vm.prank(client);
        pdpServiceWithPayments.terminateService(ids[1]);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(ids[1]);
        vm.roll(info.pdpEndEpoch + 1);

        FilecoinPayV1.RailView memory rail = payments.getRail(info.pdpRailId);
        payments.settleRail(info.pdpRailId, rail.endEpoch);

        vm.prank(sp2);
        mockPDPVerifier.deleteDataSet(pdpServiceWithPayments, ids[1], bytes(""));

        // After deletion, length should be 3 and pagination should reflect that
        assertEq(pdpServiceWithPayments.getClientDataSetsLength(client), 3, "Length should be 3 after deletion");

        DataSetInfoView[] memory all = pdpServiceWithPayments.getClientDataSets(client, 0, 0);
        assertEq(all.length, 3, "Should return 3 data sets after deletion");

        // Verify the deleted dataset is not present
        for (uint256 i = 0; i < all.length; i++) {
            assertTrue(all[i].dataSetId != ids[1], "Deleted dataset should not appear");
        }
    }
}
