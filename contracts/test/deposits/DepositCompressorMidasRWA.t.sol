// SPDX-License-Identifier: UNLICENSED
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2023.
pragma solidity ^0.8.17;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";

import {ICreditManagerV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditManagerV3.sol";
import {ICreditFacadeV3, MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";
import {ICreditFacadeV3Multicall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3Multicall.sol";
import {ICreditConfiguratorV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditConfiguratorV3.sol";
import {IPriceOracleV3} from "@gearbox-protocol/core-v3/contracts/interfaces/IPriceOracleV3.sol";
import {PriceUpdate} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IPriceFeedStore.sol";
import {IAdapter} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IAdapter.sol";

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {Test} from "forge-std/Test.sol";
import {DepositCompressor} from "../../compressors/DepositCompressor.sol";
import {WithdrawalCompressor} from "../../compressors/WithdrawalCompressor.sol";

import {
    MidasDepositGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositGateway.sol";
import {
    MidasRedemptionGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionGateway.sol";
import {MidasDepositor} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositor.sol";
import {MidasRedeemer} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedeemer.sol";
import {
    MidasDepositVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositVaultPhantomToken.sol";
import {
    MidasRedemptionVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasRedemptionVaultPhantomToken.sol";
import {
    MidasDepositSubcompressor
} from "../../compressors/subcompressors/deposit/MidasDepositSubcompressor.sol";
import {
    MidasWithdrawalSubcompressor
} from "../../compressors/subcompressors/withdrawal/MidasWithdrawalSubcompressor.sol";

import {
    IMidasAccessControl
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/external/IMidasAccessControl.sol";
import {
    IRedemptionLogger
} from "@gearbox-protocol/integrations-v3/contracts/integrations/common/interfaces/IRedemptionLogger.sol";

import {LiquidationCompressor} from "../../compressors/LiquidationCompressor.sol";
import {
    MidasLiquidationSubcompressor
} from "../../compressors/subcompressors/liquidation/MidasLiquidationSubcompressor.sol";

import {
    DepositableAsset,
    RequestableDeposit,
    ClaimableDeposit
} from "../../types/DepositInfo.sol";
import {
    WithdrawableAsset,
    RequestableWithdrawal
} from "../../types/WithdrawalInfo.sol";

import {LiquidationData} from "../../types/LiquidationInfo.sol";

interface IMidasDataFeed {
    function getDataInBase18() external view returns (uint256);
}

interface IMidasDepositVaultExt {
    function mTokenDataFeed() external view returns (address);
    function approveRequest(uint256 requestId, uint256 newOutRate, bool isAvgRate) external;
}

interface IMidasRedemptionVaultExt {
    function mTokenDataFeed() external view returns (address);
    function approveRequest(uint256 requestId, uint256 newOutRate, bool isAvgRate) external;
    function requestRedeemer() external view returns (address);
}

interface IMidasGatewayExt {
    function accessControl() external view returns (address);
    function greenlistedRole() external view returns (bytes32);
    function redemptionLogger() external view returns (address);
    function transferMaster() external view returns (address);
}

interface IMidasAccessControlExt {
    function getRoleAdmin(bytes32 role) external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

contract DepositCompressorMidasRWATest is Test {
    using Address for address;

    DepositCompressor public dc;
    MidasDepositSubcompressor public mdsc;

    WithdrawalCompressor public wc;
    MidasWithdrawalSubcompressor public mwsc;

    LiquidationCompressor public lc;
    MidasLiquidationSubcompressor public mls;

    address public midasLiquidator;

    address public creditManager;
    address public creditConfigurator;
    address public creditFacade;
    address public creditAccount;
    address user;

    function setUp() public {
        user = makeAddr("user");
        address addressProvider = makeAddr("addressProvider");
        creditManager = vm.envOr("ATTACH_CREDIT_MANAGER", address(0));
        creditConfigurator = ICreditManagerV3(creditManager).creditConfigurator();
        creditFacade = ICreditManagerV3(creditManager).creditFacade();
        creditAccount = ICreditFacadeV3(creditFacade).openCreditAccount(user, new MultiCall[](0), 0);
        dc = new DepositCompressor(address(this), addressProvider);
        mdsc = new MidasDepositSubcompressor();

        dc.setSubcompressor(address(mdsc));
        dc.setDepositableTypeToCompressorType("PHANTOM_TOKEN::MIDAS_DEPOSIT", "GLOBAL::MIDAS_DP_SC");

        wc = new WithdrawalCompressor(address(this), addressProvider);
        mwsc = new MidasWithdrawalSubcompressor();
        wc.setSubcompressor(address(mwsc));
        wc.setWithdrawableTypeToCompressorType("PHANTOM_TOKEN::MIDAS_REDEMPTION", "GLOBAL::MIDAS_WD_SC");

        lc = new LiquidationCompressor(address(this), addressProvider);
        mls = new MidasLiquidationSubcompressor();

        lc.setSubcompressor(address(mls));
        lc.setLiquidatableTypeToCompressorType("PHANTOM_TOKEN::MIDAS_DEPOSIT", "GLOBAL::MIDAS_LIQ_SC");
        lc.setLiquidatableTypeToCompressorType("PHANTOM_TOKEN::MIDAS_REDEMPTION", "GLOBAL::MIDAS_LIQ_SC");

        address[] memory allowedAdapters = ICreditConfiguratorV3(creditConfigurator).allowedAdapters();

        for (uint256 i = 0; i < allowedAdapters.length; i++) {
            bytes32 cType = IVersion(allowedAdapters[i]).contractType();
            if (
                cType == "ADAPTER::MIDAS_DEPOSIT_GATEWAY" || cType == "ADAPTER::MIDAS_REDEEM_GATEWAY"
            ) {
                address midasGateway = IAdapter(allowedAdapters[i]).targetContract();
                midasLiquidator = IMidasGatewayExt(midasGateway).transferMaster();
                _grantGreenlistAdmin(midasGateway);
                _grantGreenlist(midasGateway, user);
                _grantGreenlist(midasGateway, creditAccount);
                _allowGatewayInLogger(midasGateway);
            }
        }
    }

    function test_DCM_01_testDepositsMidasRWA() public {
        DepositableAsset[] memory depositableAssets = dc.getDepositableAssets(creditManager);

        for (uint256 i = 0; i < depositableAssets.length; i++) {
            address mToken = depositableAssets[i].token;
            address depositToken = depositableAssets[i].depositPhantomToken;
            address paymentToken = depositableAssets[i].underlying;

            if (IVersion(depositToken).contractType() != "PHANTOM_TOKEN::MIDAS_DEPOSIT") {
                continue;
            }

            uint256 amount = 10_000 * 10 ** IERC20Metadata(paymentToken).decimals();
            // Prefer whale funding over `deal` for USDC — deal corrupts proxy balances on this fork.
            vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
            IERC20(paymentToken).transfer(creditAccount, amount);

            RequestableDeposit memory requestableDeposit =
                dc.getDepositRequestResult(creditAccount, paymentToken, depositToken, amount);

            vm.prank(user);
            ICreditFacadeV3(creditFacade).multicall(creditAccount, requestableDeposit.requestCalls);

            IERC20(depositToken).balanceOf(creditAccount);
            IERC20(mToken).balanceOf(creditAccount);

            dc.getCurrentDeposits(creditAccount);

            _fulfillDeposit(creditAccount, depositToken);

            (ClaimableDeposit[] memory claimableDeposits,) = dc.getCurrentDeposits(creditAccount);

            for (uint256 j = 0; j < claimableDeposits.length; ++j) {
                vm.prank(user);
                ICreditFacadeV3(creditFacade).multicall(creditAccount, claimableDeposits[j].claimCalls);
            }

            IERC20(depositToken).balanceOf(creditAccount);
            IERC20(mToken).balanceOf(creditAccount);
        }
    }

    function test_DCM_02_testLiquidationMidasDepositRWA() public {
        address underlying = ICreditManagerV3(creditManager).underlying();
        address pool = ICreditManagerV3(creditManager).pool();

        DepositableAsset[] memory depositableAssets = dc.getDepositableAssets(creditManager);

        for (uint256 i = 0; i < depositableAssets.length; i++) {
            address mToken = depositableAssets[i].token;
            address depositToken = depositableAssets[i].depositPhantomToken;
            address paymentToken = depositableAssets[i].underlying;

            if (IVersion(depositToken).contractType() != "PHANTOM_TOKEN::MIDAS_DEPOSIT") {
                continue;
            }

            midasLiquidator =
                MidasDepositGateway(MidasDepositVaultPhantomToken(depositToken).gateway()).transferMaster();

            uint256 amount = 10_000 * 10 ** IERC20Metadata(paymentToken).decimals();
            // Prefer whale funding over `deal` for USDC — deal corrupts proxy balances on this fork.
            vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
            IERC20(paymentToken).transfer(creditAccount, amount);

            RequestableDeposit memory requestableDeposit =
                dc.getDepositRequestResult(creditAccount, paymentToken, depositToken, amount);

            vm.prank(user);
            ICreditFacadeV3(creditFacade).multicall(creditAccount, requestableDeposit.requestCalls);

            // In Average mode hybrid pending is excluded from phantom; instant mToken is the collateral.
            address collateralToken =
                IERC20(depositToken).balanceOf(creditAccount) > 1 ? depositToken : mToken;

            {
                address priceOracle = ICreditManagerV3(creditManager).priceOracle();
                uint256 collateralInUnderlying = IPriceOracleV3(priceOracle).convertFromUSD(
                    IPriceOracleV3(priceOracle).convertToUSD(
                        IERC20(collateralToken).balanceOf(creditAccount), collateralToken
                    ),
                    underlying
                );
                require(collateralInUnderlying > 0, "no collateral to borrow against");
                uint256 debtAmount = collateralInUnderlying
                    * (ICreditManagerV3(creditManager).liquidationThresholds(mToken) + 50) / 10000;
                require(debtAmount > 1e6, "debt amount too small");

                {
                    address acl = ICreditConfiguratorV3(creditConfigurator).acl();
                    address configurator = Ownable(acl).owner();
                    vm.prank(configurator);
                    ICreditConfiguratorV3(creditConfigurator).setDebtLimits(
                        uint128(debtAmount / 2), uint128(debtAmount * 2)
                    );
                    // Persistent anvil fork may already have block borrow usage from prior runs.
                    vm.prank(configurator);
                    ICreditConfiguratorV3(creditConfigurator).setMaxDebtPerBlockMultiplier(type(uint8).max);
                    vm.roll(block.number + 1);
                }

                vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
                IERC20(underlying).transfer(user, debtAmount * 5);

                vm.startPrank(user);
                IERC20(underlying).transfer(pool, debtAmount * 3);
                IERC20(underlying).approve(midasLiquidator, type(uint256).max);
                vm.stopPrank();

                // Quota the live collateral token (mToken when Average hybrid leaves phantom empty).
                MultiCall[] memory calls = new MultiCall[](2);
                calls[0] = MultiCall({
                    target: creditFacade, callData: abi.encodeCall(ICreditFacadeV3Multicall.increaseDebt, (debtAmount))
                });
                calls[1] = MultiCall({
                    target: creditFacade,
                    callData: abi.encodeCall(
                        ICreditFacadeV3Multicall.updateQuota, (collateralToken, int96(int256(debtAmount)), 0)
                    )
                });

                // Fund CA with underlying for HF during increaseDebt.
                vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
                IERC20(underlying).transfer(creditAccount, debtAmount * 2);

                vm.prank(user);
                ICreditFacadeV3(creditFacade).multicall(creditAccount, calls);

                vm.roll(block.number + 1);

                uint256 usdcBal = IERC20(underlying).balanceOf(creditAccount);
                vm.prank(creditAccount);
                IERC20(underlying).transfer(user, usdcBal);
            }

            {
                address acl = ICreditConfiguratorV3(creditConfigurator).acl();
                address configurator = Ownable(acl).owner();

                vm.prank(configurator);
                ICreditConfiguratorV3(creditConfigurator).setLiquidationThreshold(depositToken, 0);
                vm.prank(configurator);
                ICreditConfiguratorV3(creditConfigurator).setLiquidationThreshold(mToken, 0);
            }

            address gateway = MidasDepositVaultPhantomToken(depositToken).gateway();

            LiquidationData memory liquidationData = lc.getLiquidationData(user, creditAccount, new PriceUpdate[](0));

            vm.startPrank(user);
            IERC20(liquidationData.requiredToken).approve(
                liquidationData.liquidationCall.target, type(uint256).max
            );
            (bool liqOk,) = liquidationData.liquidationCall.target.call(liquidationData.liquidationCall.callData);
            vm.stopPrank();
            require(liqOk, "liquidation call failed");

            MidasDepositGateway(gateway).pendingDepositors(creditAccount);
            MidasDepositGateway(gateway).pendingDepositors(user);

            _fulfillDeposit(user, depositToken);

            (ClaimableDeposit[] memory claimableDeposits,) =
                dc.getExternalAccountCurrentDeposits(depositToken, user);

            for (uint256 j = 0; j < claimableDeposits.length; ++j) {
                address target = claimableDeposits[j].claimCalls[0].target;
                bytes memory callData = claimableDeposits[j].claimCalls[0].callData;
                vm.prank(user);
                target.call(callData);
            }

            MidasDepositGateway(gateway).pendingDepositors(user);
        }
    }

    /// @notice Same CA holds transferable pending depositors and redeemers; united liquidator moves both.
    /// @dev Uses delayed-only (non-hybrid) requests so Average-mode gateways still allow transfers.
    ///      Requires a CM with both MIDAS deposit + redemption gateways sharing `transferMaster` (mGLOBAL).
    function test_DCM_03_testLiquidationMidasDepositAndRedemptionRWA() public {
        (address mToken, address depositPhantom, address paymentToken, address depositGateway) =
            _findDepositAsset();
        (address withdrawalPhantom, address redemptionGateway) = _findRedemptionAsset(mToken);

        if (depositPhantom == address(0) || withdrawalPhantom == address(0)) {
            emit log_string("skip: CM has no paired Midas deposit+redemption gateways");
            return;
        }

        midasLiquidator = MidasDepositGateway(depositGateway).transferMaster();
        require(midasLiquidator != address(0), "shared liquidator required");
        require(
            midasLiquidator == MidasRedemptionGateway(redemptionGateway).transferMaster(),
            "gateways must share transferMaster"
        );

        _openDelayedDeposit(paymentToken, depositGateway);
        _openDelayedRedemption(mToken, redemptionGateway);

        address[] memory depositors = MidasDepositGateway(depositGateway).pendingDepositors(creditAccount);
        address[] memory redeemers = MidasRedemptionGateway(redemptionGateway).pendingRedeemers(creditAccount);
        require(depositors.length > 0 && redeemers.length > 0, "both pendings required");
        require(!MidasDepositor(depositors[0]).isHybrid(), "depositor must be non-hybrid for transfer");
        require(!MidasRedeemer(redeemers[0]).isHybrid(), "redeemer must be non-hybrid for transfer");

        _undercollateralizeAndBorrow(mToken, depositPhantom, withdrawalPhantom);
        _zeroLts(depositPhantom, withdrawalPhantom, mToken);

        LiquidationData memory liquidationData = lc.getLiquidationData(user, creditAccount, new PriceUpdate[](0));
        require(liquidationData.liquidationCall.target == midasLiquidator, "expected shared liquidator");

        // Preview should include transfer outputs for both position types.
        bool sawDepositTransfer;
        bool sawRedeemTransfer;
        for (uint256 i = 0; i < liquidationData.expectedOutputs.length; ++i) {
            if (liquidationData.expectedOutputs[i].redeemerAddress == depositors[0]) sawDepositTransfer = true;
            if (liquidationData.expectedOutputs[i].redeemerAddress == redeemers[0]) sawRedeemTransfer = true;
        }
        require(sawDepositTransfer && sawRedeemTransfer, "expected depositor+redeemer transfer outputs");

        vm.startPrank(user);
        IERC20(liquidationData.requiredToken).approve(liquidationData.liquidationCall.target, type(uint256).max);
        (bool liqOk,) = liquidationData.liquidationCall.target.call(liquidationData.liquidationCall.callData);
        vm.stopPrank();
        require(liqOk, "liquidation call failed");

        // Transfers drop positions from the pending (phantom) set and attach them under depositors()/redeemers().
        require(
            MidasDepositGateway(depositGateway).pendingDepositors(creditAccount).length == 0
                && MidasRedemptionGateway(redemptionGateway).pendingRedeemers(creditAccount).length == 0,
            "pending should leave CA"
        );
        require(
            MidasDepositGateway(depositGateway).depositors(user).length > 0
                && MidasDepositor(depositors[0]).account() == user,
            "depositor not transferred to liquidator"
        );
        require(
            MidasRedemptionGateway(redemptionGateway).redeemers(user).length > 0
                && MidasRedeemer(redeemers[0]).account() == user,
            "redeemer not transferred to liquidator"
        );
    }

    /// @dev Delayed-only `depositRequest` → `isHybrid == false` (transferable even in Average mode).
    function _openDelayedDeposit(address paymentToken, address depositGateway) internal {
        uint256 depositAmount = 10_000 * 10 ** IERC20Metadata(paymentToken).decimals();
        vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
        IERC20(paymentToken).transfer(creditAccount, depositAmount);

        address adapter = ICreditManagerV3(creditManager).contractToAdapter(depositGateway);
        MultiCall[] memory calls = new MultiCall[](1);
        calls[0] = MultiCall({
            target: adapter,
            callData: abi.encodeWithSignature("depositRequest(uint256,bytes)", depositAmount, bytes(""))
        });
        vm.prank(user);
        ICreditFacadeV3(creditFacade).multicall(creditAccount, calls);

        require(
            MidasDepositGateway(depositGateway).pendingDepositors(creditAccount).length > 0,
            "expected pending depositor"
        );
    }

    /// @dev Delayed-only `redeemRequest` → `isHybrid == false` (transferable even in Average mode).
    function _openDelayedRedemption(address mToken, address redemptionGateway) internal {
        uint256 redeemAmount = 10_000 * 10 ** IERC20Metadata(mToken).decimals();
        deal(mToken, creditAccount, redeemAmount);

        address adapter = ICreditManagerV3(creditManager).contractToAdapter(redemptionGateway);
        MultiCall[] memory calls = new MultiCall[](1);
        calls[0] = MultiCall({
            target: adapter,
            callData: abi.encodeWithSignature("redeemRequest(uint256,bytes)", redeemAmount, bytes(""))
        });
        vm.prank(user);
        ICreditFacadeV3(creditFacade).multicall(creditAccount, calls);

        require(
            MidasRedemptionGateway(redemptionGateway).pendingRedeemers(creditAccount).length > 0,
            "expected pending redeemer"
        );
    }

    function _undercollateralizeAndBorrow(address mToken, address depositPhantom, address withdrawalPhantom)
        internal
    {
        address underlying = ICreditManagerV3(creditManager).underlying();
        address pool = ICreditManagerV3(creditManager).pool();

        // Non-hybrid Average pending is priced into phantoms — use whichever has balance.
        address collateralToken = IERC20(depositPhantom).balanceOf(creditAccount) > 1
            ? depositPhantom
            : (IERC20(withdrawalPhantom).balanceOf(creditAccount) > 1 ? withdrawalPhantom : mToken);
        require(IERC20(collateralToken).balanceOf(creditAccount) > 1, "no phantom collateral");

        address priceOracle = ICreditManagerV3(creditManager).priceOracle();
        uint256 collateralInUnderlying = IPriceOracleV3(priceOracle).convertFromUSD(
            IPriceOracleV3(priceOracle).convertToUSD(
                IERC20(collateralToken).balanceOf(creditAccount), collateralToken
            ),
            underlying
        );
        require(collateralInUnderlying > 0, "no collateral to borrow against");
        uint256 debtAmount = collateralInUnderlying
            * (ICreditManagerV3(creditManager).liquidationThresholds(mToken) + 50) / 10000;
        require(debtAmount > 1e6, "debt amount too small");

        address configurator = Ownable(ICreditConfiguratorV3(creditConfigurator).acl()).owner();
        vm.prank(configurator);
        ICreditConfiguratorV3(creditConfigurator).setDebtLimits(uint128(debtAmount / 2), uint128(debtAmount * 2));
        vm.prank(configurator);
        ICreditConfiguratorV3(creditConfigurator).setMaxDebtPerBlockMultiplier(type(uint8).max);
        vm.roll(block.number + 1);

        vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
        IERC20(underlying).transfer(user, debtAmount * 5);

        vm.startPrank(user);
        IERC20(underlying).transfer(pool, debtAmount * 3);
        IERC20(underlying).approve(midasLiquidator, type(uint256).max);
        vm.stopPrank();

        vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
        IERC20(underlying).transfer(creditAccount, debtAmount * 2);

        MultiCall[] memory calls = new MultiCall[](2);
        calls[0] = MultiCall({
            target: creditFacade, callData: abi.encodeCall(ICreditFacadeV3Multicall.increaseDebt, (debtAmount))
        });
        calls[1] = MultiCall({
            target: creditFacade,
            callData: abi.encodeCall(
                ICreditFacadeV3Multicall.updateQuota, (collateralToken, int96(int256(debtAmount)), 0)
            )
        });
        vm.prank(user);
        ICreditFacadeV3(creditFacade).multicall(creditAccount, calls);

        vm.roll(block.number + 1);

        uint256 usdcBal = IERC20(underlying).balanceOf(creditAccount);
        if (usdcBal > 1) {
            vm.prank(creditAccount);
            IERC20(underlying).transfer(user, usdcBal - 1);
        }
    }

    function _zeroLts(address depositPhantom, address withdrawalPhantom, address mToken) internal {
        address configurator = Ownable(ICreditConfiguratorV3(creditConfigurator).acl()).owner();
        vm.prank(configurator);
        ICreditConfiguratorV3(creditConfigurator).setLiquidationThreshold(depositPhantom, 0);
        vm.prank(configurator);
        ICreditConfiguratorV3(creditConfigurator).setLiquidationThreshold(withdrawalPhantom, 0);
        vm.prank(configurator);
        ICreditConfiguratorV3(creditConfigurator).setLiquidationThreshold(mToken, 0);
    }

    function _findDepositAsset()
        internal
        view
        returns (address mToken, address depositPhantom, address paymentToken, address depositGateway)
    {
        DepositableAsset[] memory depositableAssets = dc.getDepositableAssets(creditManager);
        for (uint256 i = 0; i < depositableAssets.length; i++) {
            if (IVersion(depositableAssets[i].depositPhantomToken).contractType() != "PHANTOM_TOKEN::MIDAS_DEPOSIT") {
                continue;
            }
            depositPhantom = depositableAssets[i].depositPhantomToken;
            mToken = depositableAssets[i].token;
            paymentToken = depositableAssets[i].underlying;
            depositGateway = MidasDepositVaultPhantomToken(depositPhantom).gateway();
            return (mToken, depositPhantom, paymentToken, depositGateway);
        }
    }

    function _findRedemptionAsset(address mToken)
        internal
        view
        returns (address withdrawalPhantom, address redemptionGateway)
    {
        WithdrawableAsset[] memory withdrawableAssets = wc.getWithdrawableAssets(creditManager);
        for (uint256 i = 0; i < withdrawableAssets.length; i++) {
            if (
                IVersion(withdrawableAssets[i].withdrawalPhantomToken).contractType()
                    != "PHANTOM_TOKEN::MIDAS_REDEMPTION"
            ) {
                continue;
            }
            if (withdrawableAssets[i].token != mToken) continue;
            withdrawalPhantom = withdrawableAssets[i].withdrawalPhantomToken;
            redemptionGateway = MidasRedemptionVaultPhantomToken(withdrawalPhantom).gateway();
            return (withdrawalPhantom, redemptionGateway);
        }
    }

    function _fundRedemptionVaultLiquidity(address withdrawalPhantomToken) internal {
        address gateway = MidasRedemptionVaultPhantomToken(withdrawalPhantomToken).gateway();
        address midasRedemptionVault = MidasRedemptionGateway(gateway).midasRedemptionVault();
        address tokenOut = MidasRedemptionVaultPhantomToken(withdrawalPhantomToken).underlying();
        uint256 fundAmount = 1_000_000 * 10 ** IERC20Metadata(tokenOut).decimals();

        vm.startPrank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
        IERC20(tokenOut).transfer(midasRedemptionVault, fundAmount);
        address requestRedeemer = IMidasRedemptionVaultExt(midasRedemptionVault).requestRedeemer();
        if (requestRedeemer != address(0)) {
            IERC20(tokenOut).transfer(requestRedeemer, fundAmount);
        }
        vm.stopPrank();
    }

    function _fulfillDeposit(address forAccount, address depositPhantomToken) public {
        bytes32 cType = IVersion(depositPhantomToken).contractType();

        if (cType == "PHANTOM_TOKEN::MIDAS_DEPOSIT") {
            vm.warp(block.timestamp + 3600);
            address gateway = MidasDepositVaultPhantomToken(depositPhantomToken).gateway();
            address midasDepositVault = MidasDepositGateway(gateway).midasDepositVault();
            address mTokenDataFeed = IMidasDepositVaultExt(midasDepositVault).mTokenDataFeed();
            uint256 mTokenRate = IMidasDataFeed(mTokenDataFeed).getDataInBase18();
            address[] memory depositors = MidasDepositGateway(gateway).pendingDepositors(forAccount);
            for (uint256 i = 0; i < depositors.length; ++i) {
                uint256 requestId = MidasDepositor(depositors[i]).requestId();
                // Average pricing mode mirrors vault `isAvgRate` settlement.
                bool isAvgRate = uint8(MidasDepositGateway(gateway).pricingMode()) == 2;
                vm.prank(0xd4195CF4df289a4748C1A7B6dDBE770e27bA1227);
                IMidasDepositVaultExt(midasDepositVault).approveRequest(requestId, mTokenRate, isAvgRate);
            }
        }
    }

    function _allowGatewayInLogger(address midasGateway) internal {
        address logger = IMidasGatewayExt(midasGateway).redemptionLogger();
        if (logger == address(0)) return;
        vm.prank(Ownable(logger).owner());
        IRedemptionLogger(logger).setGatewayAllowed(midasGateway, true);
    }

    function _grantGreenlistAdmin(address midasGateway) internal {
        address accessControl = IMidasGatewayExt(midasGateway).accessControl();
        if (accessControl == address(0)) {
            return;
        }
        address admin = vm.envOr("MIDAS_ACL_ADMIN", address(0));
        if (admin == address(0)) {
            emit log_string("<WARNING>: MIDAS_ACL_ADMIN not set, skipping test:");
            return;
        }
        bytes32 greenlistedRole = IMidasGatewayExt(midasGateway).greenlistedRole();
        bytes32 greenlistOperatorRole = IMidasAccessControlExt(accessControl).getRoleAdmin(greenlistedRole);
        vm.prank(admin);
        IMidasAccessControl(accessControl).grantRole(greenlistOperatorRole, midasGateway);
    }

    function _grantGreenlist(address midasGateway, address _user) internal {
        address accessControl = IMidasGatewayExt(midasGateway).accessControl();
        if (accessControl == address(0)) {
            return;
        }
        address admin = vm.envOr("MIDAS_ACL_ADMIN", address(0));
        if (admin == address(0)) {
            emit log_string("<WARNING>: MIDAS_ACL_ADMIN not set, skipping test:");
            return;
        }

        bytes32 greenlistedRole = IMidasGatewayExt(midasGateway).greenlistedRole();
        bytes32 greenlistOperatorRole = IMidasAccessControlExt(accessControl).getRoleAdmin(greenlistedRole);

        vm.prank(admin);
        IMidasAccessControl(accessControl).grantRole(greenlistOperatorRole, admin);
        vm.prank(admin);
        IMidasAccessControl(accessControl).grantRole(greenlistedRole, _user);
    }
}
