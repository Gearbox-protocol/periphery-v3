// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import {Test} from "forge-std/Test.sol";

import {CreditSuiteCompressor} from "../../compressors/CreditSuiteCompressor.sol";
import {BaseParams} from "../../types/BaseState.sol";

contract CreditSuiteCompressorUnitTest is Test {
    function test_getCreditFacadeState_withoutDegenNFT_returnsEmptyParams() public {
        CreditSuiteCompressor compressor = new CreditSuiteCompressor(address(0));
        BaseParams memory params = compressor.getCreditFacadeState(address(this)).degenNFTParams;
        assertEq(params.addr, address(0));
        assertEq(params.version, 0);
        assertEq(params.contractType, bytes32(0));
        assertEq(params.serializedParams.length, 0);
    }

    // Facade getters used by getCreditFacadeState.
    address public constant degenNFT = address(0);
    address public constant botList = address(0);
    bool public constant expirable = false;
    uint40 public constant expirationDate = 0;
    uint8 public constant maxDebtPerBlockMultiplier = 0;
    uint256 public constant forbiddenTokenMask = 0;
    bool public constant paused = false;

    function debtLimits() external pure returns (uint128, uint128) {
        return (0, 0);
    }
}
