// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundaiton, 2025.
pragma solidity ^0.8.23;

import {IERC20Metadata} from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";

import {ICreditAccountV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditAccountV3.sol";
import {ICreditManagerV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditManagerV3.sol";

import {IDepositSubcompressor} from "../../../interfaces/IDepositSubcompressor.sol";

import {MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";

import {
    MidasDepositGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositGateway.sol";
import {
    MidasDepositVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositVaultPhantomToken.sol";
import {MidasDepositor} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositor.sol";

import {
    IMidasDepositVault
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/external/IMidasDepositVault.sol";
import {
    IMidasDepositGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasDepositGateway.sol";
import {
    MidasPricingMode
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasRedemptionGateway.sol";
import {
    IRedemptionLogger
} from "@gearbox-protocol/integrations-v3/contracts/integrations/common/interfaces/IRedemptionLogger.sol";

import {
    DepositLib,
    DepositOutput,
    DepositableAsset,
    RequestableDeposit,
    ClaimableDeposit,
    PendingDeposit,
    DepositStatus
} from "../../../types/DepositInfo.sol";

import {WAD} from "@gearbox-protocol/core-v3/contracts/libraries/Constants.sol";

interface IMidasDataFeed {
    function getDataInBase18() external view returns (uint256);
}

interface IMidasDepositVaultExt {
    function tokensConfig(address token)
        external
        view
        returns (address dataFeed, uint256 fee, uint256 allowance, bool stable);

    function maxInstantShare() external view returns (uint256);

    function instantFee() external view returns (uint256);
}

uint256 constant FEE_DENOMINATOR = 1e4;

contract MidasDepositSubcompressor is IDepositSubcompressor {
    using DepositLib for PendingDeposit[];

    uint256 public constant version = 3_15;
    bytes32 public constant contractType = "GLOBAL::MIDAS_DP_SC";

    function getDepositableAssets(address, address token) external view returns (DepositableAsset[] memory) {
        address gateway = MidasDepositVaultPhantomToken(token).gateway();

        address mToken = MidasDepositGateway(gateway).mToken();
        address tokenIn = MidasDepositGateway(gateway).tokenIn();
        uint256 expectedDepositDuration = MidasDepositGateway(gateway).expectedDepositDuration();

        DepositableAsset[] memory depositableAssets = new DepositableAsset[](1);

        depositableAssets[0] = DepositableAsset(mToken, token, tokenIn, expectedDepositDuration, 10);

        return depositableAssets;
    }

    function getCurrentDeposits(address creditAccount, address token)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory)
    {
        address gateway = MidasDepositVaultPhantomToken(token).gateway();

        ClaimableDeposit[] memory claimableDeposits = _getClaimableDeposits(creditAccount, gateway, token, true);

        PendingDeposit[] memory pendingDeposits = _getPendingDeposits(creditAccount, gateway, true);

        for (uint256 i = 0; i < pendingDeposits.length; ++i) {
            pendingDeposits[i].depositPhantomToken = token;
        }

        return (claimableDeposits, pendingDeposits);
    }

    function getExternalAccountCurrentDeposits(address account, address token)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory)
    {
        address gateway = MidasDepositVaultPhantomToken(token).gateway();

        ClaimableDeposit[] memory claimableDeposits = _getClaimableDeposits(account, gateway, token, false);
        PendingDeposit[] memory pendingDeposits = _getPendingDeposits(account, gateway, false);

        for (uint256 i = 0; i < pendingDeposits.length; ++i) {
            pendingDeposits[i].depositPhantomToken = token;
        }

        return (claimableDeposits, pendingDeposits);
    }

    function getDepositRequestResult(address creditAccount, address token, address depositToken, uint256 amount)
        external
        view
        returns (RequestableDeposit memory requestableDeposit)
    {
        return _getDepositRequestResult(creditAccount, token, depositToken, amount, new bytes(0));
    }

    function getDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes memory extraData
    ) external view returns (RequestableDeposit memory requestableDeposit) {
        return _getDepositRequestResult(creditAccount, token, depositToken, amount, extraData);
    }

    function _getDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes memory extraData
    ) internal view returns (RequestableDeposit memory requestableDeposit) {
        address gateway = MidasDepositVaultPhantomToken(depositToken).gateway();
        address depositVault = MidasDepositGateway(gateway).midasDepositVault();
        uint256 maxInstantShare = IMidasDepositVaultExt(depositVault).maxInstantShare();

        if (maxInstantShare == 0) {
            return _getDelayedDepositRequestResult(creditAccount, token, depositToken, amount, extraData);
        }

        return _getHybridDepositRequestResult(creditAccount, token, depositToken, amount, maxInstantShare, extraData);
    }

    /// @dev Fully delayed path: vault `maxInstantShare == 0` → `depositRequest` with a single delayed output.
    function _getDelayedDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes memory extraData
    ) internal view returns (RequestableDeposit memory requestableDeposit) {
        address gateway = MidasDepositVaultPhantomToken(depositToken).gateway();

        address gatewayAdapter =
            ICreditManagerV3(ICreditAccountV3(creditAccount).creditManager()).contractToAdapter(gateway);

        address tokenIn = MidasDepositGateway(gateway).tokenIn();

        uint256 mTokenRate = _getMTokenRate(gateway);
        uint256 tokenInRate = _getTokenInRate(gateway, tokenIn);
        if (mTokenRate == 0 || tokenInRate == 0) return requestableDeposit;

        uint256 amountE18 = _convertToBase18(amount, tokenIn);
        uint256 delayedFee = _getDelayedFee(gateway, tokenIn);
        uint256 delayedOutputAmount = _convertFromBase18(
            tokenInRate * _applyFee(amountE18, delayedFee) / mTokenRate, MidasDepositGateway(gateway).mToken()
        );

        requestableDeposit.token = token;
        requestableDeposit.amountIn = amount;
        requestableDeposit.outputs = new DepositOutput[](1);
        requestableDeposit.outputs[0] = DepositOutput(depositToken, true, delayedOutputAmount);

        requestableDeposit.requestCalls = new MultiCall[](1);
        requestableDeposit.requestCalls[0] =
            MultiCall(gatewayAdapter, abi.encodeWithSignature("depositRequest(uint256,bytes)", amount, extraData));

        requestableDeposit.claimableAt = block.timestamp + MidasDepositGateway(gateway).expectedDepositDuration();
    }

    /// @dev Hybrid path: vault allows a non-zero instant share → `depositRequestHybrid` with instant + delayed outputs.
    function _getHybridDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        uint256 maxInstantShare,
        bytes memory extraData
    ) internal view returns (RequestableDeposit memory requestableDeposit) {
        address gateway = MidasDepositVaultPhantomToken(depositToken).gateway();
        address tokenIn = MidasDepositGateway(gateway).tokenIn();
        address mToken = MidasDepositGateway(gateway).mToken();

        {
            uint256 mTokenRate = _getMTokenRate(gateway);
            uint256 tokenInRate = _getTokenInRate(gateway, tokenIn);
            if (mTokenRate == 0 || tokenInRate == 0) return requestableDeposit;

            uint256 amountE18 = _convertToBase18(amount, tokenIn);
            uint256 instantAmountInE18 = amountE18 * maxInstantShare / FEE_DENOMINATOR;

            uint256 delayedAmount = _convertFromBase18(
                tokenInRate * _applyFee(amountE18 - instantAmountInE18, _getDelayedFee(gateway, tokenIn)) / mTokenRate,
                mToken
            );

            requestableDeposit.outputs = new DepositOutput[](2);
            requestableDeposit.outputs[0] = DepositOutput(
                mToken,
                false,
                _convertFromBase18(
                    tokenInRate * _applyFee(instantAmountInE18, _getInstantFee(gateway, tokenIn)) / mTokenRate, mToken
                )
            );
            requestableDeposit.outputs[1] = DepositOutput(depositToken, true, delayedAmount);
        }

        requestableDeposit.token = token;
        requestableDeposit.amountIn = amount;

        address gatewayAdapter =
            ICreditManagerV3(ICreditAccountV3(creditAccount).creditManager()).contractToAdapter(gateway);

        requestableDeposit.requestCalls = new MultiCall[](1);
        requestableDeposit.requestCalls[0] = MultiCall(
            gatewayAdapter,
            abi.encodeWithSignature(
                "depositRequestHybrid(uint256,uint256,uint256,bytes)", amount, maxInstantShare, uint256(0), extraData
            )
        );

        requestableDeposit.claimableAt = block.timestamp + MidasDepositGateway(gateway).expectedDepositDuration();
    }

    function _getPendingDeposits(address account, address gateway, bool isCreditAccount)
        internal
        view
        returns (PendingDeposit[] memory pendingDeposits)
    {
        address tokenIn = MidasDepositGateway(gateway).tokenIn();
        address mToken = MidasDepositGateway(gateway).mToken();
        uint256 expectedDepositDuration = MidasDepositGateway(gateway).expectedDepositDuration();

        address[] memory depositors = isCreditAccount
            ? MidasDepositGateway(gateway).pendingDepositors(account)
            : MidasDepositGateway(gateway).depositors(account);
        uint256 nPending = 0;

        for (uint256 i = 0; i < depositors.length; ++i) {
            if (MidasDepositor(depositors[i]).pendingTokenOutAmount() > 0) nPending++;
        }

        pendingDeposits = new PendingDeposit[](nPending);

        nPending = 0;

        for (uint256 i = 0; i < depositors.length; ++i) {
            address depositor = depositors[i];

            uint256 pendingTokenOutAmount = MidasDepositor(depositor).pendingTokenOutAmount();
            if (pendingTokenOutAmount > 0) {
                pendingDeposits[nPending].token = tokenIn;
                pendingDeposits[nPending].expectedOutputs = new DepositOutput[](1);
                pendingDeposits[nPending].expectedOutputs[0] = DepositOutput(mToken, false, pendingTokenOutAmount);
                pendingDeposits[nPending].claimableAt =
                    MidasDepositor(depositor).depositStartTimestamp() + expectedDepositDuration;
                pendingDeposits[nPending].depositor = depositor;
                pendingDeposits[nPending].extraData = _getDepositExtraData(gateway, depositor);
                nPending++;
            }
        }

        return pendingDeposits;
    }

    function _getClaimableDeposits(address account, address gateway, address depositToken, bool isCreditAccount)
        internal
        view
        returns (ClaimableDeposit[] memory deposits)
    {
        address tokenIn = MidasDepositGateway(gateway).tokenIn();
        address mToken = MidasDepositGateway(gateway).mToken();

        address claimTarget = isCreditAccount
            ? ICreditManagerV3(ICreditAccountV3(account).creditManager()).contractToAdapter(gateway)
            : gateway;

        address[] memory depositors = isCreditAccount
            ? MidasDepositGateway(gateway).pendingDepositors(account)
            : MidasDepositGateway(gateway).depositors(account);
        uint256 claimableCount = 0;

        for (uint256 i = 0; i < depositors.length; ++i) {
            if (MidasDepositor(depositors[i]).claimableTokenOutAmount() > 0) {
                claimableCount++;
            }
        }

        deposits = new ClaimableDeposit[](claimableCount);
        uint256 idx = 0;

        for (uint256 i = 0; i < depositors.length; ++i) {
            address depositor = depositors[i];
            uint256 claimableAmount = MidasDepositor(depositor).claimableTokenOutAmount();
            if (claimableAmount == 0) continue;

            deposits[idx].token = tokenIn;
            deposits[idx].depositPhantomToken = depositToken;
            deposits[idx].depositTokenSpent = claimableAmount;
            deposits[idx].outputs = new DepositOutput[](1);
            deposits[idx].outputs[0] = DepositOutput(mToken, false, claimableAmount);
            deposits[idx].claimCalls = new MultiCall[](1);
            deposits[idx].claimCalls[0] = MultiCall(
                claimTarget, abi.encodeCall(IMidasDepositGateway.withdrawFromDepositor, (depositor, claimableAmount))
            );
            deposits[idx].depositor = depositor;
            deposits[idx].extraData = _getDepositExtraData(gateway, depositor);
            idx++;
        }
    }

    function getDepositStatus(address depositor) external view returns (DepositStatus) {
        if (MidasDepositor(depositor).pendingTokenOutAmount() > 0) return DepositStatus.PENDING;
        if (MidasDepositor(depositor).claimableTokenOutAmount() > 0) return DepositStatus.CLAIMABLE;

        return DepositStatus.CLAIMED;
    }

    function _getDepositExtraData(address gateway, address depositor) internal view returns (bytes memory extraData) {
        address redemptionLogger = IMidasDepositGateway(gateway).redemptionLogger();
        if (redemptionLogger == address(0)) return extraData;
        return IRedemptionLogger(redemptionLogger).redemptionLogs(depositor).extraData;
    }

    function _getMTokenRate(address gateway) internal view returns (uint256) {
        address midasDepositVault = MidasDepositGateway(gateway).midasDepositVault();
        address mTokenDataFeed = IMidasDepositVault(midasDepositVault).mTokenDataFeed();
        try IMidasDataFeed(mTokenDataFeed).getDataInBase18() returns (uint256 rate) {
            return rate;
        } catch {
            return 0;
        }
    }

    function _getTokenInRate(address gateway, address tokenIn) internal view returns (uint256) {
        address midasDepositVault = MidasDepositGateway(gateway).midasDepositVault();
        (address dataFeed,,, bool stable) = IMidasDepositVaultExt(midasDepositVault).tokensConfig(tokenIn);
        if (stable) {
            return WAD;
        } else {
            try IMidasDataFeed(dataFeed).getDataInBase18() returns (uint256 rate) {
                return rate;
            } catch {
                return 0;
            }
        }
    }

    function _convertToBase18(uint256 amount, address token) internal view returns (uint256) {
        uint256 tokenUnit = 10 ** IERC20Metadata(token).decimals();
        return amount * WAD / tokenUnit;
    }

    function _convertFromBase18(uint256 amount, address token) internal view returns (uint256) {
        uint256 tokenUnit = 10 ** IERC20Metadata(token).decimals();
        return amount * tokenUnit / WAD;
    }

    /// @dev Delayed leg fee = payment-token `tokensConfig.fee` only.
    function _getDelayedFee(address gateway, address tokenIn) internal view returns (uint256) {
        address midasDepositVault = MidasDepositGateway(gateway).midasDepositVault();
        (, uint256 fee,,) = IMidasDepositVaultExt(midasDepositVault).tokensConfig(tokenIn);
        return fee;
    }

    /// @dev Instant leg fee = payment-token `tokensConfig.fee` + vault `instantFee`.
    function _getInstantFee(address gateway, address tokenIn) internal view returns (uint256) {
        address midasDepositVault = MidasDepositGateway(gateway).midasDepositVault();
        (, uint256 fee,,) = IMidasDepositVaultExt(midasDepositVault).tokensConfig(tokenIn);
        uint256 feePercent = fee + IMidasDepositVaultExt(midasDepositVault).instantFee();
        if (feePercent > FEE_DENOMINATOR) feePercent = FEE_DENOMINATOR;
        return feePercent;
    }

    function _applyFee(uint256 amount, uint256 feePercent) internal pure returns (uint256) {
        return amount * (FEE_DENOMINATOR - feePercent) / FEE_DENOMINATOR;
    }
}
