// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {BaseTest} from './Base.t.sol';
import {IOrderMixin} from 'limit-order-protocol/contracts/interfaces/IOrderMixin.sol';
import {TakerTraits} from 'limit-order-protocol/contracts/libraries/TakerTraitsLib.sol';
import {DecayCurveAmountGetter} from 'src/1inch/DecayCurveAmountGetter.sol';
import {PriorityFeeGuardExtension} from 'src/1inch/PriorityFeeGuardExtension.sol';

contract PriorityFeeGuardExtensionTest is BaseTest {
  PriorityFeeGuardExtension internal _guard;

  function setUp() public override {
    super.setUp();
    _guard = new PriorityFeeGuardExtension(makeAddr('admin'));
    _amountGetter = DecayCurveAmountGetter(address(_guard));
    vm.label(address(_guard), 'PriorityFeeGuardExtension');
  }

  function testConcrete_FillSucceeds_PriorityFeeAtThreshold() public {
    uint256 baseFee = 10 gwei;
    uint256 maxPriorityFee = 2 gwei;
    vm.fee(baseFee);
    vm.txGasPrice(baseFee + maxPriorityFee);

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(maxPriorityFee), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, 100 ether, 100 ether, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    (uint256 makingAmountFilled, uint256 takingAmountFilled,) =
      _limitOrder.fillOrderArgs(order, r, vs, 100 ether, takerTraits, extension);

    assertEq(makingAmountFilled, 100 ether);
    assertEq(takingAmountFilled, 100 ether);
  }

  function testConcrete_FillReverts_PriorityFeeExceedsThreshold() public {
    uint256 baseFee = 10 gwei;
    uint256 maxPriorityFee = 2 gwei;
    vm.fee(baseFee);
    vm.txGasPrice(baseFee + maxPriorityFee + 1);

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(maxPriorityFee), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, 100 ether, 100 ether, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    vm.expectRevert();
    _limitOrder.fillOrderArgs(order, r, vs, 100 ether, takerTraits, extension);
  }

  function testConcrete_FillSucceeds_GasPriceBelowBaseFee() public {
    uint256 baseFee = 10 gwei;
    vm.fee(baseFee);
    vm.txGasPrice(baseFee - 1);

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(uint256(0)), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, 100 ether, 100 ether, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    (uint256 makingAmountFilled,,) =
      _limitOrder.fillOrderArgs(order, r, vs, 100 ether, takerTraits, extension);

    assertEq(makingAmountFilled, 100 ether);
  }

  function testConcrete_ZeroThreshold_BlocksAnyPriorityFee() public {
    uint256 baseFee = 10 gwei;
    vm.fee(baseFee);
    vm.txGasPrice(baseFee + 1); // 1 wei tip

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(uint256(0)), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, 100 ether, 100 ether, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    vm.expectRevert();
    _limitOrder.fillOrderArgs(order, r, vs, 100 ether, takerTraits, extension);
  }

  function testConcrete_ZeroThreshold_AllowsZeroPriorityFee() public {
    uint256 baseFee = 10 gwei;
    vm.fee(baseFee);
    vm.txGasPrice(baseFee);

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(uint256(0)), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, 100 ether, 100 ether, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    (uint256 makingAmountFilled,,) =
      _limitOrder.fillOrderArgs(order, r, vs, 100 ether, takerTraits, extension);

    assertEq(makingAmountFilled, 100 ether);
  }

  function testRevert_TakingAmount_NotSupported() public {
    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension('', abi.encode(uint256(0)));
    IOrderMixin.Order memory order =
      _buildOrder(extension, 10_000, 10_000, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);
    uint256 makeFlag = 1 << 255;
    assembly {
      takerTraits := or(takerTraits, makeFlag)
    }

    vm.prank(_taker);
    vm.expectRevert(
      abi.encodeWithSelector(PriorityFeeGuardExtension.TakingAmountNotSupported.selector)
    );
    _limitOrder.fillOrderArgs(order, r, vs, 10_000, takerTraits, extension);
  }

  function testRescue() public {
    deal(address(_token0), address(_guard), 100 ether);
    address[] memory tokens = new address[](1);
    tokens[0] = address(_token0);
    uint256[] memory amounts = new uint256[](1);
    amounts[0] = 100 ether;

    vm.prank(makeAddr('admin'));
    _guard.rescueERC20s(tokens, amounts, makeAddr('rescuer'));
    assertEq(_token0.balanceOf(makeAddr('rescuer')), 100 ether);

    deal(address(_token0), address(_guard), 100 ether);
    vm.prank(makeAddr('random'));
    vm.expectRevert();
    _guard.rescueERC20s(tokens, amounts, makeAddr('random'));
  }

  function testFuzz_FillSucceeds_WhenPriorityFeeWithinThreshold(
    uint64 baseFee,
    uint64 priorityFee,
    uint64 maxPriorityFee,
    uint256 takingAmount,
    uint256 makingAmount
  ) public {
    vm.assume(priorityFee <= maxPriorityFee);
    vm.assume(uint256(baseFee) + uint256(priorityFee) <= type(uint64).max);
    takingAmount = bound(takingAmount, 1 ether, 100_000 ether);
    makingAmount = bound(makingAmount, 1 ether, 100_000 ether);

    vm.fee(baseFee);
    vm.txGasPrice(uint256(baseFee) + uint256(priorityFee));

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(uint256(maxPriorityFee)), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, takingAmount, makingAmount, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    (uint256 makingAmountFilled, uint256 takingAmountFilled,) =
      _limitOrder.fillOrderArgs(order, r, vs, takingAmount, takerTraits, extension);

    assertEq(takingAmountFilled, takingAmount);
    assertEq(makingAmountFilled, makingAmount);
  }

  function testFuzz_FillReverts_WhenPriorityFeeExceedsThreshold(
    uint64 baseFee,
    uint64 priorityFee,
    uint64 maxPriorityFee,
    uint256 takingAmount,
    uint256 makingAmount
  ) public {
    vm.assume(uint256(priorityFee) > uint256(maxPriorityFee));
    vm.assume(uint256(baseFee) + uint256(priorityFee) <= type(uint64).max);
    takingAmount = bound(takingAmount, 1 ether, 100_000 ether);
    makingAmount = bound(makingAmount, 1 ether, 100_000 ether);

    vm.fee(baseFee);
    vm.txGasPrice(uint256(baseFee) + uint256(priorityFee));

    _flags = [_HAS_EXTENSION_FLAG];
    bytes memory extension = _buildExtension(abi.encode(uint256(maxPriorityFee)), '');
    IOrderMixin.Order memory order =
      _buildOrder(extension, takingAmount, makingAmount, block.timestamp + 1 days);
    (, bytes32 r, bytes32 vs) = _signOrder(order);
    TakerTraits takerTraits = _buildTakerTraits(extension.length);

    vm.prank(_taker);
    vm.expectRevert();
    _limitOrder.fillOrderArgs(order, r, vs, takingAmount, takerTraits, extension);
  }
}
