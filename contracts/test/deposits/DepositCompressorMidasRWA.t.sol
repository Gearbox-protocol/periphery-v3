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

import {
    MidasDepositGateway
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositGateway.sol";
import {MidasDepositor} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositor.sol";
import {
    MidasDepositVaultPhantomToken
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/MidasDepositVaultPhantomToken.sol";
import {
    MidasDepositSubcompressor
} from "../../compressors/subcompressors/deposit/MidasDepositSubcompressor.sol";

import {
    IMidasAccessControl
} from "@gearbox-protocol/integrations-v3/contracts/integrations/midas/interfaces/external/IMidasAccessControl.sol";
import {
    IRedemptionLogger
} from "@gearbox-protocol/integrations-v3/contracts/integrations/common/interfaces/IRedemptionLogger.sol";

import {LiquidationCompressor} from "../../compressors/LiquidationCompressor.sol";
import {
    MidasDepositLiquidationSubcompressor
} from "../../compressors/subcompressors/liquidation/MidasDepositLiquidationSubcompressor.sol";

import {
    DepositableAsset,
    RequestableDeposit,
    ClaimableDeposit
} from "../../types/DepositInfo.sol";

import {LiquidationData} from "../../types/LiquidationInfo.sol";

interface IMidasDataFeed {
    function getDataInBase18() external view returns (uint256);
}

interface IMidasDepositVaultExt {
    function mTokenDataFeed() external view returns (address);
    function approveRequest(uint256 requestId, uint256 newOutRate, bool isAvgRate) external;
}

interface IMidasGatewayExt {
    function greenlistedRole() external view returns (bytes32);
    function redemptionLogger() external view returns (address);
}

interface IMidasAccessControlExt {
    function getRoleAdmin(bytes32 role) external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

contract DepositCompressorMidasRWATest is Test {
    using Address for address;

    DepositCompressor public dc;
    MidasDepositSubcompressor public mdsc;

    LiquidationCompressor public lc;
    MidasDepositLiquidationSubcompressor public mdls;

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

        lc = new LiquidationCompressor(address(this), addressProvider);
        mdls = new MidasDepositLiquidationSubcompressor();

        lc.setSubcompressor(address(mdls));
        lc.setLiquidatableTypeToCompressorType("PHANTOM_TOKEN::MIDAS_DEPOSIT", "GLOBAL::MIDAS_DEPOSIT_LIQ_SC");

        address[] memory allowedAdapters = ICreditConfiguratorV3(creditConfigurator).allowedAdapters();

        for (uint256 i = 0; i < allowedAdapters.length; i++) {
            bytes32 cType = IVersion(allowedAdapters[i]).contractType();
            if (cType == "ADAPTER::MIDAS_DEPOSIT_GATEWAY") {
                address midasGateway = IAdapter(allowedAdapters[i]).targetContract();
                midasLiquidator = MidasDepositGateway(midasGateway).transferMaster();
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

            uint256 amount = 500000 * 10 ** IERC20Metadata(paymentToken).decimals();
            deal(paymentToken, creditAccount, amount);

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

            uint256 amount = 500000 * 10 ** IERC20Metadata(paymentToken).decimals();
            // Prefer whale funding over `deal` for USDC — deal corrupts proxy balances on this fork.
            vm.prank(0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341);
            IERC20(paymentToken).transfer(creditAccount, amount);

            RequestableDeposit memory requestableDeposit =
                dc.getDepositRequestResult(creditAccount, paymentToken, depositToken, amount);

            vm.prank(user);
            ICreditFacadeV3(creditFacade).multicall(creditAccount, requestableDeposit.requestCalls);

            IERC20(depositToken).balanceOf(creditAccount);
            IERC20(mToken).balanceOf(creditAccount);

            {
                address priceOracle = ICreditManagerV3(creditManager).priceOracle();
                uint256 phantomBal = IERC20(depositToken).balanceOf(creditAccount);
                uint256 collateralInUnderlying = IPriceOracleV3(priceOracle).convertFromUSD(
                    IPriceOracleV3(priceOracle).convertToUSD(phantomBal, depositToken), underlying
                );
                uint256 debtAmount = collateralInUnderlying
                    * (ICreditManagerV3(creditManager).liquidationThresholds(mToken) + 50) / 10000;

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

                // Quota is debt-asset denominated; size in USDC within maxQuota (= 2*maxDebt).
                // Need a non-dust quota so the phantom is enabled and counted in totalValue.
                MultiCall[] memory calls = new MultiCall[](2);
                calls[0] = MultiCall({
                    target: creditFacade, callData: abi.encodeCall(ICreditFacadeV3Multicall.increaseDebt, (debtAmount))
                });
                calls[1] = MultiCall({
                    target: creditFacade,
                    callData: abi.encodeCall(
                        ICreditFacadeV3Multicall.updateQuota, (depositToken, int96(int256(debtAmount)), 0)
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
                vm.prank(0xd4195CF4df289a4748C1A7B6dDBE770e27bA1227);
                IMidasDepositVaultExt(midasDepositVault).approveRequest(requestId, mTokenRate, false);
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
        address accessControl = MidasDepositGateway(midasGateway).accessControl();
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
        address accessControl = MidasDepositGateway(midasGateway).accessControl();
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
