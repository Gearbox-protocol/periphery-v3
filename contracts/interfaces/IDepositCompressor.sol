// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2025.
pragma solidity ^0.8.23;

import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";
import {
    DepositableAsset,
    RequestableDeposit,
    ClaimableDeposit,
    PendingDeposit,
    DepositStatus
} from "../types/DepositInfo.sol";

interface IDepositCompressor is IVersion {
    function getDepositableAssets(address creditManager) external view returns (DepositableAsset[] memory);

    function getCurrentDeposits(address creditAccount)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory);

    function getExternalAccountCurrentDeposits(address depositToken, address account)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory);

    function getExternalAccountCurrentDeposits(address[] memory depositTokens, address account)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory);

    function getDepositRequestResult(address creditAccount, address token, uint256 amount)
        external
        view
        returns (RequestableDeposit memory);

    function getDepositRequestResult(address creditAccount, address token, address depositToken, uint256 amount)
        external
        view
        returns (RequestableDeposit memory);

    function getDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes calldata extraData
    ) external view returns (RequestableDeposit memory);

    function getDepositStatus(address depositor) external view returns (DepositStatus);

    function getDepositStatus(address[] memory depositors) external view returns (DepositStatus[] memory);
}
