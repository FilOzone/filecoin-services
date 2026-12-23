// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.37;

import {Vm} from "forge-std/Test.sol";
import {stdError} from "forge-std/StdError.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {FilecoinPayV2} from "@filecoin-pay-v2/FilecoinPayV2.sol";
import {IExtsload} from "@filecoin-pay-v2/interfaces/IExtsload.sol";
import {OperatorLibrary} from "@filecoin-pay-v2/lib/Operator.sol";
import {CREATE_RAIL, DEPOSIT, MODIFY_RAILS} from "@filecoin-pay-v2/lib/Permissions.sol";
import {FLAG_CALLBACK, RailId, RailIdLibrary, Stream, StreamState} from "@filecoin-pay-v2/lib/RailId.sol";
import {newScript} from "@filecoin-pay-v2/lib/Script.sol";
import {Errors} from "../../src/Errors.sol";
import {ServiceProviderRegistryStorage} from "../../src/ServiceProviderRegistryStorage.sol";
import {DataSetInfoView} from "../../src/lib/FWSSViewTypes.sol";
import {FWSSFilecoinPayV2} from "../../src/lib/FWSSFilecoinPayV2.sol";
import {DATA_SET_METADATA_SLOT} from "../../src/lib/FilecoinWarmStorageServiceLayout.sol";
import {CDNServiceTerminated} from "../../src/lib/LibRails.sol";
import {CDNPaymentRailsToppedUpV2} from "../../src/lib/LibRailsV2.sol";
import {LibRailsV2} from "../../src/lib/LibRailsV2.sol";
import {
    CREATE_DATA_SET_FEE,
    DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
    DEFAULT_CDN_LOCKUP_AMOUNT,
    LIFECYCLE_RESERVE_TARGET,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TERMINATE_FEE
} from "../../src/lib/PriceListUSDFC.sol";
import {PAY_VERSION_FILECOIN_PAY_V2, StorageTerms} from "../../src/lib/StorageTerms.sol";
import {FWSSDataSetModule} from "../../src/modules/FWSSDataSetModule.sol";
import {FWSSFilBeamModule} from "../../src/modules/FWSSFilBeamModule.sol";
import {FWSSStorageTermsModule} from "../../src/modules/FWSSStorageTermsModule.sol";
import {afterPayV2Fee, payV2Fee} from "../helpers/FilecoinPayV2Fee.sol";
import {FilecoinWarmStorageServiceFixture} from "../helpers/FilecoinWarmStorageServiceFixture.sol";
import {PDPOffering} from "../PDPOffering.sol";
import {CreationSixDecimalToken} from "../StorageTermsCreation.t.sol";

contract RailVersionHarness is FWSSFilecoinPayV2 {
    constructor(address filecoinPayV2Address) FWSSFilecoinPayV2(filecoinPayV2Address) {}

    function isV1Rail(uint256 railId) external pure returns (bool) {
        return _isV1Rail(railId);
    }
}

