// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {MockFVMTest} from "@fvm-solidity/mocks/MockFVMTest.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PDPOffering} from "./PDPOffering.sol";
import {ServiceProviderRegistry} from "../src/ServiceProviderRegistry.sol";
import {ServiceProviderRegistryStorage} from "../src/ServiceProviderRegistryStorage.sol";

/// @notice Regression tests for the worker-authorization hijack: a provider must not be able to
/// adopt an address that already belongs to another provider, so isAuthorizedWorker cannot be
/// flipped to resolve a data-set-snapshotted worker of a deregistered provider to an attacker.
contract ServiceProviderRegistryWorkerAuthTest is MockFVMTest {
    using PDPOffering for PDPOffering.Schema;

    ServiceProviderRegistry registry;

    address victimWorker;
    address victimPayee;
    address attackerWorker;
    address attackerPayee;
    address freshWorker;

    function setUp() public override {
        super.setUp();
        victimWorker = makeAddr("victimWorker");
        victimPayee = makeAddr("victimPayee");
        attackerWorker = makeAddr("attackerWorker");
        attackerPayee = makeAddr("attackerPayee");
        freshWorker = makeAddr("freshWorker");

        ServiceProviderRegistry impl = new ServiceProviderRegistry(2);
        bytes memory initData = abi.encodeWithSelector(ServiceProviderRegistry.initialize.selector);
        registry = ServiceProviderRegistry(address(new ERC1967Proxy(address(impl), initData)));
    }

    function _register(address worker, address payee) internal returns (uint256 id) {
        vm.deal(worker, 10 ether);
        PDPOffering.Schema memory pdp = PDPOffering.Schema({
            serviceURL: "https://sp.example",
            minPieceSizeInBytes: 1024,
            maxPieceSizeInBytes: 1 << 30,
            ipniPiece: true,
            ipniIpfs: false,
            storagePricePerTibPerDay: 5e17,
            minProvingPeriodInEpochs: 2880,
            location: "US",
            paymentTokenAddress: IERC20(address(0))
        });
        (string[] memory keys, bytes[] memory vals) = pdp.toCapabilities(0);
        vm.prank(worker);
        id = registry.registerProvider{value: 5 ether}(
            payee, "p", "d", ServiceProviderRegistryStorage.ProductType.PDP, keys, vals
        );
    }

    // Core regression: the two-step hijack must be blocked at the adoption step.
    function test_hijackAfterDeregistrationIsBlocked() public {
        uint256 victimId = _register(victimWorker, victimPayee);
        uint256 attackerId = _register(attackerWorker, attackerPayee);

        // Baseline: only the victim worker is authorized for its own registration address.
        assertTrue(registry.isAuthorizedWorker(victimWorker, victimWorker), "victim authorized before");
        assertFalse(registry.isAuthorizedWorker(victimWorker, attackerWorker), "attacker not authorized before");

        // Victim deregisters while its data sets (snapshotting victimWorker) remain live elsewhere.
        vm.prank(victimPayee);
        registry.removeProvider(victimId, "");

        // The attacker tries to adopt the victim's freed worker address onto its own provider.
        vm.prank(attackerPayee);
        vm.expectRevert("Address already registered");
        registry.changeServiceProvider(attackerId, victimWorker);

        // Authorization is unchanged: the snapshot address still resolves only to itself.
        assertTrue(registry.isAuthorizedWorker(victimWorker, victimWorker), "victim still self-authorized");
        assertFalse(registry.isAuthorizedWorker(victimWorker, attackerWorker), "attacker still unauthorized");
    }

    // The deregistered address stays mapped to its (inactive) provider and resolves self-only.
    function test_deregisteredAddressResolvesSelfOnly() public {
        uint256 victimId = _register(victimWorker, victimPayee);
        vm.prank(victimPayee);
        registry.removeProvider(victimId, "");

        assertEq(registry.addressToProviderId(victimWorker), victimId, "mapping retained after removal");
        assertFalse(registry.isProviderActive(victimId), "provider inactive");
        assertTrue(registry.isAuthorizedWorker(victimWorker, victimWorker), "self authorized");
        assertFalse(registry.isAuthorizedWorker(victimWorker, attackerWorker), "other rejected");
        assertFalse(registry.isRegisteredProvider(victimWorker), "no longer a registered provider");
    }

    // The active guard on the no-arg overload prevents a second removal and a double count decrement.
    function test_doubleRemovalRevertsAndKeepsActiveCount() public {
        _register(victimWorker, victimWorker); // worker == payee, so the no-arg overload applies
        _register(attackerWorker, attackerWorker);
        assertEq(registry.activeProviderCount(), 2, "two active before removal");

        vm.prank(victimWorker);
        registry.removeProvider();
        assertEq(registry.activeProviderCount(), 1, "one active after removal");

        vm.prank(victimWorker);
        vm.expectRevert("Provider is not active");
        registry.removeProvider();
        assertEq(registry.activeProviderCount(), 1, "count unchanged after rejected second removal");
    }

    // A provider cannot adopt an address that currently belongs to another active provider.
    function test_cannotAdoptActiveOtherProviderAddress() public {
        _register(victimWorker, victimPayee);
        uint256 attackerId = _register(attackerWorker, attackerPayee);

        vm.prank(attackerPayee);
        vm.expectRevert("Address already registered");
        registry.changeServiceProvider(attackerId, victimWorker);
    }

    // Legitimate rotation to a fresh wallet, and rotate-back within the same provider, still work.
    function test_legitimateRotationStillWorks() public {
        uint256 id = _register(victimWorker, victimPayee);

        vm.prank(victimPayee);
        registry.changeServiceProvider(id, freshWorker);
        assertEq(registry.getProvider(id).info.serviceProvider, freshWorker, "rotated to fresh wallet");
        assertTrue(registry.isAuthorizedWorker(victimWorker, freshWorker), "snapshot resolves to new worker");
        assertFalse(registry.isAuthorizedWorker(victimWorker, victimWorker), "old worker revoked while active");

        // Rotate back to the original worker (same provider) is allowed.
        vm.prank(victimPayee);
        registry.changeServiceProvider(id, victimWorker);
        assertEq(registry.getProvider(id).info.serviceProvider, victimWorker, "rotated back");
    }

    // A deregistered address can still re-register; it gets a fresh provider id.
    function test_reregisterAfterRemovalStillWorks() public {
        uint256 firstId = _register(victimWorker, victimWorker);
        vm.prank(victimWorker);
        registry.removeProvider();

        uint256 secondId = _register(victimWorker, victimWorker);
        assertGt(secondId, firstId, "re-registration gets a new id");
        assertTrue(registry.isProviderActive(secondId), "re-registered provider active");
        assertEq(registry.addressToProviderId(victimWorker), secondId, "mapping points at the new provider");
    }

    // After rotate-then-remove, BOTH the former and the current worker address stay mapped to the
    // inactive provider, resolve self-only, and neither can be adopted by another provider.
    function test_rotateThenRemoveKeepsBothAddressesSelfOnly() public {
        uint256 victimId = _register(victimWorker, victimPayee);

        // Rotate the live provider from victimWorker to freshWorker.
        vm.prank(victimPayee);
        registry.changeServiceProvider(victimId, freshWorker);

        // Deregister while data sets snapshotting either address may still be live.
        vm.prank(victimPayee);
        registry.removeProvider(victimId, "");

        // Both addresses keep resolving to the inactive provider through both ID getters.
        assertEq(registry.addressToProviderId(victimWorker), victimId, "former worker still mapped");
        assertEq(registry.addressToProviderId(freshWorker), victimId, "current worker still mapped");
        assertEq(registry.getProviderIdByAddress(victimWorker), victimId, "getProviderIdByAddress: former worker");
        assertEq(registry.getProviderIdByAddress(freshWorker), victimId, "getProviderIdByAddress: current worker");
        assertEq(
            registry.getProviderIdByWorkerAddress(victimWorker), victimId, "getProviderIdByWorkerAddress: former worker"
        );
        assertEq(
            registry.getProviderIdByWorkerAddress(freshWorker), victimId, "getProviderIdByWorkerAddress: current worker"
        );

        // Each snapshot address resolves only to itself; no cross-authorization between them.
        assertTrue(registry.isAuthorizedWorker(victimWorker, victimWorker), "former worker self-authorized");
        assertTrue(registry.isAuthorizedWorker(freshWorker, freshWorker), "current worker self-authorized");
        assertFalse(registry.isAuthorizedWorker(victimWorker, freshWorker), "no cross auth former->current");
        assertFalse(registry.isAuthorizedWorker(freshWorker, victimWorker), "no cross auth current->former");

        // Neither address can be adopted by a different provider.
        uint256 attackerId = _register(attackerWorker, attackerPayee);
        vm.prank(attackerPayee);
        vm.expectRevert("Address already registered");
        registry.changeServiceProvider(attackerId, victimWorker);
        vm.prank(attackerPayee);
        vm.expectRevert("Address already registered");
        registry.changeServiceProvider(attackerId, freshWorker);
    }
}
