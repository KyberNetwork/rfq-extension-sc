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
  /// @notice Bit of `triggerSignals` for the time, which is active after the start time
  uint256 public constant TIME_SIGNAL = 1 << MAX_SIGNALS;
  /// @notice Bit of `triggerSignals` for the priority fee, which is active above the minimum fee
  uint256 public constant PFEE_SIGNAL = 1 << (MAX_SIGNALS + 1);

  /// @notice The only account that can update the signals and fill the orders that use this getter
  address public immutable EXECUTOR;

  /**
   * @notice Packed signal values. Signal `i` is the 3-bit value (0 to 7) at bit `3 * i`. The value
   * 0 means that the signal is not active. Each other value selects `adjustments[i][value - 1]` of
   * each order that uses this getter.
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
   * @dev `extraData` is `abi.encode(uint256 startTime, uint256 timeDecayExp,
   * uint256 timeDecayAmpFactor, uint256 minPFee, uint256 maxPFee, uint256 pFeeExp,
   * uint256 pFeeAmpFactor, uint256 triggerSignals, uint256[][] adjustments,
   * uint256 maxTotalReduction)`. The priority fees (`pFee`) are in wei. The exponents, the factors,
   * the adjustments and the maximum are WAD fractions (1e18 = 100%).
   * @dev `adjustments[i]` has no entry for the value 0. Its first entry is for the value 1.
   * @dev `triggerSignals` is a bit mask. Bit `i` is for signal `i`, and `TIME_SIGNAL` and
   * `PFEE_SIGNAL` are for the time and the priority fee. All the reductions apply when at least one
   * of these signals is active, and no reduction applies when none is active. If the mask is 0, the
   * reductions always apply.
   */
  function _getMakingAmount(
    IOrderMixin.Order calldata order,
    bytes calldata,
    /* extension */
    bytes32,
    /* orderHash */
    address taker,
    uint256 requestedTakingAmount,
    uint256 remainingMakingAmount,
    bytes calldata extraData
  ) internal view override returns (uint256) {
    require(taker == EXECUTOR, OnlyExecutor());

    uint256 makingAmount = AmountCalculatorLib.getMakingAmount(
      order.makingAmount, order.takingAmount, requestedTakingAmount
    );
    if (_isTriggered(extraData)) {
      uint256 maxTotalReduction = extraData.decodeUint256(9);
      // Each reduction is a fraction of the making amount before all the reductions
      uint256 reductionAmount =
        (makingAmount * _getTotalAdjustment(extraData, maxTotalReduction)) / WAD;
      reductionAmount += _getTimeDecayReduction(order, makingAmount, extraData);
      reductionAmount += _getPFeeReduction(makingAmount, extraData);
      makingAmount -= FixedPointMathLib.min(
        reductionAmount, (makingAmount * maxTotalReduction) / WAD
      );
    }

    require(makingAmount <= remainingMakingAmount, TooMuchMakingAmount());
    return makingAmount;
  }

  /// @dev Returns true if at least one of the signals in `triggerSignals` is active, or if
  /// `triggerSignals` is 0.
  function _isTriggered(bytes calldata extraData) internal view returns (bool) {
    (uint256 startTime, uint256 minPFee, uint256 triggerSignals) =
      (extraData.decodeUint256(0), extraData.decodeUint256(3), extraData.decodeUint256(7));
    if (triggerSignals == 0) return true;
    if ((triggerSignals & TIME_SIGNAL) != 0 && block.timestamp > startTime) return true;
    if ((triggerSignals & PFEE_SIGNAL) != 0 && _getPFee() > minPFee) return true;

    // A signal is active when its value is not 0, with or without an entry in `adjustments`
    uint256 packedSignals = signals;
    triggerSignals &= (1 << MAX_SIGNALS) - 1;
    while (triggerSignals != 0) {
      if ((triggerSignals & 1) != 0 && (packedSignals & ((1 << SIGNAL_BITS) - 1)) != 0) {
        return true;
      }
      triggerSignals >>= 1;
      packedSignals >>= SIGNAL_BITS;
    }
    return false;
  }

  /// @dev Returns the sum of the adjustments that the signal values select, capped at
  /// `maxTotalAdjustment`. The value 0, and a signal or a value without an entry in `adjustments`,
  /// have no effect.
  function _getTotalAdjustment(bytes calldata extraData, uint256 maxTotalAdjustment)
    internal
    view
    returns (uint256 totalAdjustment)
  {
    uint256[][] calldata adjustments;
    (uint256 length, uint256 offset) = extraData.decodeLengthOffset(8);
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
      if (value != 0 && value <= signalAdjustments.length) {
        totalAdjustment += signalAdjustments[value - 1];
        if (totalAdjustment >= maxTotalAdjustment) return maxTotalAdjustment;
      }
    }
  }

  /// @dev Returns the reduction for the priority fee of the transaction. It increases from zero at
  /// `minPFee` to `pFeeAmpFactor` at `maxPFee`, and an exponent of zero disables it.
  function _getPFeeReduction(uint256 makingAmount, bytes calldata extraData)
    internal
    view
    returns (uint256)
  {
    (uint256 minPFee, uint256 maxPFee, uint256 pFeeExp) =
      (extraData.decodeUint256(3), extraData.decodeUint256(4), extraData.decodeUint256(5));
    uint256 pFee = FixedPointMathLib.min(_getPFee(), maxPFee);
    if (pFeeExp == 0 || pFee <= minPFee) return 0;

    uint256 confidence = ((pFee - minPFee) * WAD) / (maxPFee - minPFee);
    return _getCurveReduction(makingAmount, confidence, pFeeExp, extraData.decodeUint256(6));
  }

  /// @dev Returns the priority fee for each unit of gas of the transaction.
  function _getPFee() internal view returns (uint256) {
    return FixedPointMathLib.zeroFloorSub(tx.gasprice, block.basefee);
  }
}
