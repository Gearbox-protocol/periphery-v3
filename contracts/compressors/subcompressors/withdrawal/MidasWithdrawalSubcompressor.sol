// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundaiton, 2025.
pragma solidity ^0.8.23;

import {IERC20Metadata} from "@openzeppelin/contracts/interfaces/IERC20Metadata.sol";

import {ICreditAccountV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditAccountV3.sol";
import {ICreditManagerV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditManagerV3.sol";

import {IWithdrawalSubcompressor} from "../../../interfaces/IWithdrawalSubcompressor.sol";

import {MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";

import {
    MidasRedemptionGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionGateway.sol";
import {
    MidasRedemptionVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionVaultPhantomToken.sol";
import {MidasRedeemer} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedeemer.sol";

import {
    IMidasRedemptionVault
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/external/IMidasRedemptionVault.sol";
import {
    IMidasRedemptionGateway,
    MidasPricingMode
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasRedemptionGateway.sol";
import {
    IRedemptionLogger
} from "@gearbox-protocol/integrations-v3/contracts/integrations/common/interfaces/IRedemptionLogger.sol";

import {
    WithdrawalLib,
    WithdrawalOutput,
    WithdrawableAsset,
    RequestableWithdrawal,
    ClaimableWithdrawal,
    PendingWithdrawal,
    WithdrawalStatus
} from "../../../types/WithdrawalInfo.sol";

import {WAD} from "@gearbox-protocol/core-v3/contracts/libraries/Constants.sol";

interface IMidasDataFeed {
    function getDataInBase18() external view returns (uint256);
}

interface IMidasRedemptionVaultExt {
    function tokensConfig(address token)
        external
        view
        returns (address dataFeed, uint256 fee, uint256 allowance, bool stable);

    function maxInstantShare() external view returns (uint256);

    function instantFee() external view returns (uint256);
}

uint256 constant FEE_DENOMINATOR = 1e4;

contract MidasWithdrawalSubcompressor is IWithdrawalSubcompressor {
    using WithdrawalLib for PendingWithdrawal[];

    uint256 public constant version = 3_15;
    bytes32 public constant contractType = "GLOBAL::MIDAS_WD_SC";

    function getWithdrawableAssets(address, address token) external view returns (WithdrawableAsset[] memory) {
        address gateway = MidasRedemptionVaultPhantomToken(token).gateway();

        address asset = MidasRedemptionVaultPhantomToken(token).underlying();

        address mToken = MidasRedemptionGateway(gateway).mToken();
        uint256 expectedRedemptionDuration = MidasRedemptionGateway(gateway).expectedRedemptionDuration();

        WithdrawableAsset[] memory withdrawableAssets = new WithdrawableAsset[](1);

        withdrawableAssets[0] = WithdrawableAsset(mToken, token, asset, expectedRedemptionDuration, 10);

        return withdrawableAssets;
    }

    function getCurrentWithdrawals(address creditAccount, address token)
        external
        view
        returns (ClaimableWithdrawal[] memory, PendingWithdrawal[] memory)
    {
        address gateway = MidasRedemptionVaultPhantomToken(token).gateway();

        ClaimableWithdrawal[] memory claimableWithdrawals =
            _getClaimableWithdrawals(creditAccount, gateway, token, true);

        PendingWithdrawal[] memory pendingWithdrawals = _getPendingWithdrawals(creditAccount, gateway, true);

        for (uint256 i = 0; i < pendingWithdrawals.length; ++i) {
            pendingWithdrawals[i].withdrawalPhantomToken = token;
        }

        return (claimableWithdrawals, pendingWithdrawals);
    }

    function getExternalAccountCurrentWithdrawals(address account, address token)
        external
        view
        returns (ClaimableWithdrawal[] memory, PendingWithdrawal[] memory)
    {
        address gateway = MidasRedemptionVaultPhantomToken(token).gateway();

        ClaimableWithdrawal[] memory claimableWithdrawals = _getClaimableWithdrawals(account, gateway, token, false);
        PendingWithdrawal[] memory pendingWithdrawals = _getPendingWithdrawals(account, gateway, false);

        for (uint256 i = 0; i < pendingWithdrawals.length; ++i) {
            pendingWithdrawals[i].withdrawalPhantomToken = token;
        }

        return (claimableWithdrawals, pendingWithdrawals);
    }

    function getWithdrawalRequestResult(address creditAccount, address token, address withdrawalToken, uint256 amount)
        external
        view
        returns (RequestableWithdrawal memory requestableWithdrawal)
    {
        return _getWithdrawalRequestResult(creditAccount, token, withdrawalToken, amount, new bytes(0));
    }

    function getWithdrawalRequestResult(
        address creditAccount,
        address token,
        address withdrawalToken,
        uint256 amount,
        bytes memory extraData
    ) external view returns (RequestableWithdrawal memory requestableWithdrawal) {
        return _getWithdrawalRequestResult(creditAccount, token, withdrawalToken, amount, extraData);
    }

    function _getWithdrawalRequestResult(
        address creditAccount,
        address token,
        address withdrawalToken,
        uint256 amount,
        bytes memory extraData
    ) internal view returns (RequestableWithdrawal memory requestableWithdrawal) {
        address gateway = MidasRedemptionVaultPhantomToken(withdrawalToken).gateway();
        address redemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        uint256 maxInstantShare = IMidasRedemptionVaultExt(redemptionVault).maxInstantShare();

        if (maxInstantShare == 0) {
            return _getDelayedWithdrawalRequestResult(creditAccount, token, withdrawalToken, amount, extraData);
        }

        return
            _getHybridWithdrawalRequestResult(creditAccount, token, withdrawalToken, amount, maxInstantShare, extraData);
    }

    /// @dev Fully delayed path: vault `maxInstantShare == 0` → `redeemRequest` with a single delayed output.
    function _getDelayedWithdrawalRequestResult(
        address creditAccount,
        address token,
        address withdrawalToken,
        uint256 amount,
        bytes memory extraData
    ) internal view returns (RequestableWithdrawal memory requestableWithdrawal) {
        address gateway = MidasRedemptionVaultPhantomToken(withdrawalToken).gateway();

        address gatewayAdapter =
            ICreditManagerV3(ICreditAccountV3(creditAccount).creditManager()).contractToAdapter(gateway);

        address quoteToken = MidasRedemptionGateway(gateway).quoteToken();

        uint256 mTokenRate = _getMTokenRate(gateway);
        uint256 tokenOutRate = _getTokenOutRate(gateway, quoteToken);
        if (mTokenRate == 0 || tokenOutRate == 0) return requestableWithdrawal;

        uint256 delayedFee = _getDelayedFee(gateway, quoteToken);
        uint256 delayedOutputAmount =
            _convertToDecimals(mTokenRate * _applyFee(amount, delayedFee) / tokenOutRate, quoteToken);

        requestableWithdrawal.token = token;
        requestableWithdrawal.amountIn = amount;
        requestableWithdrawal.outputs = new WithdrawalOutput[](1);
        requestableWithdrawal.outputs[0] = WithdrawalOutput(withdrawalToken, true, delayedOutputAmount);

        requestableWithdrawal.requestCalls = new MultiCall[](1);

        requestableWithdrawal.requestCalls[0] =
            MultiCall(gatewayAdapter, abi.encodeWithSignature("redeemRequest(uint256,bytes)", amount, extraData));

        requestableWithdrawal.claimableAt =
            block.timestamp + MidasRedemptionGateway(gateway).expectedRedemptionDuration();
    }

    /// @dev Hybrid path: vault allows a non-zero instant share → `redeemRequestHybrid` with instant + delayed outputs.
    function _getHybridWithdrawalRequestResult(
        address creditAccount,
        address token,
        address withdrawalToken,
        uint256 amount,
        uint256 maxInstantShare,
        bytes memory extraData
    ) internal view returns (RequestableWithdrawal memory requestableWithdrawal) {
        address gateway = MidasRedemptionVaultPhantomToken(withdrawalToken).gateway();
        address quoteToken = MidasRedemptionGateway(gateway).quoteToken();

        {
            uint256 mTokenRate = _getMTokenRate(gateway);
            uint256 tokenOutRate = _getTokenOutRate(gateway, quoteToken);
            if (mTokenRate == 0 || tokenOutRate == 0) return requestableWithdrawal;

            uint256 instantAmountIn = amount * maxInstantShare / FEE_DENOMINATOR;

            uint256 delayedAmount = _convertToDecimals(
                mTokenRate * _applyFee(amount - instantAmountIn, _getDelayedFee(gateway, quoteToken)) / tokenOutRate,
                quoteToken
            );

            // In `Average` mode hybrid pending is excluded from phantom collateral, so the delayed leg is reported
            // as the eventual quote-token claim rather than as phantom-token collateral.
            address delayedOutputToken = MidasRedemptionGateway(gateway).pricingMode() == MidasPricingMode.Average
                ? quoteToken
                : withdrawalToken;

            requestableWithdrawal.outputs = new WithdrawalOutput[](2);
            requestableWithdrawal.outputs[0] = WithdrawalOutput(
                quoteToken,
                false,
                _convertToDecimals(
                    mTokenRate * _applyFee(instantAmountIn, _getInstantFee(gateway, quoteToken)) / tokenOutRate,
                    quoteToken
                )
            );
            requestableWithdrawal.outputs[1] = WithdrawalOutput(delayedOutputToken, true, delayedAmount);
        }

        requestableWithdrawal.token = token;
        requestableWithdrawal.amountIn = amount;

        address gatewayAdapter =
            ICreditManagerV3(ICreditAccountV3(creditAccount).creditManager()).contractToAdapter(gateway);

        requestableWithdrawal.requestCalls = new MultiCall[](1);

        requestableWithdrawal.requestCalls[0] = MultiCall(
            gatewayAdapter,
            abi.encodeWithSignature(
                "redeemRequestHybrid(uint256,uint256,uint256,bytes)", amount, maxInstantShare, uint256(0), extraData
            )
        );

        requestableWithdrawal.claimableAt =
            block.timestamp + MidasRedemptionGateway(gateway).expectedRedemptionDuration();
    }

    /// @dev Uses each redeemer's own `pendingTokenOutAmount()`, so hybrid pending in `Average` mode is still listed
    ///      even though it is excluded from the phantom token balance.
    function _getPendingWithdrawals(address account, address gateway, bool isCreditAccount)
        internal
        view
        returns (PendingWithdrawal[] memory pendingWithdrawals)
    {
        address mToken = MidasRedemptionGateway(gateway).mToken();
        address quoteToken = MidasRedemptionGateway(gateway).quoteToken();
        uint256 expectedRedemptionDuration = MidasRedemptionGateway(gateway).expectedRedemptionDuration();

        address[] memory redeemers = isCreditAccount
            ? MidasRedemptionGateway(gateway).pendingRedeemers(account)
            : MidasRedemptionGateway(gateway).redeemers(account);
        uint256 nPending = 0;

        for (uint256 i = 0; i < redeemers.length; ++i) {
            if (MidasRedeemer(redeemers[i]).pendingTokenOutAmount() > 0) nPending++;
        }

        pendingWithdrawals = new PendingWithdrawal[](nPending);

        nPending = 0;

        for (uint256 i = 0; i < redeemers.length; ++i) {
            address redeemer = redeemers[i];

            uint256 pendingTokenOutAmount = MidasRedeemer(redeemer).pendingTokenOutAmount();
            if (pendingTokenOutAmount > 0) {
                pendingWithdrawals[nPending].token = mToken;
                pendingWithdrawals[nPending].expectedOutputs = new WithdrawalOutput[](1);
                pendingWithdrawals[nPending].expectedOutputs[0] =
                    WithdrawalOutput(quoteToken, false, pendingTokenOutAmount);
                pendingWithdrawals[nPending].claimableAt =
                    MidasRedeemer(redeemer).redemptionStartTimestamp() + expectedRedemptionDuration;
                pendingWithdrawals[nPending].redeemer = redeemer;
                pendingWithdrawals[nPending].extraData = _getRedemptionExtraData(gateway, redeemer);
                nPending++;
            }
        }

        return pendingWithdrawals;
    }

    function _getClaimableWithdrawals(address account, address gateway, address withdrawalToken, bool isCreditAccount)
        internal
        view
        returns (ClaimableWithdrawal[] memory withdrawals)
    {
        address mToken = MidasRedemptionGateway(gateway).mToken();
        address quoteToken = MidasRedemptionGateway(gateway).quoteToken();

        address claimTarget = isCreditAccount
            ? ICreditManagerV3(ICreditAccountV3(account).creditManager()).contractToAdapter(gateway)
            : gateway;

        address[] memory redeemers = isCreditAccount
            ? MidasRedemptionGateway(gateway).pendingRedeemers(account)
            : MidasRedemptionGateway(gateway).redeemers(account);
        uint256 claimableCount = 0;

        for (uint256 i = 0; i < redeemers.length; ++i) {
            if (MidasRedeemer(redeemers[i]).claimableTokenOutAmount() > 0) {
                claimableCount++;
            }
        }

        withdrawals = new ClaimableWithdrawal[](claimableCount);
        uint256 idx = 0;

        for (uint256 i = 0; i < redeemers.length; ++i) {
            address redeemer = redeemers[i];
            uint256 claimableAmount = MidasRedeemer(redeemer).claimableTokenOutAmount();
            if (claimableAmount == 0) continue;

            withdrawals[idx].token = mToken;
            withdrawals[idx].withdrawalPhantomToken = withdrawalToken;
            withdrawals[idx].withdrawalTokenSpent = claimableAmount;
            withdrawals[idx].outputs = new WithdrawalOutput[](1);
            withdrawals[idx].outputs[0] = WithdrawalOutput(quoteToken, false, claimableAmount);
            withdrawals[idx].claimCalls = new MultiCall[](1);
            withdrawals[idx].claimCalls[0] = MultiCall(
                claimTarget, abi.encodeCall(IMidasRedemptionGateway.withdrawFromRedeemer, (redeemer, claimableAmount))
            );
            withdrawals[idx].redeemer = redeemer;
            withdrawals[idx].extraData = _getRedemptionExtraData(gateway, redeemer);
            idx++;
        }
    }

    function getWithdrawalStatus(address redeemer) external view returns (WithdrawalStatus) {
        if (MidasRedeemer(redeemer).pendingTokenOutAmount() > 0) return WithdrawalStatus.PENDING;
        if (MidasRedeemer(redeemer).claimableTokenOutAmount() > 0) return WithdrawalStatus.CLAIMABLE;

        return WithdrawalStatus.CLAIMED;
    }

    function _getRedemptionExtraData(address gateway, address redeemer) internal view returns (bytes memory extraData) {
        address redemptionLogger = IMidasRedemptionGateway(gateway).redemptionLogger();
        if (redemptionLogger == address(0)) return extraData;
        return IRedemptionLogger(redemptionLogger).redemptionLogs(redeemer).extraData;
    }

    function _getMTokenRate(address gateway) internal view returns (uint256) {
        address midasRedemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        address mTokenDataFeed = IMidasRedemptionVault(midasRedemptionVault).mTokenDataFeed();
        try IMidasDataFeed(mTokenDataFeed).getDataInBase18() returns (uint256 rate) {
            return rate;
        } catch {
            return 0;
        }
    }

    function _getTokenOutRate(address gateway, address quoteToken) internal view returns (uint256) {
        address midasRedemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        (address dataFeed,,, bool stable) = IMidasRedemptionVaultExt(midasRedemptionVault).tokensConfig(quoteToken);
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

    function _convertToDecimals(uint256 amount, address token) internal view returns (uint256) {
        uint256 tokenUnit = 10 ** IERC20Metadata(token).decimals();
        return amount * tokenUnit / WAD;
    }

    /// @dev Delayed leg fee = payment-token `tokensConfig.fee` only.
    function _getDelayedFee(address gateway, address quoteToken) internal view returns (uint256) {
        address midasRedemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        (, uint256 fee,,) = IMidasRedemptionVaultExt(midasRedemptionVault).tokensConfig(quoteToken);
        return fee;
    }

    /// @dev Instant leg fee = payment-token `tokensConfig.fee` + vault `instantFee`.
    function _getInstantFee(address gateway, address quoteToken) internal view returns (uint256) {
        address midasRedemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        (, uint256 fee,,) = IMidasRedemptionVaultExt(midasRedemptionVault).tokensConfig(quoteToken);
        uint256 feePercent = fee + IMidasRedemptionVaultExt(midasRedemptionVault).instantFee();
        if (feePercent > FEE_DENOMINATOR) feePercent = FEE_DENOMINATOR;
        return feePercent;
    }

    function _applyFee(uint256 amount, uint256 feePercent) internal pure returns (uint256) {
        return amount * (FEE_DENOMINATOR - feePercent) / FEE_DENOMINATOR;
    }
}