contract FWSSDataSetModuleFilecoinPayV2Test is FilecoinWarmStorageServiceFixture {
    using PDPOffering for PDPOffering.Schema;
    using RailIdLibrary for Stream;

    // creation locks the termination fee on the PDP rail and pays the creation fee through it
    uint256 private constant MIN_FUNDS = TERMINATE_FEE + CREATE_DATA_SET_FEE;
    uint256 private constant MIN_FUNDS_CDN = MIN_FUNDS + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + DEFAULT_CDN_LOCKUP_AMOUNT;

    address private payer;
    bytes32 private v2Terms;

    function setUp() public override {
        super.setUp();
        payer = makeAddr("v2Payer");
        vm.deal(payer, 100 ether);
        v2Terms = _registerV2Terms(address(mockUSDFC), 18, uint96(STORAGE_PRICE_PER_TIB_PER_MONTH));
    }

    function _registerV2Terms(address token, uint8 tokenDecimals, uint96 price) private returns (bytes32) {
        return FWSSStorageTermsModule(address(pdpServiceWithPayments))
            .registerStorageTerms(
                StorageTerms({
                token: token,
                tokenDecimals: tokenDecimals,
                salt: bytes32(0),
                pricePerTiBPerMonth: price,
                payVersion: PAY_VERSION_FILECOIN_PAY_V2
            })
            );
    }

    function _metadata(bool cdn) private pure returns (string[] memory keys, string[] memory values) {
        keys = new string[](cdn ? 1 : 0);
        values = new string[](cdn ? 1 : 0);
        if (cdn) {
            keys[0] = "withCDN";
            values[0] = "true";
        }
    }

    /// @dev Selects the FilecoinPayV2 USDFC terms registered in setUp.
    function _payload(uint256 clientDataSetId, bool cdn) private view returns (bytes memory) {
        return _termsPayload(clientDataSetId, v2Terms, cdn);
    }

    function _termsPayload(uint256 clientDataSetId, bytes32 storageTermsId, bool cdn)
        private
        view
        returns (bytes memory)
    {
        (string[] memory keys, string[] memory values) = _metadata(cdn);
        return abi.encode(payer, clientDataSetId, keys, values, FAKE_SIGNATURE, storageTermsId);
    }

    /// @dev The five-field payload, which selects legacy record zero.
    function _legacyPayload(uint256 clientDataSetId, bool cdn) private view returns (bytes memory) {
        (string[] memory keys, string[] memory values) = _metadata(cdn);
        return abi.encode(payer, clientDataSetId, keys, values, FAKE_SIGNATURE);
    }

    function _create(address provider, bytes memory payload) private returns (uint256) {
        makeSignaturePass(payer);
        vm.prank(provider);
        return mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), payload);
    }

    function _railId(address recipient, address token, uint64 nonce) private view returns (uint256) {
        return RailId.unwrap(
            RailIdLibrary.deriveRail(address(pdpServiceWithPayments), payer, recipient, uint256(uint160(token)), nonce)
                .getRailId()
        );
    }

    function _rail(uint256 railId) private view returns (StreamState memory) {
        return RailIdLibrary.getRail(IExtsload(address(filecoinPayV2)), RailId.wrap(railId));
    }

    function _usdfcBalance() private view returns (uint256) {
        return filecoinPayV2.balanceOf(payer, uint256(uint160(address(mockUSDFC))));
    }

    function _payeeBalance(address payee, address token) private view returns (uint256) {
        return filecoinPayV2.balanceOf(payee, uint256(uint160(token)));
    }

    /// @dev The railIds of Pay's RailCreated events, in order, after checking their payer and operator.
    function _railsCreated(Vm.Log[] memory logs) private view returns (uint256[] memory railIds) {
        railIds = new uint256[](logs.length);
        uint256 count;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(filecoinPayV2) || logs[i].topics[0] != FilecoinPayV2.RailCreated.selector) {
                continue;
            }
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(payer))), "rail payer");
            assertEq(logs[i].topics[3], bytes32(uint256(uint160(address(pdpServiceWithPayments)))), "rail operator");
            (, RailId railId,) = abi.decode(logs[i].data, (uint256, RailId, uint64));
            railIds[count++] = RailId.unwrap(railId);
        }
        assembly ("memory-safe") {
            mstore(railIds, count)
        }
    }

    function testCreatesPdpRailOnFilecoinPayV2WithoutCDN() public {
        _fundV2Payer(payer, 10e18);
        uint256 dataSetId = mockPDPVerifier.nextDataSetId();
        uint256 pdpRailId = _railId(serviceProvider, address(mockUSDFC), FLAG_CALLBACK | uint64(dataSetId));
        (string[] memory keys, string[] memory values) = _metadata(false);

        // FWSS asks for MODIFY_RAILS only, never a wider scope
        vm.expectCall(
            address(filecoinPayV2),
            abi.encodePacked(bytes4(keccak256("executeScript(uint256,bytes)")), abi.encode(MODIFY_RAILS))
        );
        vm.expectEmit(address(pdpServiceWithPayments));
        emit FWSSDataSetModule.DataSetCreated(
            dataSetId, 1, pdpRailId, 0, 0, payer, serviceProvider, serviceProvider, keys, values
        );
        vm.expectEmit(address(pdpServiceWithPayments));
        emit FWSSDataSetModule.DataSetStorageTermsSelected(dataSetId, v2Terms);
        vm.recordLogs();
        assertEq(_create(serviceProvider, _payload(7, false)), dataSetId);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256[] memory created = _railsCreated(logs);
        assertEq(created.length, 1, "one rail");
        assertEq(created[0], pdpRailId, "derived PDP rail id");
        for (uint256 i = 0; i < logs.length; i++) {
            assertNotEq(logs[i].topics[0], CDNPaymentRailsToppedUpV2.selector, "no CDN top-up");
        }

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pdpRailId, pdpRailId);
        assertEq(info.cacheMissRailId, 0);
        assertEq(info.cdnRailId, 0);
        assertEq(info.payer, payer);
        assertEq(info.payee, serviceProvider);
        assertEq(info.lifecycleReserveBalance, TERMINATE_FEE);
        assertEq(info.pendingOneTimePayments, 0, "creation fee already paid");
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), dataSetId);
        assertEq(pdpServiceWithPayments.clientNonces(payer, 7), dataSetId);

        StreamState memory rail = _rail(pdpRailId);
        assertTrue(RailIdLibrary.exists(rail), "PDP rail exists");
        assertEq(rail.available, TERMINATE_FEE, "termination fee locked");
        assertEq(rail.incomingRate, 0);
        assertEq(_usdfcBalance(), 10e18 - MIN_FUNDS);
        assertEq(
            _payeeBalance(serviceProvider, address(mockUSDFC)), afterPayV2Fee(CREATE_DATA_SET_FEE), "creation fee paid"
        );
        // the auction is the first contract FilecoinPayV2 creates
        address auction = vm.computeCreateAddress(address(filecoinPayV2), 1);
        assertEq(
            _payeeBalance(auction, address(mockUSDFC)), payV2Fee(CREATE_DATA_SET_FEE), "creation fee cut at the auction"
        );
    }

    function testCreatesThreeRailsOnFilecoinPayV2WithCDN() public {
        _fundV2Payer(payer, 10e18);
        uint256 dataSetId = mockPDPVerifier.nextDataSetId();
        address usdfc = address(mockUSDFC);
        uint256 pdpRailId = _railId(serviceProvider, usdfc, FLAG_CALLBACK | uint64(dataSetId));
        uint256 cacheMissRailId = _railId(serviceProvider, usdfc, uint64(dataSetId));
        uint256 cdnRailId = _railId(filBeamBeneficiary, usdfc, uint64(dataSetId));
        (string[] memory keys, string[] memory values) = _metadata(true);

        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, DEFAULT_CDN_LOCKUP_AMOUNT, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
        vm.expectEmit(address(pdpServiceWithPayments));
        emit FWSSDataSetModule.DataSetCreated(
            dataSetId, 1, pdpRailId, cacheMissRailId, cdnRailId, payer, serviceProvider, serviceProvider, keys, values
        );
        vm.expectEmit(address(pdpServiceWithPayments));
        emit FWSSDataSetModule.DataSetStorageTermsSelected(dataSetId, v2Terms);
        vm.recordLogs();
        _create(serviceProvider, _payload(0, true));

        uint256[] memory created = _railsCreated(vm.getRecordedLogs());
        assertEq(created.length, 3, "three rails");
        assertEq(created[0], pdpRailId, "derived PDP rail id");
        assertEq(created[1], cacheMissRailId, "derived cache-miss rail id");
        assertEq(created[2], cdnRailId, "derived CDN rail id");

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pdpRailId, pdpRailId);
        assertEq(info.cacheMissRailId, cacheMissRailId);
        assertEq(info.cdnRailId, cdnRailId);

        assertEq(_rail(pdpRailId).available, TERMINATE_FEE);
        assertEq(_rail(cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
        assertEq(_rail(cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);
        assertEq(_usdfcBalance(), 10e18 - MIN_FUNDS - DEFAULT_CACHE_MISS_LOCKUP_AMOUNT - DEFAULT_CDN_LOCKUP_AMOUNT);
    }

    function _fundV1Payer(uint256 amount) private {
        require(mockUSDFC.transfer(payer, amount));
        vm.startPrank(payer);
        mockUSDFC.approve(address(payments), amount);
        payments.deposit(mockUSDFC, payer, amount);
        payments.setOperatorApproval(mockUSDFC, address(pdpServiceWithPayments), true, 1000e18, 1000e18, 365 days);
        vm.stopPrank();
    }

    function testLegacyTermsStayOnFilecoinPayV1() public {
        _fundV2Payer(payer, 10e18);
        _fundV1Payer(10e18);

        uint256 dataSetId = _create(serviceProvider, _legacyPayload(0, true));

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertLt(info.pdpRailId, 1 << 64, "v1 PDP rail");
        assertLt(info.cacheMissRailId, 1 << 64, "v1 cache-miss rail");
        assertLt(info.cdnRailId, 1 << 64, "v1 CDN rail");
        assertEq(payments.getRail(info.pdpRailId).lockupFixed, LIFECYCLE_RESERVE_TARGET);
        assertEq(_usdfcBalance(), 10e18, "FilecoinPayV2 untouched");
    }

    function testV2TermsIgnoreFilecoinPayV1Funds() public {
        _fundV1Payer(10e18);
        vm.prank(payer);
        filecoinPayV2.authorize(address(pdpServiceWithPayments), CREATE_RAIL);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        _create(serviceProvider, _payload(0, false));
    }

    function testCreatesWithExactMinimumFunds() public {
        _fundV2Payer(payer, MIN_FUNDS);
        uint256 dataSetId = _create(serviceProvider, _payload(0, false));
        assertEq(_usdfcBalance(), 0);

        _fundV2Payer(payer, MIN_FUNDS_CDN - _usdfcBalance());
        uint256 cdnDataSetId = _create(serviceProvider, _payload(1, true));
        assertNotEq(pdpServiceWithPayments.getDataSet(cdnDataSetId).cdnRailId, 0);
        assertNotEq(dataSetId, cdnDataSetId);
    }

    function testRevertsBelowMinimumFunds() public {
        _fundV2Payer(payer, MIN_FUNDS - 1);
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        _create(serviceProvider, _payload(0, false));

        _fundV2Payer(payer, MIN_FUNDS_CDN - MIN_FUNDS);
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        _create(serviceProvider, _payload(0, true));
    }

    function testRevertsWithoutCreateRailGrant() public {
        _fundV2Payer(payer, 10e18);
        vm.prank(payer);
        filecoinPayV2.authorize(address(pdpServiceWithPayments), DEPOSIT);

        vm.expectRevert(
            abi.encodeWithSelector(FilecoinPayV2.Unauthorized.selector, payer, address(pdpServiceWithPayments))
        );
        _create(serviceProvider, _payload(0, false));
    }

    function testRejectsCdnWhenPayeeIsFilBeamBeneficiary() public {
        address provider = makeAddr("beneficiaryProvider");
        vm.deal(provider, 10 ether);
        PDPOffering.Schema memory offering = PDPOffering.Schema({
            serviceURL: "https://beneficiary.example",
            minPieceSizeInBytes: 1024,
            maxPieceSizeInBytes: 1024 * 1024,
            ipniPiece: true,
            ipniIpfs: false,
            storagePricePerTibPerDay: 1 ether,
            minProvingPeriodInEpochs: 2880,
            location: "US-Central",
            paymentTokenAddress: IERC20(address(0))
        });
        (string[] memory capabilityKeys, bytes[] memory capabilityValues) = offering.toCapabilities();
        vm.prank(provider);
        serviceProviderRegistry.registerProvider{value: 5 ether}(
            filBeamBeneficiary,
            "Beneficiary",
            "Payee is the FilBeam beneficiary",
            ServiceProviderRegistryStorage.ProductType.PDP,
            capabilityKeys,
            capabilityValues
        );

        _fundV2Payer(payer, 10e18);

        // the cache-miss and CDN rails share a nonce, so only their recipients tell them apart
        vm.expectRevert(FilecoinPayV2.Exists.selector);
        _create(provider, _payload(0, true));
    }

    function testRollsBackCreationWhenLastLockFails() public {
        _fundV2Payer(payer, MIN_FUNDS_CDN - 1);
        uint256 dataSetId = mockPDPVerifier.nextDataSetId();
        uint256 pdpRailId = _railId(serviceProvider, address(mockUSDFC), FLAG_CALLBACK | uint64(dataSetId));

        // The PDP and cache-miss locks fit, the CDN lock finds the balance short
        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        _create(serviceProvider, _payload(3, true));

        assertEq(pdpServiceWithPayments.clientNonces(payer, 3), 0);
        assertEq(pdpServiceWithPayments.clientDataSets(payer).length, 0);
        assertEq(pdpServiceWithPayments.railToDataSet(pdpRailId), 0);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, 0);
        assertFalse(RailIdLibrary.exists(_rail(pdpRailId)), "PDP rail rolled back");
        assertEq(_usdfcBalance(), MIN_FUNDS_CDN - 1);

        _fundV2Payer(payer, MIN_FUNDS_CDN - _usdfcBalance());
        assertEq(_create(serviceProvider, _payload(3, true)), dataSetId);
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, pdpRailId);
    }

    function testCreatesOnNativeFilTerms() public {
        bytes32 termsId = _registerV2Terms(address(0), 18, uint96(STORAGE_PRICE_PER_TIB_PER_MONTH));
        vm.startPrank(payer);
        filecoinPayV2.deposit{value: 1 ether}();
        filecoinPayV2.authorize(address(pdpServiceWithPayments), CREATE_RAIL);
        vm.stopPrank();

        uint256 dataSetId = _create(serviceProvider, _termsPayload(0, termsId, false));

        uint256 pdpRailId = _railId(serviceProvider, address(0), FLAG_CALLBACK | uint64(dataSetId));
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId, pdpRailId);
        assertEq(_rail(pdpRailId).available, TERMINATE_FEE);
        assertEq(filecoinPayV2.balanceOf(payer, 0), 1 ether - MIN_FUNDS);
        assertEq(_payeeBalance(serviceProvider, address(0)), afterPayV2Fee(CREATE_DATA_SET_FEE));
        assertEq(_usdfcBalance(), 0);
    }

    function testCreatesOnSixDecimalTermsWithScaledLock() public {
        CreationSixDecimalToken token = new CreationSixDecimalToken();
        bytes32 termsId = _registerV2Terms(address(token), 6, 2_500_000);
        require(token.transfer(payer, 620_000));
        vm.startPrank(payer);
        token.approve(address(filecoinPayV2), 620_000);
        filecoinPayV2.deposit(address(token), 620_000);
        filecoinPayV2.authorize(address(pdpServiceWithPayments), CREATE_RAIL);
        vm.stopPrank();

        uint256 dataSetId = _create(serviceProvider, _termsPayload(0, termsId, false));

        uint256 pdpRailId = _railId(serviceProvider, address(token), FLAG_CALLBACK | uint64(dataSetId));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pdpRailId, pdpRailId);
        // 0.006 termination fee locked and 0.025 creation fee paid, in six decimals
        assertEq(info.lifecycleReserveBalance, 6_000);
        assertEq(_rail(pdpRailId).available, 6_000);
        assertEq(filecoinPayV2.balanceOf(payer, uint256(uint160(address(token)))), 620_000 - 31_000);
        // the six decimal token is not USDFC, so its payouts pay the 1/25 fee
        assertEq(_payeeBalance(serviceProvider, address(token)), afterPayV2Fee(25_000, false));
    }

    function testRevertsWhenDataSetIdReachesCallbackFlag() public {
        _fundV2Payer(payer, 10e18);
        FWSSDataSetModule fwss = FWSSDataSetModule(address(pdpServiceWithPayments));
        makeSignaturePass(payer);

        vm.prank(address(mockPDPVerifier));
        vm.expectRevert(abi.encodeWithSelector(LibRailsV2.DataSetIdTooLarge.selector, uint256(FLAG_CALLBACK)));
        fwss.dataSetCreated(FLAG_CALLBACK, serviceProvider, _payload(0, true));

        uint256 largestId = FLAG_CALLBACK - 1;
        vm.prank(address(mockPDPVerifier));
        fwss.dataSetCreated(largestId, serviceProvider, _payload(0, true));
        assertEq(
            pdpServiceWithPayments.getDataSet(largestId).cdnRailId,
            _railId(filBeamBeneficiary, address(mockUSDFC), uint64(largestId))
        );
    }

    function testIsV1RailSplitsCountersFromHashes() public {
        RailVersionHarness harness = new RailVersionHarness(address(filecoinPayV2));
        assertTrue(harness.isV1Rail(1));
        assertTrue(harness.isV1Rail(type(uint64).max));
        assertFalse(harness.isV1Rail(uint256(type(uint64).max) + 1));

        _fundV2Payer(payer, 10e18);
        uint256 dataSetId = _create(serviceProvider, _payload(0, false));
        assertFalse(harness.isV1Rail(pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId));
    }

    function testTopUpRevertsOnFilecoinPayV2() public {
        _fundV2Payer(payer, 10e18);
        uint256 dataSetId = _create(serviceProvider, _payload(0, false));

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(Errors.UnsupportedPayVersion.selector, PAY_VERSION_FILECOIN_PAY_V2));
        pdpServiceWithPayments.topUpLifecycleReserve(dataSetId, 1e18);
    }

    function _createCdnDataSet() private returns (uint256 dataSetId, DataSetInfoView memory info) {
        _fundV2Payer(payer, 10e18);
        dataSetId = _create(serviceProvider, _payload(0, true));
        info = pdpServiceWithPayments.getDataSet(dataSetId);
    }

    function _usdfcBalanceOf(address owner) private view returns (uint256) {
        return filecoinPayV2.balanceOf(owner, uint256(uint160(address(mockUSDFC))));
    }

    function _settleFilBeam(uint256 dataSetId, uint256 cdnAmount, uint256 cacheMissAmount) private {
        vm.prank(filBeamController);
        FWSSFilBeamModule(address(pdpServiceWithPayments))
            .settleFilBeamPaymentRails(dataSetId, cdnAmount, cacheMissAmount);
    }

    function testSettleFilBeamDisbursesBothRailsOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        uint256 cdnAmount = 50000;
        uint256 cacheMissAmount = 25000;
        uint256 payerBalanceBefore = _usdfcBalance();
        uint256 beneficiaryBalanceBefore = _usdfcBalanceOf(filBeamBeneficiary);
        uint256 payeeBalanceBefore = _usdfcBalanceOf(serviceProvider);

        vm.expectCall(
            address(filecoinPayV2),
            abi.encodePacked(bytes4(keccak256("executeScript(uint256,bytes)")), abi.encode(MODIFY_RAILS))
        );
        _settleFilBeam(dataSetId, cdnAmount, cacheMissAmount);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT - cdnAmount);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT - cacheMissAmount);
        assertEq(_usdfcBalanceOf(filBeamBeneficiary), beneficiaryBalanceBefore + afterPayV2Fee(cdnAmount));
        assertEq(_usdfcBalanceOf(serviceProvider), payeeBalanceBefore + afterPayV2Fee(cacheMissAmount));
        assertEq(_usdfcBalance(), payerBalanceBefore, "paid from the rails' locks, not the payer's balance");
    }

    function testSettleFilBeamDisbursesOnlyCdnRailOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        uint256 cdnAmount = 75000;

        _settleFilBeam(dataSetId, cdnAmount, 0);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT - cdnAmount);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
    }

    function testSettleFilBeamDisbursesOnlyCacheMissRailOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        uint256 cacheMissAmount = 30000;

        _settleFilBeam(dataSetId, 0, cacheMissAmount);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT - cacheMissAmount);
    }

    function testSettleFilBeamSkipsFilecoinPayV2ForZeroAmounts() public {
        (uint256 dataSetId,) = _createCdnDataSet();

        vm.expectCall(address(filecoinPayV2), abi.encodePacked(bytes4(keccak256("executeScript(uint256,bytes)"))), 0);
        _settleFilBeam(dataSetId, 0, 0);
    }

    function testSettleFilBeamRevertsAboveFilecoinPayV2Lock() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();

        // TODO: expect FilecoinPayV2's named error once DISBURSE defines one instead of underflowing
        vm.expectRevert(stdError.arithmeticError);
        _settleFilBeam(dataSetId, DEFAULT_CDN_LOCKUP_AMOUNT + 1, 0);

        _settleFilBeam(dataSetId, DEFAULT_CDN_LOCKUP_AMOUNT, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
        assertEq(_rail(info.cdnRailId).available, 0);
        assertEq(_rail(info.cacheMissRailId).available, 0);
    }

    function testTopUpCDNLocksBothRailsOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        uint256 cdnAmount = 100000;
        uint256 cacheMissAmount = 50000;
        uint256 payerBalanceBefore = _usdfcBalance();

        // one script locks both rails
        vm.expectCall(
            address(filecoinPayV2),
            abi.encodePacked(bytes4(keccak256("executeScript(uint256,bytes)")), abi.encode(MODIFY_RAILS)),
            1
        );
        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, cdnAmount, cacheMissAmount);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, cdnAmount, cacheMissAmount);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT + cdnAmount);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + cacheMissAmount);
        assertEq(_usdfcBalance(), payerBalanceBefore - cdnAmount - cacheMissAmount, "locked from the payer's balance");
    }

    function testTopUpCDNLocksOnlyNonZeroRailOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();

        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, 1000, 0);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 1000, 0);
        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT + 1000);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);

        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, 0, 500);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 0, 500);
        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT + 1000);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + 500);
    }

    function testTopUpCDNLocksOnSettledFilecoinPayV2Rails() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        _settleFilBeam(dataSetId, 60000, 20000);

        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, 10000, 5000);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 10000, 5000);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT - 60000 + 10000);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT - 20000 + 5000);
    }

    function testTopUpCDNRevertsOnZeroAmountsOnFilecoinPayV2() public {
        (uint256 dataSetId,) = _createCdnDataSet();

        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidTopUpAmount.selector, dataSetId));
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 0, 0);
    }

    function testTopUpCDNRevertsOnAmountsAboveUint128OnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        uint256 oversizedAmount = (uint256(1) << 128) + 1000;
        uint256 payerBalanceBefore = _usdfcBalance();

        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidTopUpAmount.selector, dataSetId));
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, oversizedAmount, 1000);

        vm.expectRevert(abi.encodeWithSelector(Errors.InvalidTopUpAmount.selector, dataSetId));
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 1000, oversizedAmount);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
        assertEq(_usdfcBalance(), payerBalanceBefore);
    }

    function testTopUpCDNRevertsOnShortFilecoinPayV2Balance() public {
        _fundV2Payer(payer, MIN_FUNDS_CDN);
        uint256 dataSetId = _create(serviceProvider, _payload(0, true));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);

        vm.expectRevert(FilecoinPayV2.InsufficientBalance.selector);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 1, 0);

        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
    }

    function _payerTerminatesRail(uint256 dataSetId, address recipient) private {
        vm.prank(payer);
        OperatorLibrary.terminateRailBy(
            filecoinPayV2, address(pdpServiceWithPayments), recipient, uint64(dataSetId), address(mockUSDFC)
        );
    }

    function _terminateRailCall(uint256 dataSetId, address recipient) private view returns (bytes memory) {
        bytes memory script = newScript().setToken(address(mockUSDFC)).setRail(payer, recipient, uint64(dataSetId))
            .terminateRail().build();
        return abi.encodeWithSignature("executeScript(uint256,bytes)", MODIFY_RAILS, script);
    }

    function _terminateBothRailsCall(uint256 dataSetId) private view returns (bytes memory) {
        bytes memory script = newScript().setToken(address(mockUSDFC))
            .setRail(payer, serviceProvider, uint64(dataSetId)).terminateRail()
            .setRail(payer, filBeamBeneficiary, uint64(dataSetId)).terminateRail().build();
        return abi.encodeWithSignature("executeScript(uint256,bytes)", MODIFY_RAILS, script);
    }

    function testTopUpCDNRevertsOnTerminatedFilecoinPayV2Rail() public {
        (uint256 dataSetId,) = _createCdnDataSet();

        _payerTerminatesRail(dataSetId, filBeamBeneficiary);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 1000, 0);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 1000, 1000);

        uint256 otherDataSetId = _create(serviceProvider, _payload(1, true));
        uint256 otherCdnRailId = pdpServiceWithPayments.getDataSet(otherDataSetId).cdnRailId;
        _payerTerminatesRail(otherDataSetId, serviceProvider);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(otherDataSetId, 0, 1000);

        // the cache-miss lock fails after the CDN lock, which rolls back with it
        uint256 payerBalanceBefore = _usdfcBalance();
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(otherDataSetId, 1000, 1000);
        assertEq(_rail(otherCdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);
        assertEq(_usdfcBalance(), payerBalanceBefore);
    }

    function testTopUpCDNLocksLiveRailBesideTerminatedFilecoinPayV2Rail() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();

        _payerTerminatesRail(dataSetId, filBeamBeneficiary);
        uint256 payerBalanceBefore = _usdfcBalance();

        // FilecoinPayV2 checks only the rails the script locks on
        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNPaymentRailsToppedUpV2(dataSetId, 0, 1000);
        vm.prank(payer);
        pdpServiceWithPayments.topUpCDNPaymentRails(dataSetId, 0, 1000);

        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + 1000);
        assertEq(_usdfcBalance(), payerBalanceBefore - 1000);
    }

    /// @dev The getter reads the value only while the key is listed, so the value is read from its slot.
    function _withCDNValue(uint256 dataSetId) private view returns (bytes32) {
        bytes32 dataSetSlot = keccak256(abi.encode(dataSetId, DATA_SET_METADATA_SLOT));
        return vm.load(address(pdpServiceWithPayments), keccak256(abi.encodePacked("withCDN", dataSetSlot)));
    }

    function _assertCDNMetadataRemoved(uint256 dataSetId) private view {
        (bool exists,) = pdpServiceWithPayments.getDataSetMetadata(dataSetId, "withCDN");
        assertFalse(exists, "withCDN key removed");
        assertEq(_withCDNValue(dataSetId), bytes32(0), "withCDN value removed");
    }

    function testTerminateCDNServiceTerminatesBothRailsOnFilecoinPayV2() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        assertNotEq(_withCDNValue(dataSetId), bytes32(0), "withCDN value stored");
        vm.roll(block.number + 10);
        uint256 payerBalanceBefore = _usdfcBalance();
        uint256 beneficiaryBalanceBefore = _usdfcBalanceOf(filBeamBeneficiary);
        uint256 payeeBalanceBefore = _usdfcBalanceOf(serviceProvider);

        vm.expectCall(address(filecoinPayV2), _terminateBothRailsCall(dataSetId), 1);
        vm.expectCall(address(payments), abi.encodePacked(payments.terminateRail.selector), 0);
        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNServiceTerminated(filBeamController, dataSetId, info.cacheMissRailId, info.cdnRailId);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        assertEq(filecoinPayV2.extsload(bytes32(info.cacheMissRailId)), bytes32(0), "cache-miss rail deleted");
        assertEq(filecoinPayV2.extsload(bytes32(info.cdnRailId)), bytes32(0), "CDN rail deleted");
        assertEq(_rail(info.pdpRailId).available, TERMINATE_FEE, "PDP rail untouched");
        assertEq(
            _usdfcBalance(),
            payerBalanceBefore + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT + DEFAULT_CDN_LOCKUP_AMOUNT,
            "locks return to the payer"
        );
        assertEq(_usdfcBalanceOf(filBeamBeneficiary), beneficiaryBalanceBefore);
        assertEq(_usdfcBalanceOf(serviceProvider), payeeBalanceBefore);
        _assertCDNMetadataRemoved(dataSetId);

        DataSetInfoView memory infoAfter = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(infoAfter.cacheMissRailId, info.cacheMissRailId, "rail ids stay recorded");
        assertEq(infoAfter.cdnRailId, info.cdnRailId, "rail ids stay recorded");

        vm.expectRevert(abi.encodeWithSelector(Errors.FilBeamServiceNotConfigured.selector, dataSetId));
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);
    }

    function testTerminateCDNServiceSkipsCacheMissRailThePayerTerminated() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();

        _payerTerminatesRail(dataSetId, serviceProvider);
        uint256 payerBalanceBefore = _usdfcBalance();
        uint256 beneficiaryBalanceBefore = _usdfcBalanceOf(filBeamBeneficiary);
        uint256 payeeBalanceBefore = _usdfcBalanceOf(serviceProvider);

        vm.expectCall(address(filecoinPayV2), _terminateRailCall(dataSetId, filBeamBeneficiary), 1);
        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNServiceTerminated(filBeamController, dataSetId, info.cacheMissRailId, info.cdnRailId);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        assertEq(filecoinPayV2.extsload(bytes32(info.cdnRailId)), bytes32(0), "CDN rail deleted");
        assertEq(_usdfcBalance(), payerBalanceBefore + DEFAULT_CDN_LOCKUP_AMOUNT, "CDN lock returns to the payer");
        assertEq(_usdfcBalanceOf(filBeamBeneficiary), beneficiaryBalanceBefore);
        assertEq(_usdfcBalanceOf(serviceProvider), payeeBalanceBefore);
        _assertCDNMetadataRemoved(dataSetId);
    }

    function testTerminateCDNServiceSkipsCdnRailThePayerTerminated() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();

        _payerTerminatesRail(dataSetId, filBeamBeneficiary);
        uint256 payerBalanceBefore = _usdfcBalance();
        uint256 beneficiaryBalanceBefore = _usdfcBalanceOf(filBeamBeneficiary);
        uint256 payeeBalanceBefore = _usdfcBalanceOf(serviceProvider);

        vm.expectCall(address(filecoinPayV2), _terminateRailCall(dataSetId, serviceProvider), 1);
        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNServiceTerminated(filBeamController, dataSetId, info.cacheMissRailId, info.cdnRailId);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        assertEq(filecoinPayV2.extsload(bytes32(info.cacheMissRailId)), bytes32(0), "cache-miss rail deleted");
        assertEq(
            _usdfcBalance(),
            payerBalanceBefore + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT,
            "cache-miss lock returns to the payer"
        );
        assertEq(_usdfcBalanceOf(filBeamBeneficiary), beneficiaryBalanceBefore);
        assertEq(_usdfcBalanceOf(serviceProvider), payeeBalanceBefore);
        _assertCDNMetadataRemoved(dataSetId);
    }

    function testTerminateCDNServiceSucceedsWhenPayerTerminatedBothRails() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        _payerTerminatesRail(dataSetId, serviceProvider);
        _payerTerminatesRail(dataSetId, filBeamBeneficiary);

        vm.expectEmit(address(pdpServiceWithPayments));
        emit CDNServiceTerminated(filBeamController, dataSetId, info.cacheMissRailId, info.cdnRailId);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        _assertCDNMetadataRemoved(dataSetId);
    }

    function testTerminateCDNServiceKeepsMetadataAndRailsForRetryWhenCloseReverts() public {
        (uint256 dataSetId, DataSetInfoView memory info) = _createCdnDataSet();
        bytes32 withCDN = _withCDNValue(dataSetId);
        vm.mockCallRevert(
            address(filecoinPayV2),
            _terminateBothRailsCall(dataSetId),
            abi.encodeWithSelector(FilecoinPayV2.Behind.selector)
        );

        vm.expectRevert(FilecoinPayV2.Behind.selector);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        assertEq(_withCDNValue(dataSetId), withCDN);
        assertEq(_rail(info.cacheMissRailId).available, DEFAULT_CACHE_MISS_LOCKUP_AMOUNT);
        assertEq(_rail(info.cdnRailId).available, DEFAULT_CDN_LOCKUP_AMOUNT);

        vm.clearMockedCalls();
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);
        _assertCDNMetadataRemoved(dataSetId);
        assertEq(filecoinPayV2.extsload(bytes32(info.cacheMissRailId)), bytes32(0));
        assertEq(filecoinPayV2.extsload(bytes32(info.cdnRailId)), bytes32(0));
    }

    function testTerminateCDNServiceRevertsWithoutCDNOnFilecoinPayV2() public {
        _fundV2Payer(payer, 10e18);
        uint256 dataSetId = _create(serviceProvider, _payload(0, false));

        vm.expectRevert(abi.encodeWithSelector(Errors.FilBeamServiceNotConfigured.selector, dataSetId));
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);
    }

    function testTerminateCDNServiceRevertsForNonControllerOnFilecoinPayV2() public {
        (uint256 dataSetId,) = _createCdnDataSet();

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(Errors.OnlyFilBeamControllerAllowed.selector, filBeamController, payer));
        pdpServiceWithPayments.terminateCDNService(dataSetId);
    }

    function testSettleFilBeamRevertsAfterTerminateCDNServiceOnFilecoinPayV2() public {
        (uint256 dataSetId,) = _createCdnDataSet();
        uint256 cdnAmount = 50000;
        uint256 cacheMissAmount = 25000;
        uint256 payerBalanceBefore = _usdfcBalance();
        uint256 beneficiaryBalanceBefore = _usdfcBalanceOf(filBeamBeneficiary);
        uint256 payeeBalanceBefore = _usdfcBalanceOf(serviceProvider);

        _settleFilBeam(dataSetId, cdnAmount, cacheMissAmount);
        vm.prank(filBeamController);
        pdpServiceWithPayments.terminateCDNService(dataSetId);

        assertEq(_usdfcBalanceOf(filBeamBeneficiary), beneficiaryBalanceBefore + afterPayV2Fee(cdnAmount));
        assertEq(_usdfcBalanceOf(serviceProvider), payeeBalanceBefore + afterPayV2Fee(cacheMissAmount));
        assertEq(
            _usdfcBalance(),
            payerBalanceBefore + DEFAULT_CDN_LOCKUP_AMOUNT - cdnAmount + DEFAULT_CACHE_MISS_LOCKUP_AMOUNT
                - cacheMissAmount,
            "what FilBeam did not settle returns to the payer"
        );

        // Unlike FilecoinPayV1, termination leaves no settle window: the rails are gone
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        _settleFilBeam(dataSetId, cdnAmount, 0);
        vm.expectRevert(FilecoinPayV2.RailNotCreated.selector);
        _settleFilBeam(dataSetId, 0, cacheMissAmount);

        vm.expectCall(address(filecoinPayV2), abi.encodePacked(bytes4(keccak256("executeScript(uint256,bytes)"))), 0);
        _settleFilBeam(dataSetId, 0, 0);
    }
}
