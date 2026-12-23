// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {MockFVMTest} from "@fvm-solidity/mocks/MockFVMTest.sol";
import {MyERC1967Proxy} from "@pdp/ERC1967Proxy.sol";
import {MerkleVerify} from "@pdp/Proofs.sol";
import {IPDPTypes} from "@pdp/interfaces/IPDPTypes.sol";
import {IServiceProviderWorkerRegistry} from "@pdp/interfaces/IServiceProviderWorkerRegistry.sol";
import {OperatorLibrary} from "@filecoin-pay-v2/lib/Operator.sol";
import {CREATE_RAIL} from "@filecoin-pay-v2/lib/Permissions.sol";
import {LibRailsV2} from "../src/lib/LibRailsV2.sol";
import {StorageTerms, PAY_VERSION_FILECOIN_PAY_V2} from "../src/lib/StorageTerms.sol";
import {PDPVerifier} from "@pdp/PDPVerifier.sol";
import {Cids} from "@pdp/Cids.sol";
import {SessionKeyRegistry} from "@session-key-registry/SessionKeyRegistry.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IFilecoinWarmStorageService} from "../src/interfaces/IFilecoinWarmStorageService.sol";
import {PDP_INACTIVITY_WINDOW, CHALLENGES_PER_PROOF} from "../src/lib/FWSSConstants.sol";
import {DataSetInfoView} from "../src/lib/FWSSViewTypes.sol";
import {FWSSDeployer} from "../script/lib/FWSSDeployer.sol";
import {
    PROVEN_PERIODS_SLOT,
    PROVING_ACTIVATION_EPOCH_SLOT,
    PROVING_DEADLINES_SLOT,
    PROVEN_THIS_PERIOD_SLOT
} from "../src/lib/FilecoinWarmStorageServiceLayout.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IWFIL} from "@filecoin-pay-v2/interfaces/IWFIL.sol";
import {Errors as PaymentsErrors} from "@fws-payments/Errors.sol";
import {
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    DEFAULT_LOCKUP_PERIOD,
    EPOCHS_PER_DAY,
    LIFECYCLE_RESERVE_TARGET
} from "../src/lib/PriceListUSDFC.sol";
import {Errors} from "../src/Errors.sol";
import {MockERC20} from "./mocks/SharedMocks.sol";
import {CDNServiceTerminated, DataSetAbandoned} from "../src/lib/LibRails.sol";
import {PDPOffering} from "./PDPOffering.sol";
import {ServiceProviderRegistry} from "../src/ServiceProviderRegistry.sol";
import {ServiceProviderRegistryStorage} from "../src/ServiceProviderRegistryStorage.sol";
import {_combinedMonthlyStorageRate} from "./helpers/StoragePricingHelpers.sol";

