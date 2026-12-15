// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundaiton, 2025.
pragma solidity ^0.8.23;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {
    CollateralCalcTask,
    CollateralDebtData,
    ICreditManagerV3
} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditManagerV3.sol";
import {ICreditAccountV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditAccountV3.sol";
import {MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";
import {ICreditFacadeV3Multicall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3Multicall.sol";
import {BitMask} from "@gearbox-protocol/core-v3/contracts/libraries/BitMask.sol";
import {PERCENTAGE_FACTOR, UNDERLYING_TOKEN_MASK} from "@gearbox-protocol/core-v3/contracts/libraries/Constants.sol";
import {OptionalCall} from "@gearbox-protocol/core-v3/contracts/libraries/OptionalCall.sol";
import {PriceUpdate} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IPriceFeedStore.sol";
import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";

import {
    MidasRedemptionGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionGateway.sol";
import {
    MidasDepositGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositGateway.sol";
import {MidasRedeemer} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedeemer.sol";
import {MidasDepositor} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositor.sol";
import {
    MidasRedemptionVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionVaultPhantomToken.sol";
import {
    MidasDepositVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositVaultPhantomToken.sol";
import {
    IMidasRedemptionGatewayAdapter
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasRedemptionGatewayAdapter.sol";
import {
    IMidasDepositGatewayAdapter
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasDepositGatewayAdapter.sol";
import {
    IMidasLiquidator
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasLiquidator.sol";
import {
    MidasMode,
    MidasPricingMode
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/IMidasRedemptionGateway.sol";
import {
    IMidasAccessControl
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/external/IMidasAccessControl.sol";

import {ILiquidationSubcompressor} from "../../../interfaces/ILiquidationSubcompressor.sol";
import {
    LiquidationData,
    LiquidationLib,
    LiquidationOutput,
    RWALiquidatorInfo
} from "../../../types/LiquidationInfo.sol";
import {LiquidationPriceUpdates} from "../../../libraries/LiquidationPriceUpdates.sol";

bytes32 constant MIDAS_REDEMPTION_PHANTOM_TYPE = "PHANTOM_TOKEN::MIDAS_REDEMPTION";
bytes32 constant MIDAS_DEPOSIT_PHANTOM_TYPE = "PHANTOM_TOKEN::MIDAS_DEPOSIT";

/// @title Midas liquidation subcompressor
/// @notice Builds liquidation multicalls for credit accounts that hold Midas redemption and/or deposit phantoms.
/// @dev Assumes at most one deposit gateway and one redemption gateway per credit manager. Those two may share one
///      `MidasLiquidator` as `transferMaster`, so a single liquidation can move both depositors and redeemers.
///      Hybrid positions in `Average` pricing mode are not transferable and are skipped (their pending value is also
///      excluded from phantom collateral).
contract MidasLiquidationSubcompressor is ILiquidationSubcompressor {
    using BitMask for uint256;
    using LiquidationLib for MultiCall[];
    using LiquidationLib for LiquidationOutput[];

    uint256 public constant version = 3_15;
    bytes32 public constant contractType = "GLOBAL::MIDAS_LIQ_SC";

    struct GatewayInfo {
        address gateway;
        address adapter;
        address settlementToken;
        address phantomToken;
        uint256 expectedDuration;
        MidasPricingMode pricingMode;
    }

    struct LiquidationParams {
        address liquidator;
        address creditAccount;
        address creditManager;
        address creditFacade;
        address transferMaster;
        uint256 requiredAmount;
        uint256 enabledTokensMask;
        GatewayInfo deposit;
        GatewayInfo redemption;
        LiquidationOutput[] expectedOutputs;
        MultiCall[] calls;
    }

    function getLiquidationData(
        address liquidator,
        address creditAccount,
        address phantomToken,
        PriceUpdate[] calldata priceUpdates
    ) external returns (LiquidationData memory data) {
        (address seedGateway, bool seedIsDeposit) = _gatewayFromPhantom(phantomToken);
        address transferMaster = seedIsDeposit
            ? MidasDepositGateway(seedGateway).transferMaster()
            : MidasRedemptionGateway(seedGateway).transferMaster();

        address creditManager = ICreditAccountV3(creditAccount).creditManager();
        address creditFacade = ICreditManagerV3(creditManager).creditFacade();

        LiquidationPriceUpdates.applyUpdates(creditFacade, priceUpdates);

        data.requiredToken = ICreditManagerV3(creditManager).underlying();
        data.requiredAmount = _getRequiredAmount(creditAccount, creditManager, data.requiredToken);
        data.isCreditAccountFrozen = false;

        LiquidationParams memory ctx = _initContext({
            liquidator: liquidator,
            creditAccount: creditAccount,
            creditManager: creditManager,
            transferMaster: transferMaster,
            seedPhantomToken: phantomToken,
            requiredAmount: data.requiredAmount
        });

        _setEligibility(data, ctx);

        _appendAddCollateral(ctx);
        _appendGatewayCalls(ctx);
        _appendEnabledTokenWithdrawals(ctx);
        _appendClaimableSettlementIfNeeded(ctx);

        ctx.calls = LiquidationPriceUpdates.prependOnDemandPriceUpdates(creditFacade, priceUpdates, ctx.calls);

        data.expectedOutputs = ctx.expectedOutputs;
        data.liquidationCall = MultiCall({
            target: transferMaster,
            callData: abi.encodeCall(
                IMidasLiquidator.liquidateWithRedeemerTransfers, (creditAccount, ctx.calls, bytes(""))
            )
        });
    }

    function getRWALiquidatorInfo(address token) external view returns (RWALiquidatorInfo memory info) {
        (address gateway, bool isDeposit) = _gatewayFromPhantom(token);
        address liquidatorAddr = isDeposit
            ? MidasDepositGateway(gateway).transferMaster()
            : MidasRedemptionGateway(gateway).transferMaster();
        info.gateway = gateway;
        info.liquidatorAddress = liquidatorAddr;
        info.contractType = IVersion(liquidatorAddr).contractType();
    }

    function _getRequiredAmount(address creditAccount, address creditManager, address underlying)
        internal
        view
        returns (uint256)
    {
        CollateralDebtData memory cdd = ICreditManagerV3(creditManager)
            .calcDebtAndCollateral(creditAccount, CollateralCalcTask.DEBT_COLLATERAL);
        (,, uint16 liquidationDiscount,,) = ICreditManagerV3(creditManager).fees();
        return cdd.totalValue * liquidationDiscount / PERCENTAGE_FACTOR - IERC20(underlying).balanceOf(creditAccount);
    }

    function _setEligibility(LiquidationData memory data, LiquidationParams memory ctx) internal view {
        data.isLiquidatorEligible = true;

        if (ctx.deposit.gateway != address(0)) {
            if (!_checkGatewayEligibility(data, ctx, ctx.deposit, true)) return;
        }
        if (ctx.redemption.gateway != address(0)) {
            _checkGatewayEligibility(data, ctx, ctx.redemption, false);
        }
    }

    function _checkGatewayEligibility(
        LiquidationData memory data,
        LiquidationParams memory ctx,
        GatewayInfo memory gw,
        bool isDeposit
    ) internal view returns (bool eligible) {
        MidasMode mode =
            isDeposit ? MidasDepositGateway(gw.gateway).mode() : MidasRedemptionGateway(gw.gateway).mode();
        if (mode != MidasMode.Permissioned) return true;

        address accessControl = isDeposit
            ? MidasDepositGateway(gw.gateway).accessControl()
            : MidasRedemptionGateway(gw.gateway).accessControl();
        bytes32 role = isDeposit
            ? MidasDepositGateway(gw.gateway).greenlistedRole()
            : MidasRedemptionGateway(gw.gateway).greenlistedRole();

        if (!IMidasAccessControl(accessControl).hasRole(role, ctx.liquidator)) {
            data.isLiquidatorEligible = false;
            data.kycProtocol = "midas";
            data.kycToken = isDeposit
                ? MidasDepositGateway(gw.gateway).mToken()
                : MidasRedemptionGateway(gw.gateway).mToken();
            return false;
        }
        return true;
    }

    function _initContext(
        address liquidator,
        address creditAccount,
        address creditManager,
        address transferMaster,
        address seedPhantomToken,
        uint256 requiredAmount
    ) internal view returns (LiquidationParams memory ctx) {
        ctx.liquidator = liquidator;
        ctx.creditAccount = creditAccount;
        ctx.creditManager = creditManager;
        ctx.creditFacade = ICreditManagerV3(creditManager).creditFacade();
        ctx.transferMaster = transferMaster;
        ctx.requiredAmount = requiredAmount;
        ctx.enabledTokensMask = ICreditManagerV3(creditManager).enabledTokensMaskOf(creditAccount);
        ctx.expectedOutputs = new LiquidationOutput[](0);
        ctx.calls = new MultiCall[](0);

        (ctx.deposit, ctx.redemption) = _collectGateways(creditManager, transferMaster, seedPhantomToken);
    }

    /// @dev At most one deposit and one redemption gateway sharing `transferMaster`.
    function _collectGateways(address creditManager, address transferMaster, address seedPhantomToken)
        internal
        view
        returns (GatewayInfo memory deposit, GatewayInfo memory redemption)
    {
        uint256 collateralTokensCount = ICreditManagerV3(creditManager).collateralTokensCount();

        for (uint256 i; i < collateralTokensCount; ++i) {
            address token = ICreditManagerV3(creditManager).getTokenByMask(1 << i);
            bytes32 cType = _safeContractType(token);

            if (cType == MIDAS_REDEMPTION_PHANTOM_TYPE && redemption.gateway == address(0)) {
                address gateway = MidasRedemptionVaultPhantomToken(token).gateway();
                if (MidasRedemptionGateway(gateway).transferMaster() != transferMaster) continue;
                redemption = GatewayInfo({
                    gateway: gateway,
                    adapter: ICreditManagerV3(creditManager).contractToAdapter(gateway),
                    settlementToken: MidasRedemptionGateway(gateway).quoteToken(),
                    phantomToken: token,
                    expectedDuration: MidasRedemptionGateway(gateway).expectedRedemptionDuration(),
                    pricingMode: MidasRedemptionGateway(gateway).pricingMode()
                });
            } else if (cType == MIDAS_DEPOSIT_PHANTOM_TYPE && deposit.gateway == address(0)) {
                address gateway = MidasDepositVaultPhantomToken(token).gateway();
                if (MidasDepositGateway(gateway).transferMaster() != transferMaster) continue;
                deposit = GatewayInfo({
                    gateway: gateway,
                    adapter: ICreditManagerV3(creditManager).contractToAdapter(gateway),
                    settlementToken: MidasDepositGateway(gateway).mToken(),
                    phantomToken: token,
                    expectedDuration: MidasDepositGateway(gateway).expectedDepositDuration(),
                    pricingMode: MidasDepositGateway(gateway).pricingMode()
                });
            }

            if (deposit.gateway != address(0) && redemption.gateway != address(0)) break;
        }

        // Ensure the seed phantom's gateway is present even if the scan missed it.
        if (seedPhantomToken != address(0)) {
            (address seedGateway, bool seedIsDeposit) = _gatewayFromPhantom(seedPhantomToken);
            if (seedIsDeposit && deposit.gateway == address(0)) {
                deposit = GatewayInfo({
                    gateway: seedGateway,
                    adapter: ICreditManagerV3(creditManager).contractToAdapter(seedGateway),
                    settlementToken: MidasDepositGateway(seedGateway).mToken(),
                    phantomToken: seedPhantomToken,
                    expectedDuration: MidasDepositGateway(seedGateway).expectedDepositDuration(),
                    pricingMode: MidasDepositGateway(seedGateway).pricingMode()
                });
            } else if (!seedIsDeposit && redemption.gateway == address(0)) {
                redemption = GatewayInfo({
                    gateway: seedGateway,
                    adapter: ICreditManagerV3(creditManager).contractToAdapter(seedGateway),
                    settlementToken: MidasRedemptionGateway(seedGateway).quoteToken(),
                    phantomToken: seedPhantomToken,
                    expectedDuration: MidasRedemptionGateway(seedGateway).expectedRedemptionDuration(),
                    pricingMode: MidasRedemptionGateway(seedGateway).pricingMode()
                });
            }
        }
    }

    function _gatewayFromPhantom(address phantomToken) internal view returns (address gateway, bool isDeposit) {
        bytes32 cType = _safeContractType(phantomToken);
        if (cType == MIDAS_DEPOSIT_PHANTOM_TYPE) {
            return (MidasDepositVaultPhantomToken(phantomToken).gateway(), true);
        }
        return (MidasRedemptionVaultPhantomToken(phantomToken).gateway(), false);
    }

    function _safeContractType(address token) internal view returns (bytes32 cType) {
        (bool success, bytes memory result) =
            OptionalCall.staticCallOptionalSafe(token, abi.encodeCall(IVersion.contractType, ()), 100_000);
        if (success) cType = abi.decode(result, (bytes32));
    }

    function _claimableTotal(GatewayInfo memory gw, address creditAccount, bool isDeposit)
        internal
        view
        returns (uint256 total)
    {
        if (isDeposit) {
            address[] memory depositors = MidasDepositGateway(gw.gateway).pendingDepositors(creditAccount);
            for (uint256 i; i < depositors.length; ++i) {
                total += MidasDepositor(depositors[i]).claimableTokenOutAmount();
            }
        } else {
            address[] memory redeemers = MidasRedemptionGateway(gw.gateway).pendingRedeemers(creditAccount);
            for (uint256 i; i < redeemers.length; ++i) {
                total += MidasRedeemer(redeemers[i]).claimableTokenOutAmount();
            }
        }
    }

    /// @dev Settlement tokens differ by gateway type (mToken vs quote token), so at most one gateway matches.
    function _claimableForSettlementToken(LiquidationParams memory ctx, address settlementToken)
        internal
        view
        returns (uint256)
    {
        if (ctx.deposit.gateway != address(0) && ctx.deposit.settlementToken == settlementToken) {
            return _claimableTotal(ctx.deposit, ctx.creditAccount, true);
        }
        if (ctx.redemption.gateway != address(0) && ctx.redemption.settlementToken == settlementToken) {
            return _claimableTotal(ctx.redemption, ctx.creditAccount, false);
        }
        return 0;
    }

    function _appendAddCollateral(LiquidationParams memory ctx) internal view {
        if (ctx.requiredAmount == 0) return;

        ctx.calls = ctx.calls.append(
            MultiCall({
                target: ctx.creditFacade,
                callData: abi.encodeCall(
                    ICreditFacadeV3Multicall.addCollateral,
                    (ICreditManagerV3(ctx.creditManager).underlying(), ctx.requiredAmount)
                )
            })
        );
    }

    function _appendGatewayCalls(LiquidationParams memory ctx) internal view {
        if (ctx.deposit.gateway != address(0)) _appendDepositorCalls(ctx, ctx.deposit);
        if (ctx.redemption.gateway != address(0)) _appendRedeemerCalls(ctx, ctx.redemption);
    }

    function _appendRedeemerCalls(LiquidationParams memory ctx, GatewayInfo memory gw) internal view {
        address[] memory redeemers = MidasRedemptionGateway(gw.gateway).pendingRedeemers(ctx.creditAccount);

        for (uint256 i; i < redeemers.length; ++i) {
            address redeemer = redeemers[i];

            uint256 claimableAmount = MidasRedeemer(redeemer).claimableTokenOutAmount();
            if (claimableAmount > 0) {
                ctx.calls = ctx.calls.append(
                    MultiCall({
                        target: gw.adapter,
                        callData: abi.encodeCall(
                            IMidasRedemptionGatewayAdapter.withdrawFromRedeemer, (redeemer, claimableAmount)
                        )
                    })
                );
            }

            uint256 pendingAmount = MidasRedeemer(redeemer).pendingTokenOutAmount();
            if (pendingAmount == 0) continue;

            // Hybrid redeemers cannot be transferred in Average mode (and are not phantom collateral either).
            if (gw.pricingMode == MidasPricingMode.Average && MidasRedeemer(redeemer).isHybrid()) continue;

            ctx.calls = ctx.calls.append(
                MultiCall({
                    target: gw.adapter,
                    callData: abi.encodeCall(
                        IMidasRedemptionGatewayAdapter.transferRedeemer, (redeemer, ctx.liquidator)
                    )
                })
            );

            ctx.expectedOutputs = ctx.expectedOutputs.append(
                LiquidationOutput({
                    token: gw.settlementToken,
                    amount: pendingAmount,
                    delayed: true,
                    redeemerAddress: redeemer,
                    claimableAt: MidasRedeemer(redeemer).redemptionStartTimestamp() + gw.expectedDuration
                })
            );
        }
    }

    function _appendDepositorCalls(LiquidationParams memory ctx, GatewayInfo memory gw) internal view {
        address[] memory depositors = MidasDepositGateway(gw.gateway).pendingDepositors(ctx.creditAccount);

        for (uint256 i; i < depositors.length; ++i) {
            address depositor = depositors[i];

            uint256 claimableAmount = MidasDepositor(depositor).claimableTokenOutAmount();
            if (claimableAmount > 0) {
                ctx.calls = ctx.calls.append(
                    MultiCall({
                        target: gw.adapter,
                        callData: abi.encodeCall(
                            IMidasDepositGatewayAdapter.withdrawFromDepositor, (depositor, claimableAmount)
                        )
                    })
                );
            }

            uint256 pendingAmount = MidasDepositor(depositor).pendingTokenOutAmount();
            if (pendingAmount == 0) continue;

            if (gw.pricingMode == MidasPricingMode.Average && MidasDepositor(depositor).isHybrid()) continue;

            ctx.calls = ctx.calls.append(
                MultiCall({
                    target: gw.adapter,
                    callData: abi.encodeCall(
                        IMidasDepositGatewayAdapter.transferDepositor, (depositor, ctx.liquidator)
                    )
                })
            );

            ctx.expectedOutputs = ctx.expectedOutputs.append(
                LiquidationOutput({
                    token: gw.settlementToken,
                    amount: pendingAmount,
                    delayed: true,
                    redeemerAddress: depositor,
                    claimableAt: MidasDepositor(depositor).depositStartTimestamp() + gw.expectedDuration
                })
            );
        }
    }

    function _appendEnabledTokenWithdrawals(LiquidationParams memory ctx) internal view {
        uint256 enabledTokensMask = ctx.enabledTokensMask.disable(UNDERLYING_TOKEN_MASK);

        while (enabledTokensMask != 0) {
            uint256 tokenMask = enabledTokensMask.lsbMask();
            address token = ICreditManagerV3(ctx.creditManager).getTokenByMask(tokenMask);

            if (!_isTrackedPhantom(ctx, token)) {
                uint256 amount = IERC20(token).balanceOf(ctx.creditAccount);
                uint256 claimable = _claimableForSettlementToken(ctx, token);
                if (claimable > 0) amount += claimable;

                if (amount > 1) {
                    ctx.expectedOutputs = ctx.expectedOutputs.append(
                        LiquidationOutput({
                            token: token,
                            amount: amount,
                            delayed: false,
                            redeemerAddress: address(0),
                            claimableAt: 0
                        })
                    );
                    ctx.calls = ctx.calls.append(
                        MultiCall({
                            target: ctx.creditFacade,
                            callData: abi.encodeCall(
                                ICreditFacadeV3Multicall.withdrawCollateral, (token, amount, ctx.liquidator)
                            )
                        })
                    );
                }
            }

            enabledTokensMask = enabledTokensMask.disable(tokenMask);
        }
    }

    function _appendClaimableSettlementIfNeeded(LiquidationParams memory ctx) internal view {
        _appendClaimableSettlement(ctx, ctx.deposit, true);
        _appendClaimableSettlement(ctx, ctx.redemption, false);
    }

    function _appendClaimableSettlement(LiquidationParams memory ctx, GatewayInfo memory gw, bool isDeposit)
        internal
        view
    {
        if (gw.gateway == address(0)) return;
        if (_isEnabledToken(ctx, gw.settlementToken)) return; // already withdrawn above

        uint256 claimable = _claimableTotal(gw, ctx.creditAccount, isDeposit);
        if (claimable == 0) return;

        ctx.expectedOutputs = ctx.expectedOutputs.append(
            LiquidationOutput({
                token: gw.settlementToken,
                amount: claimable,
                delayed: false,
                redeemerAddress: address(0),
                claimableAt: 0
            })
        );
        ctx.calls = ctx.calls.append(
            MultiCall({
                target: ctx.creditFacade,
                callData: abi.encodeCall(
                    ICreditFacadeV3Multicall.withdrawCollateral, (gw.settlementToken, claimable, ctx.liquidator)
                )
            })
        );
    }

    function _isEnabledToken(LiquidationParams memory ctx, address token) internal view returns (bool) {
        uint256 mask = ctx.enabledTokensMask.disable(UNDERLYING_TOKEN_MASK);
        while (mask != 0) {
            uint256 tokenMask = mask.lsbMask();
            if (ICreditManagerV3(ctx.creditManager).getTokenByMask(tokenMask) == token) return true;
            mask = mask.disable(tokenMask);
        }
        return false;
    }

    function _isTrackedPhantom(LiquidationParams memory ctx, address token) internal pure returns (bool) {
        return token == ctx.deposit.phantomToken || token == ctx.redemption.phantomToken;
    }
}
