// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {DecayCurveAmountGetter} from './DecayCurveAmountGetter.sol';
import {CalldataDecoder} from 'ks-common-sc/src/libraries/calldata/CalldataDecoder.sol';
import {IOrderMixin} from 'limit-order-protocol/contracts/extensions/AmountGetterBase.sol';
import {
  AmountCalculatorLib
} from 'limit-order-protocol/contracts/libraries/AmountCalculatorLib.sol';
import {FixedPointMathLib} from 'solady/src/utils/FixedPointMathLib.sol';

/// @title DynamicSignalAmountGetter
/// @notice Amount getter that applies the time decay, the signal adjustments and the priority fee
/// adjustment to the making amount
contract DynamicSignalAmountGetter is DecayCurveAmountGetter {
  using CalldataDecoder for bytes;

  error OnlyExecutor();

  /// @notice Number of bits of each signal value
  uint256 public constant SIGNAL_BITS = 3;
  /// @notice Number of signals in the packed signals
  uint256 public constant MAX_SIGNALS = 85;

  /// @notice The only account that can update the signals
  address public immutable EXECUTOR;

  /**
   * @notice Packed signal values. Signal `i` is the 3-bit value (0 to 7) at bit `3 * i`, and lowers
   * the making amount of each order that uses this getter by `adjustments[i][value]` of that order.
   * @dev The values apply to all fills until the end of the transaction, and a fill does not clear
   * them. All values are 0 in a transaction that does not call `updateSignals` before the fill.
   */
  uint256 public transient signals;

  constructor(address initialAdmin, address executor)
    DecayCurveAmountGetter(initialAdmin)
    checkAddress(executor)
  {
    EXECUTOR = executor;
  }

  /**
   * @notice Replaces all the signal values for the rest of the transaction
   * @param newSignals The packed values of all the signals, 3 bits for each signal
   */
  function updateSignals(uint256 newSignals) external {
    require(msg.sender == EXECUTOR, OnlyExecutor());
    signals = newSignals;
  }

  /**
   * @dev Returns the making amount for the requested taking amount, minus the time decay, the
   * signal adjustments and the priority fee adjustment. `maxTotalReduction` caps the reductions
   * together.
   * @dev `extraData` is `abi.encode(uint256 startTime, uint256 timeDecayExponent,
   * uint256 timeDecayAmplificationFactor, bool timeDecayRequiresSignal, uint256 minPriorityFee,
   * uint256 maxPriorityFee, uint256 priorityFeeExponent, uint256 priorityFeeAmplificationFactor,
   * bool priorityFeeRequiresSignal, uint256[][] adjustments, uint256 maxTotalReduction)`. The
   * priority fees are in wei. The other numbers, except `startTime`, are WAD fractions
   * (1e18 = 100%).
   * @dev If `timeDecayRequiresSignal` is true, the time decay applies only when a signal has an
   * adjustment of more than zero. `priorityFeeRequiresSignal` does the same for the priority fee
   * adjustment.
   */
  function _getMakingAmount(
    IOrderMixin.Order calldata order,
    bytes calldata,
    /* extension */
    bytes32,
    /* orderHash */
    address,
    /* taker */
    uint256 requestedTakingAmount,
    uint256 remainingMakingAmount,
    bytes calldata extraData
  ) internal view override returns (uint256) {
    uint256 makingAmount = AmountCalculatorLib.getMakingAmount(
      order.makingAmount, order.takingAmount, requestedTakingAmount
    );
    uint256 maxTotalReduction = extraData.decodeUint256(10);
    uint256 totalAdjustment = _getTotalAdjustment(extraData, maxTotalReduction);

    // Each reduction is a fraction of the making amount before all the reductions. The adjustments
    // do not depend on the start time.
    uint256 reductionAmount = (makingAmount * totalAdjustment) / WAD;
    if (totalAdjustment != 0 || !extraData.decodeBool(3)) {
      reductionAmount += _getTimeDecayReduction(order, makingAmount, extraData);
    }
    if (totalAdjustment != 0 || !extraData.decodeBool(8)) {
      reductionAmount += _getPriorityFeeReduction(makingAmount, extraData);
    }
    makingAmount -= FixedPointMathLib.min(reductionAmount, (makingAmount * maxTotalReduction) / WAD);

    require(makingAmount <= remainingMakingAmount, TooMuchMakingAmount());
    return makingAmount;
  }

  /// @dev Returns the sum of the adjustments that the signal values select, capped at
  /// `maxTotalAdjustment`. A signal or a value without an entry in `adjustments` has no effect.
  function _getTotalAdjustment(bytes calldata extraData, uint256 maxTotalAdjustment)
    internal
    view
    returns (uint256 totalAdjustment)
  {
    uint256[][] calldata adjustments;
    (uint256 length, uint256 offset) = extraData.decodeLengthOffset(9);
    assembly ('memory-safe') {
      adjustments.length := length
      adjustments.offset := offset
    }

    uint256 packedSignals = signals;
    length = FixedPointMathLib.min(length, MAX_SIGNALS);
    for (uint256 i = 0; i < length; i++) {
      uint256[] calldata signalAdjustments = adjustments[i];
      uint256 value = packedSignals & ((1 << SIGNAL_BITS) - 1);
      packedSignals >>= SIGNAL_BITS;
      if (value < signalAdjustments.length) {
        uint256 adjustment = signalAdjustments[value];
        // `totalAdjustment` stays below the maximum, thus the subtraction and the sum cannot
        // overflow
        if (adjustment >= maxTotalAdjustment - totalAdjustment) return maxTotalAdjustment;
        totalAdjustment += adjustment;
      }
    }
  }

  /// @dev Returns the reduction for the priority fee of the transaction. It increases from zero at
  /// `minPriorityFee` to `priorityFeeAmplificationFactor` at `maxPriorityFee`, and an exponent of
  /// zero disables it.
  function _getPriorityFeeReduction(uint256 makingAmount, bytes calldata extraData)
    internal
    view
    returns (uint256)
  {
    (uint256 minPriorityFee, uint256 maxPriorityFee, uint256 priorityFeeExponent) =
      (extraData.decodeUint256(4), extraData.decodeUint256(5), extraData.decodeUint256(6));
    uint256 priorityFee = FixedPointMathLib.min(
      FixedPointMathLib.zeroFloorSub(tx.gasprice, block.basefee), maxPriorityFee
    );
    if (priorityFeeExponent == 0 || priorityFee <= minPriorityFee) return 0;

    uint256 confidence = ((priorityFee - minPriorityFee) * WAD) / (maxPriorityFee - minPriorityFee);
    return
      _getCurveReduction(makingAmount, confidence, priorityFeeExponent, extraData.decodeUint256(7));
  }
}
