// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.34;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ScriptBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";

import {DepositVault} from "midas/DepositVault.sol";
import {RedemptionVault} from "midas/RedemptionVault.sol";
import {DataFeed} from "midas/feeds/DataFeed.sol";
import {mToken} from "midas/mToken.sol";
import {MidasAccessControl} from "midas/access/MidasAccessControl.sol";
import {MidasPauseManager} from "midas/access/MidasPauseManager.sol";
import {MidasTimelockManager} from "midas/access/MidasTimelockManager.sol";
import {CommonVaultInitParams} from "midas/interfaces/IManageableVault.sol";
import {DepositVaultInitParams} from "midas/interfaces/IDepositVault.sol";
import {RedemptionVaultInitParams} from "midas/interfaces/IRedemptionVault.sol";

interface IMidasLiveAccessControl {
    function grantRole(bytes32 role, address account) external;
    function initializeRelationships(address timelockManager, address pauseManager) external;
}

/// @notice Shared midas v2 fork deployment (plain DV/RV for mfONE + mGLOBAL).
/// @dev Intended for an already-running mainnet fork (Anvil).
///      Uses live AC (upgraded in-place) and upgrades live mTokens via `initializeV3`.
///      Set `IS_SCRIPT = true` in forge scripts so admin txs use Anvil impersonated
///      broadcasts instead of `prank` (which cannot run inside `startBroadcast`).
contract MidasV2Deployer is ScriptBase, StdCheats {
    bool public IS_SCRIPT;

    uint256 public constant ONE_HUNDRED_PERCENT = 10_000;
    uint256 public constant MAX_INSTANT_SHARE_MFONE_DV = ONE_HUNDRED_PERCENT;
    uint256 public constant MAX_INSTANT_SHARE_MFONE_RV = 0;
    uint256 public constant MAX_INSTANT_SHARE_MGLOBAL = 9_300; // 93% (7% holdback)
    uint256 public constant REDEMPTION_LIQUIDITY_USDC = 10_000_000e6;

    address public constant DEFAULT_ADMIN = 0xd4195CF4df289a4748C1A7B6dDBE770e27bA1227;
    address public constant LIVE_AC = 0x0312A9D1Ff2372DDEdCBB21e4B6389aFc919aC4B;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant USDC_FEED = 0x3aAc6fd73fA4e16Ec683BD4aaF5Ec89bb2C0EdC2;

    address public constant MFONE = 0x238a700eD6165261Cf8b2e544ba797BC11e466Ba;
    address public constant MFONE_FEED = 0xCF4e49f5e750Af8F2f9Aa1642B68E5839D9c1C00;
    address public constant MFONE_TOKENS_RECEIVER = 0x86B16681E21E857A9a71a8FDfC33AB1eB8213b74;

    address public constant MGLOBAL = 0x7433806912Eae67919e66aea853d46Fa0aef98A8;
    /// @dev Shared ProxyAdmin for live mF-ONE / mGLOBAL / AC proxies.
    address public constant MIDAS_PROXY_ADMIN = 0xbf25b58cB8DfaD688F7BcB2b87D71C23A6600AaC;
    address public constant MIDAS_PROXY_ADMIN_OWNER = 0xE3EEe3e0D2398799C884a47FC40C029C8e241852;
    /// @dev Unadjusted mGLOBAL/USD aggregator (live DV/RV feeds apply ±7% holdback factors on top).
    address public constant MGLOBAL_UNDERLYING_AGGREGATOR = 0x66Aa9fcD63DF74e1f67A9452E6E59Fbc67f75E38;
    address public constant MGLOBAL_DV_RECEIVER = 0xf5Ca9DcbabecDd95A5b7b091A2a70b81ddFa4184;
    address public constant MGLOBAL_RV_RECEIVER = 0xb38c71199d7B480A8FEBaDEEff59e5516338bcf6;

    bytes32 public constant MFONE_MINT_ROLE = keccak256("M_FONE_MINT_OPERATOR_ROLE");
    bytes32 public constant MFONE_BURN_ROLE = keccak256("M_FONE_BURN_OPERATOR_ROLE");
    bytes32 public constant MFONE_TOKEN_MANAGER_ROLE = keccak256("M_FONE_TOKEN_MANAGER_ROLE");
    bytes32 public constant MFONE_MIN_BALANCE_EXEMPT_ROLE = keccak256("M_FONE_MIN_BALANCE_EXEMPT_ROLE");
    bytes32 public constant MFONE_DV_ADMIN_ROLE = keccak256("M_FONE_DEPOSIT_VAULT_ADMIN_ROLE");
    bytes32 public constant MFONE_RV_ADMIN_ROLE = keccak256("M_FONE_REDEMPTION_VAULT_ADMIN_ROLE");
    bytes32 public constant MFONE_GREENLISTED_ROLE = keccak256("GREENLISTED_ROLE");
    bytes32 public constant MFONE_GREENLIST_OPERATOR_ROLE = keccak256("GREENLIST_OPERATOR_ROLE");

    bytes32 public constant MGLOBAL_MINT_ROLE = keccak256("M_GLOBAL_MINT_OPERATOR_ROLE");
    bytes32 public constant MGLOBAL_BURN_ROLE = keccak256("M_GLOBAL_BURN_OPERATOR_ROLE");
    bytes32 public constant MGLOBAL_TOKEN_MANAGER_ROLE = keccak256("M_GLOBAL_TOKEN_MANAGER_ROLE");
    bytes32 public constant MGLOBAL_MIN_BALANCE_EXEMPT_ROLE = keccak256("M_GLOBAL_MIN_BALANCE_EXEMPT_ROLE");
    bytes32 public constant MGLOBAL_DV_ADMIN_ROLE = keccak256("M_GLOBAL_DEPOSIT_VAULT_ADMIN_ROLE");
    bytes32 public constant MGLOBAL_RV_ADMIN_ROLE = keccak256("M_GLOBAL_REDEMPTION_VAULT_ADMIN_ROLE");
    bytes32 public constant MGLOBAL_GREENLISTED_ROLE = keccak256("M_GLOBAL_GREENLISTED_ROLE");
    bytes32 public constant MGLOBAL_FEED_ADMIN_ROLE = keccak256("M_GLOBAL_DATA_FEED_ADMIN_ROLE");

    struct Deployment {
        address proxyAdmin;
        address accessControl;
        address pauseManager;
        address timelockManager;
        address mglobalFeed;
        address requestRedeemer;
        address mfoneDv;
        address mfoneRv;
        address mglobalDv;
        address mglobalRv;
    }

    /// @notice Deploy fork vaults/feed against live AC; upgrade live AC + mTokens in place.
    /// @dev Creates a fresh pre-funded `requestRedeemer` (no env). Does not set up a user.
    function deploy() public returns (Deployment memory d) {
        d.requestRedeemer = makeAddr("requestRedeemer");
        d.accessControl = LIVE_AC;

        // Script mode: broadcast CREATEs / deployer-signed txs from `--sender`.
        // Test mode: no wrapper — `new` / calls already originate from this contract.
        if (IS_SCRIPT) vm.startBroadcast();
        d.proxyAdmin = address(new ProxyAdmin());
        if (IS_SCRIPT) vm.stopBroadcast();

        // Live AC predates pause/timelock; upgrade it then attach managers (needed by new vaults).
        (d.pauseManager, d.timelockManager) = _upgradeLiveAccessControl(d.proxyAdmin);

        _begin(DEFAULT_ADMIN);
        _grantAdminRoles();
        MidasTimelockManager(d.timelockManager).initializeTimelock(address(1));
        _end();

        if (IS_SCRIPT) vm.startBroadcast();
        d.mglobalFeed = _deployMGlobalDataFeed(d.proxyAdmin, LIVE_AC);

        d.mfoneDv = _deployDepositVault(
            d.proxyAdmin,
            LIVE_AC,
            MFONE_DV_ADMIN_ROLE,
            MFONE_GREENLISTED_ROLE,
            MFONE,
            MFONE_FEED,
            MFONE_TOKENS_RECEIVER,
            0,
            10,
            MAX_INSTANT_SHARE_MFONE_DV
        );
        d.mfoneRv = _deployRedemptionVault(
            d.proxyAdmin,
            LIVE_AC,
            d.requestRedeemer,
            MFONE_RV_ADMIN_ROLE,
            MFONE_GREENLISTED_ROLE,
            MFONE,
            MFONE_FEED,
            MFONE_TOKENS_RECEIVER,
            1e18,
            100,
            MAX_INSTANT_SHARE_MFONE_RV
        );
        d.mglobalDv = _deployDepositVault(
            d.proxyAdmin,
            LIVE_AC,
            MGLOBAL_DV_ADMIN_ROLE,
            MGLOBAL_GREENLISTED_ROLE,
            MGLOBAL,
            d.mglobalFeed,
            MGLOBAL_DV_RECEIVER,
            1e18,
            0,
            MAX_INSTANT_SHARE_MGLOBAL
        );
        d.mglobalRv = _deployRedemptionVault(
            d.proxyAdmin,
            LIVE_AC,
            d.requestRedeemer,
            MGLOBAL_RV_ADMIN_ROLE,
            MGLOBAL_GREENLISTED_ROLE,
            MGLOBAL,
            d.mglobalFeed,
            MGLOBAL_RV_RECEIVER,
            1e18,
            50,
            MAX_INSTANT_SHARE_MGLOBAL
        );
        if (IS_SCRIPT) vm.stopBroadcast();

        // Live mTokens predating maxSupplyCap: upgrade + initializeV3 (reinitializer(3)).
        _upgradeLiveMToken({
            token: MFONE,
            contractAdminRole: MFONE_TOKEN_MANAGER_ROLE,
            minterRole: MFONE_MINT_ROLE,
            burnerRole: MFONE_BURN_ROLE,
            greenlistedRole: MFONE_GREENLISTED_ROLE,
            minBalanceExemptRole: MFONE_MIN_BALANCE_EXEMPT_ROLE,
            isPermissioned: true
        });
        _upgradeLiveMToken({
            token: MGLOBAL,
            contractAdminRole: MGLOBAL_TOKEN_MANAGER_ROLE,
            minterRole: MGLOBAL_MINT_ROLE,
            burnerRole: MGLOBAL_BURN_ROLE,
            greenlistedRole: MGLOBAL_GREENLISTED_ROLE,
            minBalanceExemptRole: MGLOBAL_MIN_BALANCE_EXEMPT_ROLE,
            isPermissioned: true
        });

        _begin(DEFAULT_ADMIN);
        _configureVaults(d.mfoneDv, d.mfoneRv, d.mglobalDv, d.mglobalRv);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MFONE_GREENLISTED_ROLE, d.requestRedeemer);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MGLOBAL_GREENLISTED_ROLE, d.requestRedeemer);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MFONE_MINT_ROLE, d.mfoneDv);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MFONE_BURN_ROLE, d.mfoneRv);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MGLOBAL_MINT_ROLE, d.mglobalDv);
        IMidasLiveAccessControl(LIVE_AC).grantRole(MGLOBAL_BURN_ROLE, d.mglobalRv);
        _end();

        _fundActors(d.requestRedeemer, d.mfoneRv, d.mglobalRv);
    }

    function _begin(address who) private {
        if (IS_SCRIPT) vm.startBroadcast(who);
        else vm.startPrank(who);
    }

    function _end() private {
        if (IS_SCRIPT) vm.stopBroadcast();
        else vm.stopPrank();
    }

    /// @dev Upgrade live AC to current impl (`initializeV2`) and attach pause/timelock managers.
    function _upgradeLiveAccessControl(address proxyAdmin)
        private
        returns (address pauseManager, address timelockManager)
    {
        bytes32[] memory userFacingRoles = new bytes32[](1);
        userFacingRoles[0] = MGLOBAL_GREENLISTED_ROLE;
        bytes memory initV2 = abi.encodeCall(MidasAccessControl.initializeV2, (0, userFacingRoles));

        if (IS_SCRIPT) vm.startBroadcast();
        address newAcImpl = address(new MidasAccessControl());
        if (IS_SCRIPT) vm.stopBroadcast();

        vm.deal(MIDAS_PROXY_ADMIN_OWNER, 1 ether);
        _begin(MIDAS_PROXY_ADMIN_OWNER);
        ProxyAdmin(MIDAS_PROXY_ADMIN).upgradeAndCall(
            ITransparentUpgradeableProxy(LIVE_AC), newAcImpl, initV2
        );
        _end();

        if (IS_SCRIPT) vm.startBroadcast();
        pauseManager = _deployProxy(
            proxyAdmin,
            address(new MidasPauseManager()),
            abi.encodeCall(MidasPauseManager.initialize, (LIVE_AC, uint32(0), uint32(0)))
        );

        address[] memory council = new address[](5);
        council[0] = address(uint160(uint256(keccak256("midas-v2-council0"))));
        council[1] = address(uint160(uint256(keccak256("midas-v2-council1"))));
        council[2] = address(uint160(uint256(keccak256("midas-v2-council2"))));
        council[3] = address(uint160(uint256(keccak256("midas-v2-council3"))));
        council[4] = address(uint160(uint256(keccak256("midas-v2-council4"))));

        timelockManager = _deployProxy(
            proxyAdmin,
            address(new MidasTimelockManager()),
            abi.encodeCall(MidasTimelockManager.initialize, (LIVE_AC, 10, council))
        );
        if (IS_SCRIPT) vm.stopBroadcast();

        _begin(DEFAULT_ADMIN);
        IMidasLiveAccessControl(LIVE_AC).initializeRelationships(timelockManager, pauseManager);
        _end();
    }

    /// @dev Caller must already be DEFAULT_ADMIN. Grants vault/feed/greenlist-operator roles on live AC.
    function _grantAdminRoles() private {
        IMidasLiveAccessControl ac = IMidasLiveAccessControl(LIVE_AC);
        ac.grantRole(MFONE_GREENLIST_OPERATOR_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MFONE_DV_ADMIN_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MFONE_RV_ADMIN_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MFONE_TOKEN_MANAGER_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MGLOBAL_DV_ADMIN_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MGLOBAL_RV_ADMIN_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MGLOBAL_FEED_ADMIN_ROLE, DEFAULT_ADMIN);
        ac.grantRole(MGLOBAL_TOKEN_MANAGER_ROLE, DEFAULT_ADMIN);
    }

    /// @dev Upgrade a live mToken proxy to current `mToken` and call `initializeV3`.
    function _upgradeLiveMToken(
        address token,
        bytes32 contractAdminRole,
        bytes32 minterRole,
        bytes32 burnerRole,
        bytes32 greenlistedRole,
        bytes32 minBalanceExemptRole,
        bool isPermissioned
    ) private {
        if (IS_SCRIPT) vm.startBroadcast();
        address newImpl = address(
            new mToken(contractAdminRole, minterRole, burnerRole, greenlistedRole, minBalanceExemptRole)
        );
        if (IS_SCRIPT) vm.stopBroadcast();

        address clawbackReceiver = address(uint160(uint256(keccak256(abi.encode("clawback", token)))));
        bytes memory initData = abi.encodeCall(
            mToken.initializeV3, (clawbackReceiver, type(uint256).max, isPermissioned, false)
        );

        vm.deal(MIDAS_PROXY_ADMIN_OWNER, 1 ether);

        _begin(MIDAS_PROXY_ADMIN_OWNER);
        ProxyAdmin(MIDAS_PROXY_ADMIN).upgradeAndCall(
            ITransparentUpgradeableProxy(token), newImpl, initData
        );
        _end();
    }

    function _deployMGlobalDataFeed(address proxyAdmin, address ac) private returns (address) {
        bytes memory initData = abi.encodeCall(
            DataFeed.initialize,
            (
                ac,
                MGLOBAL_UNDERLYING_AGGREGATOR,
                5_184_000, // 60 days, same as live adjusted feeds
                int256(90_000_000), // $0.90
                int256(130_000_000), // $1.30
                address(0) // no L2 sequencer check on mainnet
            )
        );
        return _deployProxy(proxyAdmin, address(new DataFeed(MGLOBAL_FEED_ADMIN_ROLE)), initData);
    }

    /// @dev Caller must already be DEFAULT_ADMIN (`_begin(DEFAULT_ADMIN)`).
    function _configureVaults(address mfoneDv, address mfoneRv, address mglobalDv, address mglobalRv)
        private
    {
        _addUsdcAndLimits(mfoneDv);
        _addUsdcAndLimits(mfoneRv);
        _addUsdcAndLimits(mglobalDv);
        _addUsdcAndLimits(mglobalRv);
        DepositVault(mfoneDv).setGreenlistEnable(true);
        RedemptionVault(mfoneRv).setGreenlistEnable(true);
        DepositVault(mglobalDv).setGreenlistEnable(true);
        RedemptionVault(mglobalRv).setGreenlistEnable(true);
    }

    function _addUsdcAndLimits(address vault) private {
        DepositVault(vault).addPaymentToken(USDC, USDC_FEED, 0, type(uint256).max, true);
        DepositVault(vault).setInstantLimitConfig(1 days, type(uint128).max);
    }

    function _fundActors(address requestRedeemer, address mfoneRv, address mglobalRv) private {
        deal(USDC, mfoneRv, REDEMPTION_LIQUIDITY_USDC);
        deal(USDC, mglobalRv, REDEMPTION_LIQUIDITY_USDC);
        deal(USDC, requestRedeemer, REDEMPTION_LIQUIDITY_USDC);

        _begin(requestRedeemer);
        IERC20(USDC).approve(mfoneRv, type(uint256).max);
        IERC20(USDC).approve(mglobalRv, type(uint256).max);
        _end();
    }

    function _deployDepositVault(
        address proxyAdmin,
        address ac,
        bytes32 adminRole,
        bytes32 greenlistedRole,
        address mTokenAddr,
        address mTokenFeed,
        address tokensReceiver,
        uint256 minAmount,
        uint256 instantFee,
        uint256 maxInstantShare
    ) private returns (address) {
        CommonVaultInitParams memory common = _commonParams(
            ac, mTokenAddr, mTokenFeed, tokensReceiver, minAmount, instantFee, maxInstantShare
        );
        DepositVaultInitParams memory dvParams = DepositVaultInitParams({
            minMTokenAmountForFirstDeposit: 0,
            maxAmountPerRequest: type(uint256).max
        });
        return _deployProxy(
            proxyAdmin,
            address(new DepositVault(adminRole, greenlistedRole)),
            abi.encodeCall(DepositVault.initialize, (common, dvParams))
        );
    }

    function _deployRedemptionVault(
        address proxyAdmin,
        address ac,
        address requestRedeemer,
        bytes32 adminRole,
        bytes32 greenlistedRole,
        address mTokenAddr,
        address mTokenFeed,
        address tokensReceiver,
        uint256 minAmount,
        uint256 instantFee,
        uint256 maxInstantShare
    ) private returns (address) {
        CommonVaultInitParams memory common = _commonParams(
            ac, mTokenAddr, mTokenFeed, tokensReceiver, minAmount, instantFee, maxInstantShare
        );
        RedemptionVaultInitParams memory rvParams = RedemptionVaultInitParams({
            requestRedeemer: requestRedeemer,
            loanLp: address(0),
            loanRepaymentAddress: address(0),
            loanSwapperVault: address(0),
            loanApr: 0
        });
        return _deployProxy(
            proxyAdmin,
            address(new RedemptionVault(adminRole, greenlistedRole)),
            abi.encodeCall(RedemptionVault.initialize, (common, rvParams))
        );
    }

    function _commonParams(
        address ac,
        address mTokenAddr,
        address mTokenFeed,
        address tokensReceiver,
        uint256 minAmount,
        uint256 instantFee,
        uint256 maxInstantShare
    ) private pure returns (CommonVaultInitParams memory) {
        return CommonVaultInitParams({
            variationTolerance: 900,
            minAmount: minAmount,
            instantFee: instantFee,
            ac: ac,
            sanctionsList: address(0),
            mToken: mTokenAddr,
            mTokenDataFeed: mTokenFeed,
            tokensReceiver: tokensReceiver,
            minInstantFee: 0,
            maxInstantFee: ONE_HUNDRED_PERCENT,
            maxInstantShare: maxInstantShare,
            maxApproveRequestId: type(uint256).max,
            sequentialRequestProcessing: false
        });
    }

    function _deployProxy(address proxyAdmin, address impl, bytes memory initData)
        private
        returns (address)
    {
        return address(new TransparentUpgradeableProxy(impl, proxyAdmin, initData));
    }
}
