// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test, Vm} from "forge-std/Test.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Cids} from "@pdp/Cids.sol";
import {MyERC1967Proxy} from "@pdp/ERC1967Proxy.sol";
import {SessionKeyRegistry} from "@session-key-registry/SessionKeyRegistry.sol";

import {IFilecoinWarmStorageService} from "../src/interfaces/IFilecoinWarmStorageService.sol";
import {DataSetInfoView} from "../src/lib/FWSSViewTypes.sol";
import {IFilecoinServiceMetadata} from "../src/IFilecoinServiceMetadata.sol";
import {IDataSetAuthorizer} from "../src/interfaces/IDataSetAuthorizer.sol";
import {LibSignatureVerification} from "../src/lib/LibSignatureVerification.sol";
import {FilecoinWarmStorageServiceStateLibrary} from "../src/lib/FilecoinWarmStorageServiceStateLibrary.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IWFIL} from "@filecoin-pay-v2/interfaces/IWFIL.sol";
import {MockERC20, MockPDPVerifier} from "./mocks/SharedMocks.sol";
import {Errors} from "../src/Errors.sol";

import {PDPOffering} from "./PDPOffering.sol";
import {ServiceProviderRegistry} from "../src/ServiceProviderRegistry.sol";
import {FilecoinWarmStorageServiceFixture} from "./helpers/FilecoinWarmStorageServiceFixture.sol";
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
                        filecoinPayV2: address(filecoinPayV2),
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

    // Per-byte rate calculation: leafCount is in Fr32-expanded leaves and must be reduced by
    // the 127/128 expansion ratio before pricing. See FilOzone/filecoin-services#451.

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

    // Data Set Payment Termination Tests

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

    // =========================================================================
    // Nonce Tests
    // =========================================================================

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
    FilecoinPayV2 public filecoinPayV2;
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
        filecoinPayV2 = new FilecoinPayV2(IWFIL(address(0)), address(mockUSDFC));

        warmStorageService = _deployFWSS(
            FWSSDeployment({
                payments: address(payments),
                filecoinPayV2: address(filecoinPayV2),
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

    function testNextPDPChallengeWindowStartRevertsWithoutProvingPeriod() public {
        // This should revert since no data set exists with proving period initialized
        vm.expectRevert(abi.encodeWithSelector(Errors.ProvingPeriodNotInitialized.selector, 999));
        warmStorageService.nextPDPChallengeWindowStart(999);

        // Note: We can't fully test nextPDPChallengeWindowStart without creating a data set
        // and initializing its proving period, which requires the full PDP system setup.
        // The function is tested indirectly through the PDP system integration tests.
    }
}

contract ValidatePaymentTest is FilecoinWarmStorageServiceFixture {
    // ===== Settlement with Passed Deadlines Tests =====
    // ===== Dataset Deletion with Settlement Check Tests =====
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
