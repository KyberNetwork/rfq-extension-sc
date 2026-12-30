// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import 'ks-common-sc/script/Base.s.sol';
import 'src/1inch/DynamicSignalAmountGetter.sol';

contract DeployDynamicSignalScript is BaseScript {
  string salt = '261224';

  /**
   * @notice Deploys the DynamicSignalAmountGetter contract to the specified chains
   * @dev Each chain must support transient storage.
   * @dev Usage:
   * forge script DeployDynamicSignalScript \
   *   --sig "run(string[])" \
   *   "[1,137,8453]" \
   *   --broadcast
   * @param chainIds The chain ids or RPC aliases to deploy to
   */
  function run(string[] memory chainIds) public multiChain(chainIds) {
    if (bytes(salt).length == 0) {
      revert('salt is required');
    }

    address admin = _readAddressByChainId('admin', vm.getChainId());
    address executor = _readAddressByChainId('executor', vm.getChainId());
    string memory contractSalt = string.concat('DynamicSignalAmountGetter_', salt);
    bytes memory creationCode =
      abi.encodePacked(type(DynamicSignalAmountGetter).creationCode, abi.encode(admin, executor));

    address dynamicSignalAmountGetter =
      _create3Deploy(keccak256(abi.encodePacked(contractSalt)), creationCode);

    _writeAddress('dynamic-signal', dynamicSignalAmountGetter);
  }
}