contract AbandonmentTest is MockFVMTest, FWSSDeployer {
    using PDPOffering for PDPOffering.Schema;

    PDPVerifier pdpVerifier;
    IFilecoinWarmStorageService fwss;
    FilecoinPayV1 payments;
    FilecoinPayV2 filecoinPayV2;
    MockERC20 usdfc;
    ServiceProviderRegistry serviceProviderRegistry;
    SessionKeyRegistry sessionKeyRegistry;

    address sp = address(0xb1);
    address client = address(0xb2);
    address keeper = address(0xb3);
    address filBeamBeneficiary = address(0xb4);
    address filBeamController = address(0xb5);

    uint256 constant CLEANUP_DEPOSIT = 0.1 ether;

    bytes constant FAKE_SIG = abi.encodePacked(
        bytes32(0xc0ffee7890abcdef1234567890abcdef1234567890abcdef1234567890abcdef),
        bytes32(0x9999997890abcdef1234567890abcdef1234567890abcdef1234567890abcdef),
        uint8(27)
    );

    function setUp() public override {
        super.setUp();

        vm.deal(sp, 10 ether);
        vm.deal(client, 10 ether);
        vm.deal(keeper, 10 ether);

        usdfc = new MockERC20();
        payments = new FilecoinPayV1();
        filecoinPayV2 = new FilecoinPayV2(IWFIL(address(0)), address(usdfc));
        sessionKeyRegistry = new SessionKeyRegistry();

        // Deploy ServiceProviderRegistry before PDPVerifier; the verifier pins it in the constructor.
        ServiceProviderRegistry registryImpl = new ServiceProviderRegistry(1);
        MyERC1967Proxy regProxy =
            new MyERC1967Proxy(address(registryImpl), abi.encodeCall(ServiceProviderRegistry.initialize, ()));
        serviceProviderRegistry = ServiceProviderRegistry(address(regProxy));

        PDPVerifier pdpVerifierImpl =
            new PDPVerifier(1, 0, IServiceProviderWorkerRegistry(address(serviceProviderRegistry)));
        MyERC1967Proxy pdpProxy =
            new MyERC1967Proxy(address(pdpVerifierImpl), abi.encodeCall(PDPVerifier.initialize, ()));
        pdpVerifier = PDPVerifier(address(pdpProxy));

        // Register SP
        PDPOffering.Schema memory offering = PDPOffering.Schema({
            serviceURL: "https://sp.example.com",
            minPieceSizeInBytes: 1024,
            maxPieceSizeInBytes: 1024 * 1024,
            ipniPiece: true,
            ipniIpfs: false,
            storagePricePerTibPerDay: 1 ether,
            minProvingPeriodInEpochs: 2880,
            location: "US-West",
            paymentTokenAddress: IERC20(address(0))
        });
        (string[] memory capKeys, bytes[] memory capValues) = offering.toCapabilities();
        vm.prank(sp);
        serviceProviderRegistry.registerProvider{value: 5 ether}(
            sp, "SP", "Storage Provider", ServiceProviderRegistryStorage.ProductType.PDP, capKeys, capValues
        );

        // Deploy FWSS pointing to the real PDPVerifier
        fwss = _deployFWSS(
            FWSSDeployment({
                payments: address(payments),
                filecoinPayV2: address(filecoinPayV2),
                pdpVerifier: address(pdpVerifier),
                usdfc: address(usdfc),
                filBeamBeneficiary: filBeamBeneficiary,
                serviceProviderRegistry: address(serviceProviderRegistry),
                sessionKeyRegistry: address(sessionKeyRegistry),
                maxProvingPeriod: 2880,
                challengeWindowSize: 60,
                filBeamController: filBeamController
            })
        );

        fwss.addApprovedProvider(1); // SP registered as provider ID 1

        require(usdfc.transfer(client, 1000e18));
    }

    // Assert that all storage-backed fields of a deleted dataset are zero and metadata is empty.
    function _assertDataSetCleared(uint256 dataSetId) internal view {
        bytes32 activationSlot = keccak256(abi.encode(dataSetId, uint256(PROVING_ACTIVATION_EPOCH_SLOT)));
        assertEq(uint256(vm.load(address(fwss), activationSlot)), 0, "provingActivationEpoch");

        bytes32 deadlineSlot = keccak256(abi.encode(dataSetId, uint256(PROVING_DEADLINES_SLOT)));
        assertEq(uint256(vm.load(address(fwss), deadlineSlot)), 0, "provingDeadlines");

        bytes32 provenThisPeriodSlot = keccak256(abi.encode(dataSetId, uint256(PROVEN_THIS_PERIOD_SLOT)));
        assertEq(uint256(vm.load(address(fwss), provenThisPeriodSlot)), 0, "provenThisPeriod");

        bytes32 provenPeriodsInner = keccak256(abi.encode(dataSetId, uint256(PROVEN_PERIODS_SLOT)));
        bytes32 provenPeriodsBitmap0 = keccak256(abi.encode(uint256(0), provenPeriodsInner));
        assertEq(uint256(vm.load(address(fwss), provenPeriodsBitmap0)), 0, "provenPeriods[0]");

        DataSetInfoView memory info = fwss.getDataSet(dataSetId);
        assertEq(info.pdpRailId, 0, "pdpRailId");
        assertEq(info.cacheMissRailId, 0, "cacheMissRailId");
        assertEq(info.cdnRailId, 0, "cdnRailId");
        assertEq(info.payer, address(0), "payer");
        assertEq(info.payee, address(0), "payee");
        assertEq(info.serviceProvider, address(0), "serviceProvider");
        assertEq(info.commissionBps, 0, "commissionBps");
        assertEq(info.pdpEndEpoch, 0, "pdpEndEpoch");
        assertEq(info.providerId, 0, "providerId");
        assertEq(info.clientDataSetId, 0, "clientDataSetId");
        assertEq(info.pendingOneTimePayments, 0, "pendingOneTimePayments");
        assertEq(info.lifecycleReserveBalance, 0, "lifecycleReserveBalance");

        (string[] memory keys,) = fwss.getAllDataSetMetadata(dataSetId);
        assertEq(keys.length, 0, "metadata keys");
    }

    // Mock ecrecover to return the expected signer, bypassing real EIP-712 verification.
    function _makeSignaturePass(address signer) internal {
        vm.mockCall(address(0x01), bytes(hex""), abi.encode(signer));
    }

    // Create a dataset via the real PDPVerifier and return its ID.
    // Pass withCDN=true to include the "withCDN" metadata key, enabling CDN rails.
    function _createDataSet(bool withCDN) internal returns (uint256 dataSetId) {
        vm.startPrank(client);
        payments.setOperatorApproval(usdfc, address(fwss), true, 1000e18, 1000e18, 365 days);
        usdfc.approve(address(payments), 100e18);
        payments.deposit(usdfc, client, 100e18);
        vm.stopPrank();

        string[] memory keys;
        string[] memory values;
        if (withCDN) {
            keys = new string[](1);
            keys[0] = "withCDN";
            values = new string[](1);
            values[0] = "true";
        } else {
            keys = new string[](0);
            values = new string[](0);
        }
        bytes memory extraData = abi.encode(client, uint256(0), keys, values, FAKE_SIG);

        _makeSignaturePass(client);
        vm.prank(sp);
        dataSetId = pdpVerifier.createDataSet{value: CLEANUP_DEPOSIT}(address(fwss), extraData);
    }

    function _preparePayV2Proof() private returns (uint256 id) {
        bytes32 terms = fwss.registerStorageTerms(
            StorageTerms({
                token: address(usdfc),
                tokenDecimals: 18,
                salt: bytes32(0),
                pricePerTiBPerMonth: uint96(STORAGE_PRICE_PER_TIB_PER_MONTH),
                payVersion: PAY_VERSION_FILECOIN_PAY_V2
            })
        );
        vm.startPrank(client);
        usdfc.approve(address(filecoinPayV2), 100e18);
        filecoinPayV2.deposit(address(usdfc), 100e18);
        filecoinPayV2.authorize(address(fwss), CREATE_RAIL);
        vm.stopPrank();

        _makeSignaturePass(client);
        bytes memory extraData = abi.encode(client, uint256(0), new string[](0), new string[](0), FAKE_SIG, terms);
        vm.startPrank(sp);
        id = pdpVerifier.createDataSet{value: CLEANUP_DEPOSIT}(address(fwss), extraData);
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 5, MerkleVerify.zeroRoot(5));
        string[][] memory metadata = new string[][](1);
        pdpVerifier.addPieces(id, address(0), pieces, abi.encode(uint256(1), metadata, metadata, FAKE_SIG));
        uint256 challenge = vm.getBlockNumber() + 2880 - 5;
        pdpVerifier.nextProvingPeriod(id, challenge, "");
        vm.stopPrank();

        vm.roll(challenge);
        vm.fee(1);
        RANDOMNESS_PRECOMPILE.mockBeaconRandomness(challenge, challenge);
    }

    function _prepareDirectExit() private returns (uint256 id) {
        id = _preparePayV2Proof();
        vm.prank(client);
        OperatorLibrary.terminateRailBy(filecoinPayV2, address(fwss), sp, LibRailsV2.pdpRailNonce(id), address(usdfc));
    }

    function _zeroPieceProofs() private pure returns (IPDPTypes.Proof[] memory proofs) {
        // Every leaf of the piece is zero, so all challenge positions share the same sibling path.
        bytes32[] memory siblings = new bytes32[](5);
        for (uint256 i; i < siblings.length; ++i) {
            siblings[i] = MerkleVerify.zeroRoot(i);
        }
        proofs = new IPDPTypes.Proof[](CHALLENGES_PER_PROOF);
        for (uint256 i; i < proofs.length; ++i) {
            proofs[i] = IPDPTypes.Proof({leaf: bytes32(0), proof: siblings});
        }
    }

    function _sweep(uint256 id) private {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(keeper);
        fwss.sweepTerminatedRails(ids);
    }

    function testSweepBeforeProofRejectsProofWithoutUpdatingActivity() public {
        uint256 id = _prepareDirectExit();
        uint256 activity = pdpVerifier.getDataSetLastProvenEpoch(id);
        _sweep(id);

        // The FVM burn mock uses vm.deal, which survives a reverted proof.
        uint256 beforeProof = vm.snapshotState();
        vm.expectRevert(abi.encodeWithSelector(Errors.DataSetPaymentAlreadyTerminated.selector, id));
        vm.prank(sp);
        pdpVerifier.provePossession{value: 1 ether}(id, _zeroPieceProofs());
        assertEq(pdpVerifier.getDataSetLastProvenEpoch(id), activity);
        assertFalse(fwss.provenPeriods(id, 0));

        assertTrue(vm.revertToState(beforeProof));
        _checkDeletionWindow(id, activity);
    }

    function testProofBeforeSweepUpdatesActivityWithoutRecordingProof() public {
        uint256 id = _prepareDirectExit();
        vm.prank(sp);
        pdpVerifier.provePossession{value: 1 ether}(id, _zeroPieceProofs());
        _sweep(id);

        assertEq(pdpVerifier.getDataSetLastProvenEpoch(id), vm.getBlockNumber());
        assertFalse(fwss.provenThisPeriod(id));
        assertFalse(fwss.provenPeriods(id, 0));
        assertEq(fwss.getDataSet(id).pdpEndEpoch, vm.getBlockNumber());
        _checkDeletionWindow(id, vm.getBlockNumber());
    }

    function testRotatedWorkerRunsAPayV2DataSetToDeletion() public {
        uint256 id = _preparePayV2Proof();
        address newWorker = makeAddr("newWorker");
        vm.deal(newWorker, 10 ether);
        vm.prank(sp);
        serviceProviderRegistry.changeServiceProvider(1, newWorker);

        uint256 beforeProof = vm.snapshotState();
        vm.expectRevert("Only the storage provider can prove possession");
        vm.prank(sp);
        pdpVerifier.provePossession{value: 1 ether}(id, _zeroPieceProofs());
        assertTrue(vm.revertToState(beforeProof));

        vm.startPrank(newWorker);
        pdpVerifier.provePossession{value: 1 ether}(id, _zeroPieceProofs());
        assertTrue(fwss.provenThisPeriod(id), "the new worker proves");
        _makeSignaturePass(client);
        pdpVerifier.schedulePieceDeletions(id, new uint256[](1), abi.encode(FAKE_SIG));

        fwss.terminateService(id, "");
        uint256 end = fwss.getDataSet(id).pdpEndEpoch;
        assertEq(end, vm.getBlockNumber() + DEFAULT_LOCKUP_PERIOD, "the new worker gives notice");
        vm.stopPrank();

        vm.roll(end);
        vm.prank(keeper);
        fwss.terminateService(id, "");
        assertGt(filecoinPayV2.balanceOf(sp, uint256(uint160(address(usdfc)))), 0, "the recorded payee is paid");

        vm.startPrank(newWorker);
        pdpVerifier.deleteDataSet(id, "");
        assertTrue(pdpVerifier.cleanupPieces(id, 1));
        vm.stopPrank();
        _assertDataSetCleared(id);
    }

    function _checkDeletionWindow(uint256 id, uint256 activity) private {
        vm.prank(sp);
        pdpVerifier.proposeDataSetStorageProvider(id, keeper);
        vm.prank(keeper);
        vm.expectRevert(Errors.StorageProviderChangesNotSupported.selector);
        pdpVerifier.claimDataSetStorageProvider(id, "");

        vm.roll(activity + PDP_INACTIVITY_WINDOW);
        vm.startPrank(keeper);
        vm.expectRevert(PDPVerifier.OnlyStorageProvider.selector);
        pdpVerifier.deleteDataSet(id, "");
        vm.roll(activity + PDP_INACTIVITY_WINDOW + 1);
        pdpVerifier.deleteDataSet(id, "");
        assertTrue(pdpVerifier.cleanupPieces(id, 1));
        vm.stopPrank();
        _assertDataSetCleared(id);
    }

    // A permissionless caller cannot trigger abandonment before INACTIVITY_WINDOW has elapsed.
    function testAbandonmentBlockedBeforeWindowByPDPVerifier() public {
        uint256 dataSetId = _createDataSet(false);

        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW / 2);

        vm.prank(keeper);
        vm.expectRevert(PDPVerifier.OnlyStorageProvider.selector);
        pdpVerifier.deleteDataSet(dataSetId, "");
    }

    // The SP can delete its own dataset at any time, but if proving was activated FWSS rejects
    // the abandonment path when INACTIVITY_WINDOW has not yet elapsed.
    // The SP's correct alternative is terminateService, which is always available.
    function testAbandonmentBlockedBeforeWindowByFWSS() public {
        uint256 dataSetId = _createDataSet(false);
        uint256 creationBlock = vm.getBlockNumber();

        // Simulate proving activation by writing directly to FWSS storage.
        bytes32 slot = keccak256(abi.encode(dataSetId, uint256(PROVING_ACTIVATION_EPOCH_SLOT)));
        vm.store(address(fwss), slot, bytes32(creationBlock));

        // PDPVerifier allows the SP to delete at any time, but FWSS should reject it because
        // the inactivity window has not yet passed.
        vm.prank(sp);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.DataSetNotAbandoned.selector, dataSetId, creationBlock + PDP_INACTIVITY_WINDOW, block.number
            )
        );
        pdpVerifier.deleteDataSet(dataSetId, "");

        // terminateService is always available as the proper termination path.
        vm.prank(sp);
        fwss.terminateService(dataSetId, "");
        assertGt(fwss.getDataSet(dataSetId).pdpEndEpoch, 0, "pdpEndEpoch should be set after terminateService");
    }

    // After INACTIVITY_WINDOW blocks without activity, any caller can trigger abandonment.
    // FWSS should clear all dataset state and finalize the payment rail.
    function testAbandonmentClears() public {
        uint256 dataSetId = _createDataSet(false);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);
        assertGt(before.pdpRailId, 0, "dataset should exist before abandonment");
        assertEq(before.payer, client, "payer should be set before abandonment");

        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW + 1);

        vm.expectEmit(true, false, false, false, address(fwss));
        emit DataSetAbandoned(dataSetId, before.pdpRailId, 0, 0);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");
    }

    // Same as testAbandonmentClears but with CDN rails enabled, exercising the CDN teardown branch.
    function testAbandonmentClearsCDN() public {
        uint256 dataSetId = _createDataSet(true);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);
        assertGt(before.pdpRailId, 0, "pdpRailId should be set");
        assertGt(before.cacheMissRailId, 0, "cacheMissRailId should be set");
        assertGt(before.cdnRailId, 0, "cdnRailId should be set");
        assertEq(before.payer, client, "payer should be set");

        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW + 1);

        vm.expectEmit(true, true, false, true, address(fwss));
        emit CDNServiceTerminated(address(pdpVerifier), dataSetId, before.cacheMissRailId, before.cdnRailId);

        vm.expectEmit(true, false, false, true, address(fwss));
        emit DataSetAbandoned(dataSetId, before.pdpRailId, before.cacheMissRailId, before.cdnRailId);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");
    }

    // CDN rails carry no validator callback, so the payer can terminate them directly via
    // FilecoinPay before abandonment fires. Abandonment should still succeed.
    function testAbandonmentClearsCDNPreTerminated() public {
        uint256 dataSetId = _createDataSet(true);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);

        // Payer terminates the CDN rails directly on FilecoinPay, bypassing FWSS.
        vm.prank(client);
        payments.terminateRail(before.cdnRailId);
        vm.prank(client);
        payments.terminateRail(before.cacheMissRailId);

        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW + 1);

        vm.expectEmit(true, true, false, false, address(fwss));
        emit CDNServiceTerminated(address(pdpVerifier), dataSetId, before.cacheMissRailId, before.cdnRailId);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");
    }

    function _addSinglePiece(uint256 dataSetId) internal {
        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 4, keccak256("abandonment-piece"));

        string[][] memory metadataKeys = new string[][](1);
        string[][] memory metadataValues = new string[][](1);
        metadataKeys[0] = new string[](0);
        metadataValues[0] = new string[](0);
        bytes memory addPayload = abi.encode(uint256(1), metadataKeys, metadataValues, FAKE_SIG);

        _makeSignaturePass(client);
        vm.prank(sp);
        pdpVerifier.addPieces(dataSetId, address(0), pieces, addPayload);
    }

    // Activated, all periods faulted, final period open. Without the activation-epoch wipe
    // between settles, the finalize settle reverts NoProgressInSettlement against the open
    // final period.
    function testAbandonmentClearsActivatedFaultedDataSet() public {
        uint256 dataSetId = _createDataSet(false);
        _addSinglePiece(dataSetId);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);

        uint256 challengeEpoch = block.number + 2880 - 5;
        vm.prank(sp);
        pdpVerifier.nextProvingPeriod(dataSetId, challengeEpoch, "");

        uint256 lastActivity = pdpVerifier.getDataSetLastProvenEpoch(dataSetId);
        vm.roll(lastActivity + pdpVerifier.INACTIVITY_WINDOW() + 2880 * 3 + 1);

        vm.expectEmit(true, false, false, false, address(fwss));
        emit DataSetAbandoned(dataSetId, before.pdpRailId, 0, 0);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");

        vm.expectRevert();
        payments.getRail(before.pdpRailId);
    }

    // Mark periods [0..periodCount) proven via direct write to the FWSS bitmap. periodCount <= 256.
    function _markPeriodsProven(uint256 dataSetId, uint256 periodCount) internal {
        require(periodCount <= 256, "single-word helper");
        bytes32 outerSlot = keccak256(abi.encode(dataSetId, uint256(PROVEN_PERIODS_SLOT)));
        bytes32 innerSlot = keccak256(abi.encode(uint256(0), outerSlot));
        uint256 mask = periodCount == 256 ? type(uint256).max : (uint256(1) << periodCount) - 1;
        vm.store(address(fwss), innerSlot, bytes32(mask));
    }

    function _payeeFunds() internal view returns (uint256) {
        (, uint256 funds,,) = payments.getAccountInfoIfSettled(usdfc, sp);
        return funds;
    }

    // Activated, proven, then SP walks away. First settle pays proven epochs; finalize settle
    // still needs the activation wipe to advance past the open final period.
    function testAbandonmentClearsActivatedProvenThenFaultedDataSet() public {
        uint256 dataSetId = _createDataSet(false);
        _addSinglePiece(dataSetId);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);
        uint256 payeeFundsBefore = _payeeFunds();

        uint256 challengeEpoch = block.number + 2880 - 5;
        vm.prank(sp);
        pdpVerifier.nextProvingPeriod(dataSetId, challengeEpoch, "");

        _markPeriodsProven(dataSetId, 3);

        uint256 lastActivity = pdpVerifier.getDataSetLastProvenEpoch(dataSetId);
        vm.roll(lastActivity + pdpVerifier.INACTIVITY_WINDOW() + 2880 * 3 + 1);

        vm.expectEmit(true, false, false, false, address(fwss));
        emit DataSetAbandoned(dataSetId, before.pdpRailId, 0, 0);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");
        assertGt(_payeeFunds(), payeeFundsBefore, "payee should have received payment for proven periods");

        vm.expectRevert();
        payments.getRail(before.pdpRailId);
    }

    // CDN rails + activated proving + all periods faulted. Exercises CDN teardown and the
    // activation-epoch wipe in the same abandonRails call.
    function testAbandonmentClearsCDNActivatedFaultedDataSet() public {
        uint256 dataSetId = _createDataSet(true);
        _addSinglePiece(dataSetId);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);
        assertGt(before.pdpRailId, 0, "pdpRailId should be set");
        assertGt(before.cacheMissRailId, 0, "cacheMissRailId should be set");
        assertGt(before.cdnRailId, 0, "cdnRailId should be set");

        uint256 challengeEpoch = block.number + EPOCHS_PER_DAY - 5;
        vm.prank(sp);
        pdpVerifier.nextProvingPeriod(dataSetId, challengeEpoch, "");

        uint256 lastActivity = pdpVerifier.getDataSetLastProvenEpoch(dataSetId);
        vm.roll(lastActivity + pdpVerifier.INACTIVITY_WINDOW() + EPOCHS_PER_DAY * 3 + 1);

        vm.expectEmit(true, true, false, true, address(fwss));
        emit CDNServiceTerminated(address(pdpVerifier), dataSetId, before.cacheMissRailId, before.cdnRailId);

        vm.expectEmit(true, false, false, false, address(fwss));
        emit DataSetAbandoned(dataSetId, before.pdpRailId, before.cacheMissRailId, before.cdnRailId);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");

        vm.expectRevert();
        payments.getRail(before.pdpRailId);
        vm.expectRevert();
        payments.getRail(before.cacheMissRailId);
        vm.expectRevert();
        payments.getRail(before.cdnRailId);
    }

    // Helper: create a dataset for a given payer with a tight deposit.
    // The payer's funds equal lockupCurrent with zero headroom, so the account
    // becomes underfunded and settleAccountLockup can no longer advance lockupLastSettledAt.
    function _createUnderfundedDataSet(address payer, uint256 nonce) internal returns (uint256 dataSetId) {
        uint256 leafCount = 1 << 4;
        uint256 tightDeposit = LIFECYCLE_RESERVE_TARGET
            + _combinedMonthlyStorageRate(Cids.leafCountToRawSize(leafCount)) * DEFAULT_LOCKUP_PERIOD;

        require(usdfc.transfer(payer, tightDeposit));

        vm.startPrank(payer);
        payments.setOperatorApproval(usdfc, address(fwss), true, 1000e18, 1000e18, 365 days);
        usdfc.approve(address(payments), tightDeposit);
        payments.deposit(usdfc, payer, tightDeposit);
        vm.stopPrank();

        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        bytes memory extraData = abi.encode(payer, uint256(0), keys, values, FAKE_SIG);
        _makeSignaturePass(payer);
        vm.prank(sp);
        dataSetId = pdpVerifier.createDataSet{value: CLEANUP_DEPOSIT}(address(fwss), extraData);

        Cids.Cid[] memory pieces = new Cids.Cid[](1);
        pieces[0] = Cids.CommPv2FromDigest(0, 4, keccak256(abi.encodePacked("tight-piece", nonce)));
        string[][] memory metadataKeys = new string[][](1);
        string[][] memory metadataValues = new string[][](1);
        metadataKeys[0] = new string[](0);
        metadataValues[0] = new string[](0);
        _makeSignaturePass(payer);
        vm.prank(sp);
        pdpVerifier.addPieces(
            dataSetId, address(0), pieces, abi.encode(uint256(1), metadataKeys, metadataValues, FAKE_SIG)
        );

        // One elapsed block is enough to make the account underfunded.
        vm.roll(vm.getBlockNumber() + 1);
    }

    // Helper: top up a payer by epochs * rail.paymentRate, roll forward epochs blocks, then settle.
    // Advances lockupLastSettledAt by ~epochs without leaving the account overfunded.
    function _topUpAndSettle(address payer, uint256 railId, uint256 epochs) internal {
        uint256 topUp = payments.getRail(railId).paymentRate * epochs;
        require(usdfc.transfer(payer, topUp));
        vm.startPrank(payer);
        usdfc.approve(address(payments), topUp);
        payments.deposit(usdfc, payer, topUp);
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + epochs);
        payments.settleRail(railId, block.number);
    }

    // An underfunded payer's dataset must be abandonable
    function testAbandonment_underfundedPayer() public {
        address payer = address(0xdead1);
        uint256 dataSetId = _createUnderfundedDataSet(payer, 1);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);

        // allow abandonment
        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        vm.expectRevert();
        payments.getRail(before.pdpRailId);

        // The rail fully settled and finalized above, so the client recovers all its funds.
        (, uint256 funds, uint256 available,) = payments.getAccountInfoIfSettled(usdfc, payer);
        assertEq(available, funds, "client should recover all previously-locked funds");
    }

    // Inactive rail with some epochs settled
    function testAbandonment_underfundedPayer_lockupFixedReleased() public {
        address payer = address(0xdead3);
        uint256 dataSetId = _createUnderfundedDataSet(payer, 3);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);
        uint256 pdpRailId = before.pdpRailId;

        _topUpAndSettle(payer, pdpRailId, 1);

        vm.roll(vm.getBlockNumber() + (PDP_INACTIVITY_WINDOW - 1));

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        FilecoinPayV1.RailView memory rail = payments.getRail(pdpRailId);
        assertEq(rail.lockupFixed, 0, "lifecycle reserve should be zero after abandonment");

        // This tail was previously stranded: validatePayment reverted once dataSetId was gone,
        // so settleRail could never reach endEpoch. Confirm it now settles and funds return.
        assertGt(rail.endEpoch, rail.settledUpTo, "test should exercise a real unsettled tail");
        vm.roll(rail.endEpoch + 1);
        payments.settleRail(pdpRailId, rail.endEpoch);

        vm.expectRevert();
        payments.getRail(pdpRailId);

        (, uint256 funds, uint256 available,) = payments.getAccountInfoIfSettled(usdfc, payer);
        assertEq(available, funds, "client should recover all previously-locked funds");
    }

    // An underfunded payer cannot consent to immediate termination: immediateTermination implies
    // the payer is solvent enough to release the lifecycle reserve and pay the terminate fee in
    // one step, so the rail's lockup-period change reverts instead of falling back.
    function testTerminateService_underfundedPayer() public {
        uint256 dataSetId = _createUnderfundedDataSet(address(0xdead2), 2);

        _makeSignaturePass(address(0xdead2));
        vm.prank(sp);
        vm.expectRevert(
            abi.encodeWithSelector(
                PaymentsErrors.LockupPeriodChangeNotAllowedDueToInsufficientFunds.selector,
                usdfc,
                address(0xdead2),
                DEFAULT_LOCKUP_PERIOD,
                0
            )
        );
        fwss.terminateService(dataSetId, abi.encode(FAKE_SIG));
    }

    // CDN rails are finalized before abandonment fires (modifyRailLockup and settleRail both fail).
    // Payer terminates and settles the CDN rails externally, then abandonment still succeeds.
    function testAbandonmentClearsCDNPreFinalized() public {
        uint256 dataSetId = _createDataSet(true);

        DataSetInfoView memory before = fwss.getDataSet(dataSetId);

        // Payer terminates the CDN rails directly on FilecoinPay, bypassing FWSS.
        vm.prank(client);
        payments.terminateRail(before.cdnRailId);
        vm.prank(client);
        payments.terminateRail(before.cacheMissRailId);

        // Roll past the inactivity window, which also puts us past endEpoch for the CDN rails
        // (endEpoch = lockupLastSettledAt + DEFAULT_LOCKUP_PERIOD = ~28800, window = 86400).
        vm.roll(vm.getBlockNumber() + PDP_INACTIVITY_WINDOW + 1);

        // Settle both CDN rails to their endEpoch, finalizing them (rail struct is zeroed out).
        payments.settleRail(before.cdnRailId, block.number);
        payments.settleRail(before.cacheMissRailId, block.number);

        // Confirm finalization: getRail reverts for a zeroed-out rail.
        vm.expectRevert();
        payments.getRail(before.cdnRailId);

        vm.expectEmit(true, true, false, false, address(fwss));
        emit CDNServiceTerminated(address(pdpVerifier), dataSetId, before.cacheMissRailId, before.cdnRailId);

        vm.prank(keeper);
        pdpVerifier.deleteDataSet(dataSetId, "");

        _assertDataSetCleared(dataSetId);
        assertEq(fwss.clientDataSets(client).length, 0, "client dataset list should be empty");
    }
}
