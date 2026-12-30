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
  uint256 internal constant _TIME_DECAY_EXP = 2e18;
  uint256 internal constant _TIME_DECAY_AMP_FACTOR = 0.3e18;
  uint256 internal constant _LIMIT = 0.1e18;

  /// @dev The value 1 for the first and for the second signal
  uint256 internal constant _FIRST = 1;
  uint256 internal constant _SECOND = 1 << 3;

  struct PFeeCurve {
    uint256 minFee;
    uint256 maxFee;
    uint256 exp;
    uint256 ampFactor;
  }

  struct SignedOrder {
    IOrderMixin.Order order;
    bytes32 r;
    bytes32 vs;
    bytes extension;
  }

  DynamicSignalAmountGetter internal _getter;
  uint256 internal _triggerSignals;
  PFeeCurve internal _pFeeCurve;

  function setUp() public override {
    super.setUp();
    _getter = new DynamicSignalAmountGetter(makeAddr('admin'), _taker);
    _amountGetter = _getter;
    vm.warp(_NOW);
  }

  function test_WorkedExample() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    _assertFill(_LIMIT, adjustments, 0, 95.2 ether);
    _assertFill(_LIMIT, adjustments, _FIRST, 94.2 ether);
    _assertFill(_LIMIT, adjustments, _SECOND, 93.2 ether);
    _assertFill(_LIMIT, adjustments, _FIRST | _SECOND, 92.2 ether);
  }

  function test_TotalReduction_IsCapped() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // The time decay of 4.8% and the adjustment of 3% are together 7.8%
    _assertFill(0.078e18, adjustments, _FIRST | _SECOND, 92.2 ether);
    _assertFill(0.06e18, adjustments, _FIRST | _SECOND, 94 ether);
    // The limit is less than the time decay
    _assertFill(0.03e18, adjustments, _FIRST | _SECOND, 97 ether);
    _assertFill(0.03e18, adjustments, 0, 97 ether);
    _assertFill(0, adjustments, _FIRST | _SECOND, 100 ether);
  }

  function test_TotalReduction_IsCappedAtExpiration() public {
    vm.warp(_EXPIRATION);
    // The time decay is 30%
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), 0, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), _FIRST | _SECOND, 90 ether);
    _assertFill(0.32e18, _adjustments(0.01e18, 0.02e18), _FIRST | _SECOND, 68 ether);
  }

  function test_TotalReduction_HugeEntry() public {
    _assertFill(_LIMIT, _adjustments(type(uint256).max, 0.02e18), _FIRST, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, 1 << 255), _FIRST | _SECOND, 90 ether);
    _assertFill(_LIMIT, _adjustments(0.01e18, type(uint256).max), _FIRST, 94.2 ether);
  }

  function testRevert_TotalAdjustment_Overflow() public {
    _updateSignals(_FIRST | _SECOND);
    bytes memory extraData = _extraData(_LIMIT, _adjustments(1, type(uint256).max));
    vm.expectRevert(abi.encodeWithSignature('Panic(uint256)', 0x11));
    _quote(_getter, extraData, _AMOUNT, _AMOUNT);
  }

  function test_SignalValue_SelectsEntry() public {
    uint256[][] memory adjustments = new uint256[][](2);
    adjustments[0] = new uint256[](7);
    adjustments[1] = new uint256[](7);
    for (uint256 value = 1; value < 8; value++) {
      adjustments[0][value - 1] = value * 0.001e18;
      adjustments[1][value - 1] = value * 0.01e18;
    }

    for (uint256 value = 0; value < 8; value++) {
      _assertFill(1e18, adjustments, value, 95.2 ether - value * 0.1 ether);
      _assertFill(1e18, adjustments, value << 3, 95.2 ether - value * 1 ether);
      _assertFill(1e18, adjustments, value | ((7 - value) << 3), 88.2 ether + value * 0.9 ether);
    }
  }

  function test_SignalValueZero_HasNoAdjustment() public {
    uint256[][] memory adjustments = _adjustments(0.05e18, 0.05e18);

    _assertFill(_LIMIT, adjustments, 0, 95.2 ether);
    _assertFill(_LIMIT, adjustments, _SECOND, 90.2 ether);

    // A fill without an update of the signals
    SignedOrder memory signed = _createOrder(_extraData(_LIMIT, adjustments), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 95.2 ether);
  }

  function test_SignalsWithoutEntry_AreIgnored() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // The third signal has no entry, and the first signal has no entry for the value 2
    _assertFill(_LIMIT, adjustments, 1 << 6, 95.2 ether);
    _assertFill(_LIMIT, adjustments, 2 | _SECOND, 93.2 ether);
    _assertFill(_LIMIT, adjustments, type(uint256).max, 95.2 ether);
    _assertFill(_LIMIT, new uint256[][](0), type(uint256).max, 95.2 ether);
    _assertFill(_LIMIT, new uint256[][](3), type(uint256).max, 95.2 ether);
  }

  function test_EntriesBeyondMaxSignals_AreNeverApplied() public {
    uint256[][] memory adjustments = new uint256[][](87);
    adjustments[84] = new uint256[](7);
    adjustments[84][6] = 0.01e18;
    adjustments[85] = new uint256[](7);
    adjustments[86] = new uint256[](7);
    for (uint256 j = 0; j < 7; j++) {
      adjustments[85][j] = 0.05e18;
      adjustments[86][j] = 0.05e18;
    }

    _assertFill(_LIMIT, adjustments, type(uint256).max, 94.2 ether);
    _assertFill(_LIMIT, adjustments, 1 << 255, 95.2 ether);
    _assertFill(_LIMIT, adjustments, 7 << 252, 94.2 ether);
  }

  function test_PFee_WorkedExample() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);
    _pFeeCurve = PFeeCurve(1 gwei, 5 gwei, 2e18, 0.2e18);
    vm.fee(10 gwei);

    // No reduction up to the minimum fee
    _setPFee(0);
    _assertFill(1e18, adjustments, 0, 95.2 ether);
    _setPFee(1 gwei);
    _assertFill(1e18, adjustments, 0, 95.2 ether);

    // 100 * 0.2 * 0.5^2 = 5
    _setPFee(3 gwei);
    _assertFill(1e18, adjustments, 0, 90.2 ether);
    _assertFill(1e18, adjustments, _FIRST | _SECOND, 87.2 ether);
    _assertFill(_LIMIT, adjustments, _FIRST | _SECOND, 90 ether);

    // The maximum fee and more give the full reduction of 20
    _setPFee(5 gwei);
    _assertFill(1e18, adjustments, 0, 75.2 ether);
    _setPFee(500 gwei);
    _assertFill(1e18, adjustments, 0, 75.2 ether);
  }

  function test_PFee_WithoutEffect() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);
    vm.fee(10 gwei);

    // A gas price below the base fee
    _pFeeCurve = PFeeCurve(0, 5 gwei, 1e18, 0.2e18);
    vm.txGasPrice(9 gwei);
    _assertFill(1e18, adjustments, 0, 95.2 ether);

    // An exponent of zero, then a maximum fee that is not more than the minimum fee
    _setPFee(5 gwei);
    _pFeeCurve = PFeeCurve(0, 5 gwei, 0, 0.2e18);
    _assertFill(1e18, adjustments, 0, 95.2 ether);
    _pFeeCurve = PFeeCurve(2 gwei, 2 gwei, 1e18, 0.2e18);
    _assertFill(1e18, adjustments, 0, 95.2 ether);
    _pFeeCurve = PFeeCurve(2 gwei, 1 gwei, 1e18, 0.2e18);
    _assertFill(1e18, adjustments, 0, 95.2 ether);
  }

  function testRevert_PFee_InvalidCurve() public {
    _setPFee(1 gwei);

    _pFeeCurve = PFeeCurve(0, 5 gwei, 1e18, 1e18 + 1);
    SignedOrder memory signed = _createOrder(_extraData(1e18, new uint256[][](0)), _AMOUNT);
    vm.expectRevert(DecayCurveAmountGetter.AmplificationFactorTooHigh.selector);
    _fill(signed, _AMOUNT);

    _pFeeCurve = PFeeCurve(0, 5 gwei, 4e18 + 1, 0.2e18);
    signed = _createOrder(_extraData(1e18, new uint256[][](0)), _AMOUNT);
    vm.expectRevert(DecayCurveAmountGetter.ExponentTooHigh.selector);
    _fill(signed, _AMOUNT);
  }

  function testFuzz_PFee(
    uint256 minFee,
    uint256 maxFee,
    uint256 pFee,
    uint256 ampFactor,
    uint256 exp
  ) public {
    minFee = bound(minFee, 0, 100 gwei);
    maxFee = bound(maxFee, minFee + 1, 200 gwei);
    pFee = bound(pFee, 0, 300 gwei);
    ampFactor = bound(ampFactor, 0, 0.9e18);
    exp = bound(exp, 1, 4);
    _pFeeCurve = PFeeCurve(minFee, maxFee, exp * 1e18, ampFactor);
    vm.fee(7 gwei);
    _setPFee(pFee);

    uint256 expectedReduction;
    if (pFee >= maxFee) {
      expectedReduction = 100 * ampFactor;
    } else if (pFee > minFee) {
      expectedReduction = (100 * ampFactor * (pFee - minFee) ** exp) / (maxFee - minFee) ** exp;
    }

    assertApproxEqAbs(
      _quote(_getter, _extraData(1e18, new uint256[][](0)), _AMOUNT, _AMOUNT),
      95.2 ether - expectedReduction,
      1000
    );
  }

  function test_AppliedWithoutTimeDecay() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);
    _updateSignals(_FIRST | _SECOND);

    // Exponent 0, after the start time
    SignedOrder memory signed = _createOrder(
      abi.encode(_START_TIME, 0, _TIME_DECAY_AMP_FACTOR, 0, 0, 0, 0, 0, adjustments, _LIMIT),
      _AMOUNT
    );
    assertEq(_fill(signed, _AMOUNT), 97 ether);

    vm.warp(_START_TIME - 10);
    signed = _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 97 ether);
  }

  function test_TriggerSignals_OneIsSufficient() public {
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // Only the first signal is a trigger
    _triggerSignals = 1;
    _assertFill(_LIMIT, adjustments, 0, 100 ether);
    _assertFill(_LIMIT, adjustments, _SECOND, 100 ether);
    _assertFill(_LIMIT, adjustments, _FIRST, 94.2 ether);
    _assertFill(_LIMIT, adjustments, _FIRST | _SECOND, 92.2 ether);

    // The two signals are triggers
    _triggerSignals = 3;
    _assertFill(_LIMIT, adjustments, 0, 100 ether);
    _assertFill(_LIMIT, adjustments, 1 << 6, 100 ether);
    _assertFill(_LIMIT, adjustments, _FIRST, 94.2 ether);
    _assertFill(_LIMIT, adjustments, _SECOND, 93.2 ether);
    _assertFill(_LIMIT, adjustments, _FIRST | _SECOND, 92.2 ether);
    _assertFill(0.06e18, adjustments, _FIRST | _SECOND, 94 ether);
  }

  function test_TriggerSignals_ActiveWithoutAdjustment() public {
    // Each value that is not 0 makes the signal active, also without an entry
    _triggerSignals = 1;
    for (uint256 value = 1; value < 8; value++) {
      _assertFill(_LIMIT, new uint256[][](0), value, 95.2 ether);
    }
    _assertFill(_LIMIT, _adjustments(0, 0.02e18), _FIRST, 95.2 ether);

    _triggerSignals = 1 << 84;
    _assertFill(_LIMIT, new uint256[][](0), 1 << 252, 95.2 ether);
    _assertFill(_LIMIT, new uint256[][](0), ~uint256(7 << 252), 100 ether);
  }

  function test_TriggerSignals_Time() public {
    _triggerSignals = _getter.TIME_SIGNAL();
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // The time is not active at the start time
    vm.warp(_START_TIME);
    _assertFill(_LIMIT, adjustments, _FIRST, 100 ether);
    _assertFill(_LIMIT, adjustments, type(uint256).max, 100 ether);

    // 100 * 0.3 * 0.01^2 = 0.003
    vm.warp(_START_TIME + 1);
    _assertFill(_LIMIT, adjustments, _FIRST, 98.997 ether);
    vm.warp(_NOW);
    _assertFill(_LIMIT, adjustments, _FIRST, 94.2 ether);
  }

  function test_TriggerSignals_PFee() public {
    _triggerSignals = _getter.PFEE_SIGNAL();
    _pFeeCurve = PFeeCurve(2 gwei, 6 gwei, 1e18, 0.2e18);
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);
    vm.fee(10 gwei);

    // The priority fee is not active at the minimum fee
    _setPFee(2 gwei);
    _assertFill(1e18, adjustments, _FIRST, 100 ether);
    _assertFill(1e18, adjustments, type(uint256).max, 100 ether);

    // 100 * 0.2 / 4 gwei = 5 gwei
    _setPFee(2 gwei + 1);
    _assertFill(1e18, adjustments, _FIRST, 94.2 ether - 5 gwei);
    // 100 * 0.2 * 0.25 = 5
    _setPFee(3 gwei);
    _assertFill(1e18, adjustments, _FIRST, 89.2 ether);

    // An exponent of zero disables the reduction, but the minimum fee stays a trigger
    _pFeeCurve.exp = 0;
    _assertFill(1e18, adjustments, _FIRST, 94.2 ether);
    _setPFee(2 gwei);
    _assertFill(1e18, adjustments, _FIRST, 100 ether);
  }

  function test_TriggerSignals_AllKinds() public {
    _triggerSignals = 3 | _getter.TIME_SIGNAL() | _getter.PFEE_SIGNAL();
    _pFeeCurve = PFeeCurve(2 gwei, 6 gwei, 1e18, 0.2e18);
    uint256[][] memory adjustments = _adjustments(0.01e18, 0.02e18);

    // None is active, then only a signal, then only the priority fee
    vm.warp(_START_TIME - 1);
    _setPFee(1 gwei);
    _assertFill(1e18, adjustments, 0, 100 ether);
    _assertFill(1e18, adjustments, _FIRST, 99 ether);
    _setPFee(3 gwei);
    _assertFill(1e18, adjustments, 0, 95 ether);

    // Only the time, then all
    vm.warp(_NOW);
    _setPFee(1 gwei);
    _assertFill(1e18, adjustments, 0, 95.2 ether);
    _setPFee(3 gwei);
    _assertFill(1e18, adjustments, _FIRST | _SECOND, 87.2 ether);
  }

  function test_TriggerSignals_BitWithoutSignal_IsNeverActive() public {
    for (uint256 i = 87; i < 256; i += 13) {
      _triggerSignals = 1 << i;
      _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), type(uint256).max, 100 ether);
    }
    _triggerSignals = 1 << 255;
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), type(uint256).max, 100 ether);

    // Such a bit does not prevent the effect of the other bits
    _triggerSignals = (1 << 255) | 1;
    _assertFill(_LIMIT, _adjustments(0.01e18, 0.02e18), _FIRST, 94.2 ether);
  }

  function test_MaxReduction_BeforeExpiration() public {
    vm.warp(_EXPIRATION - 1);
    // 100 - 100 * 0.3 * 0.99^2 - 100 * 0.7
    _assertFill(1e18, _adjustments(0.7e18, 0), _FIRST, 0.597 ether);
  }

  function test_MaxReduction_AtExpiration() public {
    vm.warp(_EXPIRATION);
    _updateSignals(_FIRST);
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
    _updateSignals(_FIRST | _SECOND);

    // The time decay of 4.8% and the adjustment of 96% are together more than 100%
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
      abi.encode(_START_TIME, _TIME_DECAY_EXP, 1e18 + 1, 0, 0, 0, 0, 0, new uint256[][](0), _LIMIT),
      _AMOUNT
    );
    vm.expectRevert(DecayCurveAmountGetter.AmplificationFactorTooHigh.selector);
    _fill(signed, _AMOUNT);
  }

  function test_SignalsUpdate_ChangesNextFill() public {
    vm.warp(_START_TIME);
    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);

    assertEq(_fill(signed, 40 ether), 40 ether);
    _updateSignals(_FIRST);
    assertEq(_fill(signed, 40 ether), 39.6 ether);
  }

  function test_Signals_StayAfterFill() public {
    _updateSignals(_FIRST | _SECOND);
    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);

    assertEq(_fill(signed, 50 ether), 46.1 ether);
    assertEq(_getter.signals(), _FIRST | _SECOND);
    assertEq(_fill(signed, 50 ether), 46.1 ether);
  }

  /// @dev With `isolate`, each call from the test is a separate transaction.
  /// forge-config: default.isolate = true
  function test_Signals_AreZeroInNextTransaction() public {
    _updateSignals(_FIRST | _SECOND);
    assertEq(_getter.signals(), 0);

    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);
    assertEq(_fill(signed, _AMOUNT), 95.2 ether);
  }

  function test_RemainingAmount_AppliesToFinalAmount() public {
    vm.warp(_START_TIME);
    _updateSignals(_FIRST);
    SignedOrder memory signed = _createOrder(_extraData(_LIMIT, _adjustments(0.1e18, 0)), _AMOUNT);

    assertEq(_fill(signed, 50 ether), 45 ether);

    // 55 ether remain. The final amount of 63 ether does not fit
    vm.expectRevert(DecayCurveAmountGetter.TooMuchMakingAmount.selector);
    _fill(signed, 70 ether);

    // The amount before the adjustment is 60 ether, the final amount is 54 ether
    assertEq(_fill(signed, 60 ether), 54 ether);
  }

  function test_Constructor_SetsExecutor() public {
    assertEq(_getter.EXECUTOR(), _taker);

    vm.expectRevert(ICommon.InvalidAddress.selector);
    new DynamicSignalAmountGetter(makeAddr('admin'), address(0));
  }

  function test_UpdateSignals_ReplacesAllValues() public {
    vm.prank(_taker);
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

  function testRevert_Fill_OnlyExecutor(address caller) public {
    vm.assume(caller != _taker);
    SignedOrder memory signed =
      _createOrder(_extraData(_LIMIT, _adjustments(0.01e18, 0.02e18)), _AMOUNT);
    assertEq(_fill(signed, 40 ether), 38.08 ether);

    _taker = caller;
    vm.expectRevert(DynamicSignalAmountGetter.OnlyExecutor.selector);
    _fill(signed, 40 ether);
  }

  function testFuzz_TotalReduction(
    uint256 signals,
    uint256 triggerSignals,
    uint256 seed,
    uint256 length,
    uint256 limit,
    bool isTimeActive,
    bool isPFeeActive
  ) public {
    length = bound(length, 0, 90);
    limit = bound(limit, 0, 1e18);
    if (!isTimeActive) vm.warp(_START_TIME);
    _pFeeCurve = PFeeCurve(1 gwei, 5 gwei, 1e18, 0.2e18);
    _setPFee(isPFeeActive ? 2 gwei : 1 gwei);
    _updateSignals(signals);

    uint256 activeSignals;
    for (uint256 i = 0; i < 85; i++) {
      if ((signals / 8 ** i) % 8 != 0) activeSignals += 2 ** i;
    }
    if (isTimeActive) activeSignals += 2 ** 85;
    if (isPFeeActive) activeSignals += 2 ** 86;
    // No trigger signal is active in one half of the runs. In the other half, there is one more
    // trigger signal, which can be active or not
    _triggerSignals = triggerSignals & ~activeSignals;
    if (seed % 2 == 0) _triggerSignals |= 2 ** (triggerSignals % 88);
    if (seed % 8 == 1) _triggerSignals = 0;

    uint256[][] memory adjustments = new uint256[][](length);
    uint256 expectedTotal;
    for (uint256 i = 0; i < length; i++) {
      adjustments[i] = new uint256[](uint256(keccak256(abi.encode(seed, i))) % 10);
      for (uint256 j = 0; j < adjustments[i].length; j++) {
        // One entry in two is zero, and one entry in 256 is huge
        uint256 entry = uint256(keccak256(abi.encode(seed, i, j)));
        if (entry % 2 == 0) adjustments[i][j] = entry % 256 == 0 ? (1 << 250) : entry % 0.03e18;
      }
      uint256 value = i < 85 ? (signals / 8 ** i) % 8 : 0;
      if (value != 0 && value <= adjustments[i].length) expectedTotal += adjustments[i][value - 1];
    }
    // The time decay is 0.3 * 0.4^2 = 4.8%, and the priority fee reduction is 0.2 * 0.25 = 5%
    if (isTimeActive) expectedTotal += 0.048e18;
    if (isPFeeActive) expectedTotal += 0.05e18;
    if (expectedTotal > limit) expectedTotal = limit;
    if (_triggerSignals != 0 && (_triggerSignals & activeSignals) == 0) expectedTotal = 0;

    assertEq(
      _quote(_getter, _extraData(limit, adjustments), _AMOUNT, _AMOUNT),
      _AMOUNT - (_AMOUNT * expectedTotal) / 1e18
    );
  }

  function testFuzz_NoAdjustments_EqualsDecayCurve(
    uint256 makingAmount,
    uint256 takingAmount,
    uint256 startTime,
    uint256 timestamp,
    uint256 timeDecayExp,
    uint256 timeDecayAmpFactor,
    uint256 limit,
    uint256 signals
  ) public {
    makingAmount = bound(makingAmount, 1, 100_000 ether);
    takingAmount = bound(takingAmount, 1, 100_000 ether);
    startTime = bound(startTime, 0, _EXPIRATION - 1);
    timestamp = bound(timestamp, 0, _EXPIRATION);
    timeDecayExp = bound(timeDecayExp, 0, 4e18);
    timeDecayAmpFactor = bound(timeDecayAmpFactor, 0, 1e18);
    // The limit does not cap the time decay
    limit = bound(limit, timeDecayAmpFactor, 1e18);
    vm.warp(timestamp);
    _updateSignals(signals);
    _setPFee(1 gwei);

    DecayCurveAmountGetter decayGetter = new DecayCurveAmountGetter(makeAddr('admin'));

    assertEq(
      _quote(
        _getter,
        abi.encode(
          startTime, timeDecayExp, timeDecayAmpFactor, 0, 1, 0, 1e18, 0, _adjustments(0, 0), limit
        ),
        makingAmount,
        takingAmount
      ),
      _quote(
        decayGetter,
        abi.encode(startTime, timeDecayExp, timeDecayAmpFactor),
        makingAmount,
        takingAmount
      )
    );
  }

  /// @dev Returns the adjustments of two signals, each with an entry for the value 1 only.
  function _adjustments(uint256 first, uint256 second)
    internal
    pure
    returns (uint256[][] memory adjustments)
  {
    adjustments = new uint256[][](2);
    adjustments[0] = new uint256[](1);
    adjustments[0][0] = first;
    adjustments[1] = new uint256[](1);
    adjustments[1][0] = second;
  }

  /// @dev Encodes `extraData` with the time decay of the worked example.
  function _extraData(uint256 limit, uint256[][] memory adjustments)
    internal
    view
    returns (bytes memory)
  {
    return abi.encode(
      _START_TIME,
      _TIME_DECAY_EXP,
      _TIME_DECAY_AMP_FACTOR,
      _pFeeCurve.minFee,
      _pFeeCurve.maxFee,
      _pFeeCurve.exp,
      _pFeeCurve.ampFactor,
      _triggerSignals,
      adjustments,
      limit
    );
  }

  /// @dev Sets the gas price to the base fee plus `pFee`.
  function _setPFee(uint256 pFee) internal {
    vm.txGasPrice(block.basefee + pFee);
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
    signed.extension = _buildGetterExtension(extraData);
    signed.order = _buildOrder(signed.extension, _AMOUNT, makingAmount, _EXPIRATION);
    (, signed.r, signed.vs) = _signOrder(signed.order);
  }

  /// @dev Builds an extension that has only the making amount data and the taking amount data.
  function _buildGetterExtension(bytes memory extraData) internal view returns (bytes memory) {
    // Each field has a 32-bit end offset. The making amount data is the field 2, and the taking
    // amount data is the field 3. The fields after them are empty
    uint256 end = extraData.length + 40;
    uint256 offsets = (end - 20) << 64;
    for (uint256 i = 3; i < 8; i++) {
      offsets |= end << (32 * i);
    }
    return abi.encodePacked(offsets, _getter, extraData, _getter);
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
    uint256[][] memory adjustments,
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
