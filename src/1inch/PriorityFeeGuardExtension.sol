// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {
  KSRoles,
  ManagementBase,
  ManagementRescuable
} from 'ks-common-sc/src/base/ManagementRescuable.sol';
import {CalldataDecoder} from 'ks-common-sc/src/libraries/calldata/CalldataDecoder.sol';
import {
  AmountGetterBase,
  IOrderMixin
} from 'limit-order-protocol/contracts/extensions/AmountGetterBase.sol';
import {
  AmountCalculatorLib
} from 'limit-order-protocol/contracts/libraries/AmountCalculatorLib.sol';

/// @title PriorityFeeGuardExtension
/// @notice Rejects fills where the filler's priority fee exceeds a maker-specified threshold.
/// @dev An abnormally high priority fee signals the filler is racing to exploit a time-sensitive
///      advantage (toxic flow, MEV, front-running). When the threshold is breached
contract PriorityFeeGuardExtension is AmountGetterBase, ManagementRescuable {
  using CalldataDecoder for bytes;

  error TakingAmountNotSupported();

  constructor(address initialAdmin) ManagementBase(0, initialAdmin) {}

  /// @dev Returns 0 if the filler's priority fee exceeds maxPriorityFee, blocking the fill.
  function _getMakingAmount(
    IOrderMixin.Order calldata order,
    bytes calldata,
    /* extension */
    bytes32,
    /* orderHash */
    address,
    /* taker */
    uint256 requestedTakingAmount,
    uint256,
    /* remainingMakingAmount */
    bytes calldata extraData
  ) internal view override returns (uint256) {
    uint256 maxPriorityFee = extraData.decodeUint256(0);

    if ((tx.gasprice >= block.basefee) && (tx.gasprice - block.basefee > maxPriorityFee)) {
      return 0;
    }

    return AmountCalculatorLib.getMakingAmount(
      order.makingAmount, order.takingAmount, requestedTakingAmount
    );
  }

  function _getTakingAmount(
    IOrderMixin.Order calldata,
    bytes calldata,
    bytes32,
    address,
    uint256,
    uint256,
    bytes calldata
  ) internal view override returns (uint256) {
    revert TakingAmountNotSupported();
  }
}
