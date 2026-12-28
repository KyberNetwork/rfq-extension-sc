// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {BaseTest} from './Base.t.sol';
import {ICommon} from 'ks-common-sc/src/interfaces/ICommon.sol';
import {IOrderMixin} from 'limit-order-protocol/contracts/interfaces/IOrderMixin.sol';
import {TakerTraits} from 'limit-order-protocol/contracts/libraries/TakerTraitsLib.sol';
import {DecayCurveAmountGetter} from 'src/1inch/DecayCurveAmountGetter.sol';
import {DynamicSignalAmountGetter} from 'src/1inch/DynamicSignalAmountGetter.sol';

/// @dev The signals last for one transaction. Without `isolate`, each test is one transaction.
/// forge-config: default.isolate = false
contract DynamicSignalAmountGetterTest is BaseTest {
  uint256 internal constant _AMOUNT = 100 ether;
  uint256 internal constant _START_TIME = 20;
  uint256 internal constant _EXPIRATION = 120;
  uint256 internal constant _NOW = 60;
  uint256 internal constant _EXPONENT = 2e18;
  uint256 internal constant _AMPLIFICATION = 0.3e18;
  uint256 internal constant _LIMIT = 0.1e18;

  struct SignedOrder {
    IOrderMixin.Order order;
    bytes32 r;
    bytes32 vs;
    bytes extension;
  }

  DynamicSignalAmountGetter internal _getter;
  bool internal _decayRequiresSignal;

  function setUp() public override {
    super.setUp();
    _getter = new DynamicSignalAmountGetter(makeAddr('admin'), makeAddr('executor'));
    _amountGetter = _getter;
    vm.warp(_NOW);
  }

  function test_WorkedExample() public {
    uint256[] memory adjustments = _adjustments(0.01e18, 0.02e18);

    _assertFill(_LIMIT, adjustments, 0, 95.2 ether);
    _assertFill(_LIMIT, adjustments, 1, 94.2 ether);
    _assertFill(_LIMIT, adjustments, 2, 93.2 ether);
    _assertFill(_LIMIT, adjustments, 3, 92.2 ether);
  }

  function test_TotalReduction_IsCapped() public {
    uint256[] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // The decay of 4.8% and the adjustment of 3% are together 7.8%
    _assertFill(0.078e18, adjustments, 3, 92.2 ether);
    _assertFill(0.06e18, adjustments, 3, 94 ether);
    // The limit is less than the decay
    _assertFill(0.03e18, adjustments, 3, 97 ether);
    _assertFill(0.03e18, adjustments, 0, 97 ether);
    _assertFill(0, adjustments, 3, 100 ether);
  }

  function test_TotalReduction_IsCappedAtExpiration() public {
    vm.warp(_EXPIRATION);
    // The decay is 30%
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), 0, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), 3, 90 ether);
    _assertFill(0.32e18, _adjustments(0.01e18, 0.02e18), 3, 68 ether);
  }

  function test_TotalReduction_HugeEntry() public {
    _assertFill(_LIMIT, _adjustments(type(uint256).max, 0.02e18), 1, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, type(uint256).max), 3, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, type(uint256).max), 1, 94.2 ether);
  }

  function test_BitsBeyondLength_AreIgnored() public {
    uint256[] memory adjustments = _adjustments(0.01e18, 0.02e18);

    _assertFill(_LIMIT, adjustments, 1 << 2, 95.2 ether);
    _assertFill(_LIMIT, adjustments, type(uint256).max, 92.2 ether);
    _assertFill(_LIMIT, new uint256[](0), type(uint256).max, 95.2 ether);
  }

  function test_EntriesBeyondMask_AreNeverApplied() public {
    uint256[] memory adjustments = new uint256[](257);
    adjustments[255] = 0.01e18;
    adjustments[256] = 0.05e18;

    _assertFill(_LIMIT, adjustments, type(uint256).max, 94.2 ether);
  }

  function test_AppliedWithoutDecay() public {
    uint256[] memory adjustments = _adjustments(0.01e18, 0.02e18);
    _updateSignals(3);

    // Exponent 0, after the start time
    SignedOrder memory signed =
      _createOrder(abi.encode(_START_TIME, 0, _AMPLIFICATION, _LIMIT, false, adjustments), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 97 ether);

    vm.warp(_START_TIME - 10);
    signed = _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 97 ether);
  }

  function test_DecayRequiresSignal() public {
    _decayRequiresSignal = true;
    uint256[] memory adjustments = _adjustments(0.01e18, 0.02e18);

    _assertFill(_LIMIT, adjustments, 0, 100 ether);
    _assertFill(_LIMIT, adjustments, 1, 94.2 ether);
    _assertFill(_LIMIT, adjustments, 3, 92.2 ether);
    _assertFill(0.06e18, adjustments, 3, 94 ether);
    // An entry of zero applies only the decay
    _assertFill(_LIMIT, _adjustments(0, 0.02e18), 1, 95.2 ether);
  }

  function test_DecayRequiresSignal_IgnoresBitsBeyondLength() public {
    _decayRequiresSignal = true;

    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), 1 << 2, 100 ether);
    _assertFill(_LIMIT, new uint256[](0), type(uint256).max, 100 ether);
    _assertFill(_LIMIT, new uint256[](255), 1 << 255, 100 ether);
    _assertFill(_LIMIT, new uint256[](256), 1 << 255, 95.2 ether);
    _assertFill(_LIMIT, new uint256[](257), 1 << 255, 95.2 ether);
  }

  function test_DecayRequiresSignal_BeforeStartTime() public {
    _decayRequiresSignal = true;
    vm.warp(_START_TIME);

    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), 3, 97 ether);
  }

  function test_MaxReduction_BeforeExpiration() public {
    vm.warp(_EXPIRATION - 1);
    // 100 - 100 * 0.3 * 0.99^2 - 100 * 0.7
    _assertFill(1e18, _adjustments(0.7e18, 0), 1, 0.597 ether);
  }

  function test_MaxReduction_AtExpiration() public {
    vm.warp(_EXPIRATION);
    _updateSignals(1);
    bytes memory extraData = _extraData(1e18, _adjustments(0.7e18, 0));

    // The two reductions round down, thus 1 wei stays
    SignedOrder memory signed = _createOrder(extraData, _AMOUNT + 1);
    assertEq(_fill(signed, _AMOUNT), 1);

    // The protocol refuses a making amount of zero
    signed = _createOrder(extraData, _AMOUNT);
    vm.expectRevert(IOrderMixin.SwapWithZeroAmount.selector);
    _fill(signed, _AMOUNT);
  }

  function test_TotalReduction_IsCappedAtMakingAmount() public {
    _updateSignals(3);

    // The decay of 4.8% and the adjustment of 96% are together more than 100%
    bytes memory extraData = _extraData(1e18, _adjustments(0.95e18, 0.01e18));
    assertEq(_quote(_getter, extraData, _AMOUNT, _AMOUNT), 0);

    // The protocol refuses a making amount of zero
    SignedOrder memory signed = _createOrder(extraData, _AMOUNT);
    vm.expectRevert(IOrderMixin.SwapWithZeroAmount.selector);
    _fill(signed, _AMOUNT);

    extraData = _extraData(1e18, _adjustments(type(uint256).max, type(uint256).max));
    assertEq(_quote(_getter, extraData, _AMOUNT, _AMOUNT), 0);
  }

  function testRevert_AmplificationFactorTooHigh() public {
    SignedOrder memory signed = _createOrder(
      abi.encode(_START_TIME, _EXPONENT, 1e18 + 1, _LIMIT, false, new uint256[](0)), _AMOUNT
    );
    vm.expectRevert(DecayCurveAmountGetter.AmplificationFactorTooHigh.selector);
    _fill(signed, _AMOUNT);
  }

  function test_SignalsUpdate_ChangesNextFill() public {
    vm.warp(_START_TIME);
    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);

    assertEq(_fill(signed, 40 ether), 40 ether);
    _updateSignals(1);
    assertEq(_fill(signed, 40 ether), 39.6 ether);
  }

  function test_Signals_StayAfterFill() public {
    _updateSignals(3);
    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);

    assertEq(_fill(signed, 50 ether), 46.1 ether);
    assertEq(_getter.signals(), 3);
    assertEq(_fill(signed, 50 ether), 46.1 ether);
  }

  /// @dev With `isolate`, each call from the test is a separate transaction.
  /// forge-config: default.isolate = true
  function test_Signals_AreZeroInNextTransaction() public {
    _updateSignals(3);
    assertEq(_getter.signals(), 0);

    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 95.2 ether);
  }

  function test_RemainingAmount_AppliesToFinalAmount() public {
    vm.warp(_START_TIME);
    _updateSignals(1);
    SignedOrder memory signed = _createOrder(_extraData(_LIMIT, _adjustments(0.1e18, 0)), _AMOUNT);

    assertEq(_fill(signed, 50 ether), 45 ether);

    // 55 ether remain. The final amount of 63 ether does not fit
    vm.expectRevert(DecayCurveAmountGetter.TooMuchMakingAmount.selector);
    _fill(signed, 70 ether);

    // The amount before the adjustment is 60 ether, the final amount is 54 ether
    assertEq(_fill(signed, 60 ether), 54 ether);
  }

  function test_Constructor_SetsExecutor() public {
    assertEq(_getter.EXECUTOR(), makeAddr('executor'));

    vm.expectRevert(ICommon.InvalidAddress.selector);
    new DynamicSignalAmountGetter(makeAddr('admin'), address(0));
  }

  function test_UpdateSignals_ReplacesMask() public {
    vm.prank(makeAddr('executor'));
    _getter.updateSignals(5);
    assertEq(_getter.signals(), 5);

    _updateSignals(2);
    assertEq(_getter.signals(), 2);
  }

  function testRevert_UpdateSignals_OnlyExecutor(address caller) public {
    vm.assume(caller != _getter.EXECUTOR());
    vm.expectRevert(DynamicSignalAmountGetter.OnlyExecutor.selector);
    vm.prank(caller);
    _getter.updateSignals(1);

    vm.expectRevert(DynamicSignalAmountGetter.OnlyExecutor.selector);
    vm.prank(makeAddr('admin'));
    _getter.updateSignals(1);
  }

  function testFuzz_TotalReduction(
    uint256 mask,
    uint256[20] memory seeds,
    uint256 length,
    uint256 limit,
    bool decayRequiresSignal
  ) public {
    _decayRequiresSignal = decayRequiresSignal;
    length = bound(length, 0, seeds.length);
    limit = bound(limit, 0, 1e18);
    _updateSignals(mask);

    uint256[] memory adjustments = new uint256[](length);
    uint256 expectedTotal;
    bool hasActiveSignal;
    for (uint256 i = 0; i < length; i++) {
      // One entry in eight keeps its full range
      adjustments[i] = seeds[i] % 8 == 0 ? seeds[i] : seeds[i] % 0.1e18;
      if (mask & (1 << i) != 0) {
        hasActiveSignal = true;
        expectedTotal = adjustments[i] > type(uint256).max - expectedTotal
          ? type(uint256).max
          : expectedTotal + adjustments[i];
      }
    }
    // The decay at this time is 0.3 * 0.4^2 = 4.8%
    uint256 decay = hasActiveSignal || !decayRequiresSignal ? 0.048e18 : 0;
    expectedTotal =
      expectedTotal > type(uint256).max - decay ? type(uint256).max : expectedTotal + decay;
    if (expectedTotal > limit) {
      expectedTotal = limit;
    }

    assertEq(
      _quote(_getter, _extraData(limit, adjustments), _AMOUNT, _AMOUNT),
      _AMOUNT - (_AMOUNT * expectedTotal) / 1e18
    );
  }

  function testFuzz_NoSignals_EqualsDecayCurve(
    uint256 makingAmount,
    uint256 takingAmount,
    uint256 startTime,
    uint256 timestamp,
    uint256 exponent,
    uint256 amplificationFactor,
    uint256 limit,
    uint256[] memory adjustments
  ) public {
    makingAmount = bound(makingAmount, 1, 100_000 ether);
    takingAmount = bound(takingAmount, 1, 100_000 ether);
    startTime = bound(startTime, 0, _EXPIRATION - 1);
    timestamp = bound(timestamp, 0, _EXPIRATION);
    exponent = bound(exponent, 0, 4e18);
    amplificationFactor = bound(amplificationFactor, 0, 1e18);
    // The limit does not cap the decay
    limit = bound(limit, amplificationFactor, 1e18);
    vm.warp(timestamp);

    DecayCurveAmountGetter decayGetter = new DecayCurveAmountGetter(makeAddr('admin'));

    assertEq(
      _quote(
        _getter,
        abi.encode(startTime, exponent, amplificationFactor, limit, false, adjustments),
        makingAmount,
        takingAmount
      ),
      _quote(
        decayGetter,
        abi.encode(startTime, exponent, amplificationFactor),
        makingAmount,
        takingAmount
      )
    );
  }

  /// @dev Returns an array of two adjustments.
  function _adjustments(uint256 first, uint256 second)
    internal
    pure
    returns (uint256[] memory adjustments)
  {
    adjustments = new uint256[](2);
    adjustments[0] = first;
    adjustments[1] = second;
  }

  /// @dev Encodes `extraData` with the time decay of the worked example.
  function _extraData(uint256 limit, uint256[] memory adjustments)
    internal
    view
    returns (bytes memory)
  {
    return abi.encode(
      _START_TIME, _EXPONENT, _AMPLIFICATION, limit, _decayRequiresSignal, adjustments
    );
  }

  /// @dev Updates the signals as the executor.
  function _updateSignals(uint256 signals) internal {
    vm.prank(_getter.EXECUTOR());
    _getter.updateSignals(signals);
  }

  /// @dev Builds and signs an order of `makingAmount` for `_AMOUNT` that permits partial fills.
  function _createOrder(bytes memory extraData, uint256 makingAmount)
    internal
    returns (SignedOrder memory signed)
  {
    _flags = [_HAS_EXTENSION_FLAG, _ALLOW_MULTIPLE_FILLS_FLAG];
    signed.extension = _buildExtension(extraData, '');
    signed.order = _buildOrder(signed.extension, _AMOUNT, makingAmount, _EXPIRATION);
    (, signed.r, signed.vs) = _signOrder(signed.order);
  }

  /// @dev Fills `takingAmount` of the order and returns the making amount.
  function _fill(SignedOrder memory signed, uint256 takingAmount)
    internal
    returns (uint256 makingAmountFilled)
  {
    TakerTraits takerTraits = _buildTakerTraits(signed.extension.length);
    vm.prank(_taker);
    (makingAmountFilled,,) = _limitOrder.fillOrderArgs(
      signed.order, signed.r, signed.vs, takingAmount, takerTraits, signed.extension
    );
  }

  /// @dev Fills a new order of `_AMOUNT` for `_AMOUNT` in full and checks the making amount.
  function _assertFill(
    uint256 limit,
    uint256[] memory adjustments,
    uint256 signals,
    uint256 expectedMakingAmount
  ) internal {
    uint256 snapshotId = vm.snapshotState();
    _updateSignals(signals);
    SignedOrder memory signed = _createOrder(_extraData(limit, adjustments), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), expectedMakingAmount);
    vm.revertToState(snapshotId);
  }

  /// @dev Reads the making amount from `getter` for a new order.
  function _quote(
    DecayCurveAmountGetter getter,
    bytes memory extraData,
    uint256 makingAmount,
    uint256 takingAmount
  ) internal view returns (uint256) {
    IOrderMixin.Order memory order = _buildOrder('', takingAmount, makingAmount, _EXPIRATION);
    return
      getter.getMakingAmount(order, '', bytes32(0), _taker, takingAmount, makingAmount, extraData);
  }
}
