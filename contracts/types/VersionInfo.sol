// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2025.
pragma solidity ^0.8.23;

import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

struct VersionInfo {
    uint256 latest;
    mapping(uint256 majorVersion => uint256) latestByMajor;
    mapping(uint256 minorVersion => uint256) latestByMinor;
    EnumerableSet.UintSet versionsSet;
}
