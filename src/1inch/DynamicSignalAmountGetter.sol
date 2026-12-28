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
/// @notice Amount getter that applies the time decay and signal adjustments to the making amount
contract DynamicSignalAmountGetter is DecayCurveAmountGetter {
  using CalldataDecoder for bytes;

  error OnlyExecutor();

  /// @notice The only account that can update the signals
  address public immutable EXECUTOR;

  /**
   * @notice Bit mask of the active signals. A set bit `i` lowers the making amount of each order
   * that uses this getter by `adjustments[i]` of that order.
   * @dev The mask applies to all fills until the end of the transaction, and a fill does not clear
   * it. It is zero in a transaction that does not call `updateSignals` before the fill.
   */
  uint256 public transient signals;

  constructor(address initialAdmin, address executor)
    DecayCurveAmountGetter(initialAdmin)
    checkAddress(executor)
  {
    EXECUTOR = executor;
  }

  /**
   * @notice Replaces the bit mask of the active signals for the rest of the transaction
   * @param newSignals The full new mask. A set bit lowers the making amount.
   */
  function updateSignals(uint256 newSignals) external {
    require(msg.sender == EXECUTOR, OnlyExecutor());
    signals = newSignals;
  }

  /**
   * @dev Returns the making amount for the requested taking amount, minus the time decay and the
   * adjustments of the active signals. `maxTotalReduction` caps the two reductions together.
   * @dev `extraData` is `abi.encode(uint256 startTime, uint256 exponent,
   * uint256 amplificationFactor, uint256 maxTotalReduction, bool decayRequiresSignal,
   * uint256[] adjustments)`. `adjustments` and `maxTotalReduction` are WAD fractions (1e18 = 100%).
   * @dev If `decayRequiresSignal` is true, the time decay applies only when a signal with an entry
   * in `adjustments` is active. An entry of zero is sufficient.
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
    (uint256 startTime, uint256 exponent, uint256 amplificationFactor, uint256 maxTotalReduction) = (
      extraData.decodeUint256(0),
      extraData.decodeUint256(1),
      extraData.decodeUint256(2),
      extraData.decodeUint256(3)
    );

    uint256 makingAmount = AmountCalculatorLib.getMakingAmount(
      order.makingAmount, order.takingAmount, requestedTakingAmount
    );
    uint256[] calldata adjustments = extraData.decodeUint256Array(5);
    uint256 activeSignals = signals;
    // Bits at or above the array length have no effect
    if (adjustments.length < 256) activeSignals &= (1 << adjustments.length) - 1;

    // Both reductions are fractions of the making amount before the decay. The adjustment does not
    // depend on the start time.
    uint256 reductionAmount =
      (makingAmount * _getTotalAdjustment(adjustments, activeSignals, maxTotalReduction)) / WAD;
    if (activeSignals != 0 || !extraData.decodeBool(4)) {
      reductionAmount += _getDecayReduction(
        order, makingAmount, startTime, exponent, amplificationFactor
      );
    }
    makingAmount -= FixedPointMathLib.min(reductionAmount, (makingAmount * maxTotalReduction) / WAD);

    require(makingAmount <= remainingMakingAmount, TooMuchMakingAmount());
    return makingAmount;
  }

  /// @dev Returns the sum of the adjustments of the active signals, capped at `maxTotalAdjustment`.
  /// Each bit of `activeSignals` must have an entry in `adjustments`.
  function _getTotalAdjustment(
    uint256[] calldata adjustments,
    uint256 activeSignals,
    uint256 maxTotalAdjustment
  ) internal pure returns (uint256 totalAdjustment) {
    for (uint256 i = 0; activeSignals != 0; i++) {
      if (activeSignals & 1 != 0) {
        uint256 adjustment = adjustments[i];
        // `totalAdjustment` stays below the maximum, thus the subtraction and the sum cannot overflow
        if (adjustment >= maxTotalAdjustment - totalAdjustment) return maxTotalAdjustment;
        totalAdjustment += adjustment;
      }
      activeSignals >>= 1;
    }
  }
}
