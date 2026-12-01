// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundaiton, 2025.
pragma solidity ^0.8.23;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";
import {ICreditManagerV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditManagerV3.sol";
import {ICreditAccountV3} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditAccountV3.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OptionalCall} from "@gearbox-protocol/core-v3/contracts/libraries/OptionalCall.sol";

import {BaseCompressor} from "./BaseCompressor.sol";
import {IDepositSubcompressor} from "../interfaces/IDepositSubcompressor.sol";
import {IDepositCompressor} from "../interfaces/IDepositCompressor.sol";
import {
    DepositableAsset,
    RequestableDeposit,
    ClaimableDeposit,
    PendingDeposit,
    DepositStatus
} from "../types/DepositInfo.sol";
import {DepositLib} from "../types/DepositInfo.sol";

import {AP_DEPOSIT_COMPRESSOR} from "../libraries/Literals.sol";
import {VersionInfo} from "../types/VersionInfo.sol";

contract DepositCompressor is BaseCompressor, Ownable {
    using DepositLib for DepositableAsset[];
    using DepositLib for RequestableDeposit[];
    using DepositLib for ClaimableDeposit[];
    using DepositLib for PendingDeposit[];
    using EnumerableSet for EnumerableSet.UintSet;
    using EnumerableSet for EnumerableSet.Bytes32Set;

    uint256 public constant version = 3_10;
    bytes32 public constant contractType = AP_DEPOSIT_COMPRESSOR;

    mapping(bytes32 cType => VersionInfo) internal compressorVersionInfo;
    EnumerableSet.Bytes32Set internal compressorTypesSet;

    mapping(bytes32 => bytes32) public depositableTypeToCompressorType;

    mapping(bytes32 => mapping(uint256 => uint256)) public depositableTypeToSpecificCompressorVersion;

    mapping(bytes32 => mapping(uint256 => address)) public compressorTypeToCompressor;

    constructor(address _owner, address addressProvider_) BaseCompressor(addressProvider_) {
        _transferOwnership(_owner);
    }

    function getDepositableAssets(address creditManager) public view returns (DepositableAsset[] memory) {
        uint256 collateralTokensCount = ICreditManagerV3(creditManager).collateralTokensCount();

        DepositableAsset[] memory depositableAssets = new DepositableAsset[](0);

        for (uint256 i = 0; i < collateralTokensCount; i++) {
            address token = ICreditManagerV3(creditManager).getTokenByMask(1 << i);
            address compressor = _getCompressorForToken(token);

            if (compressor == address(0)) {
                continue;
            }

            DepositableAsset[] memory assets =
                IDepositSubcompressor(compressor).getDepositableAssets(creditManager, token);
            depositableAssets = depositableAssets.concat(assets);
        }

        return depositableAssets;
    }

    function getCurrentDeposits(address creditAccount)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory)
    {
        address creditManager = ICreditAccountV3(creditAccount).creditManager();

        uint256 collateralTokensCount = ICreditManagerV3(creditManager).collateralTokensCount();

        ClaimableDeposit[] memory claimableDeposits = new ClaimableDeposit[](0);
        PendingDeposit[] memory pendingDeposits = new PendingDeposit[](0);

        for (uint256 i = 0; i < collateralTokensCount; i++) {
            address token = ICreditManagerV3(creditManager).getTokenByMask(1 << i);
            address compressor = _getCompressorForToken(token);

            if (compressor == address(0) || IERC20(token).balanceOf(creditAccount) <= 1) {
                continue;
            }

            (ClaimableDeposit[] memory cdCurrent, PendingDeposit[] memory pdCurrent) =
                IDepositSubcompressor(compressor).getCurrentDeposits(creditAccount, token);

            claimableDeposits = claimableDeposits.concat(cdCurrent);
            pendingDeposits = pendingDeposits.concat(pdCurrent);
        }

        return (claimableDeposits.filterEmpty(), pendingDeposits.filterEmpty());
    }

    function getExternalAccountCurrentDeposits(address depositToken, address account)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory)
    {
        address compressor = _getCompressorForToken(depositToken);
        if (compressor == address(0)) {
            return (new ClaimableDeposit[](0), new PendingDeposit[](0));
        }

        return IDepositSubcompressor(compressor).getExternalAccountCurrentDeposits(account, depositToken);
    }

    function getExternalAccountCurrentDeposits(address[] memory depositTokens, address account)
        external
        view
        returns (ClaimableDeposit[] memory, PendingDeposit[] memory)
    {
        ClaimableDeposit[] memory claimableDeposits = new ClaimableDeposit[](0);
        PendingDeposit[] memory pendingDeposits = new PendingDeposit[](0);

        for (uint256 i = 0; i < depositTokens.length; i++) {
            address compressor = _getCompressorForToken(depositTokens[i]);
            if (compressor == address(0)) {
                return (new ClaimableDeposit[](0), new PendingDeposit[](0));
            }

            (ClaimableDeposit[] memory cdCurrent, PendingDeposit[] memory pdCurrent) =
                IDepositSubcompressor(compressor).getExternalAccountCurrentDeposits(account, depositTokens[i]);
            claimableDeposits = claimableDeposits.concat(cdCurrent);
            pendingDeposits = pendingDeposits.concat(pdCurrent);
        }

        return (claimableDeposits.filterEmpty(), pendingDeposits.filterEmpty());
    }

    function getDepositRequestResult(address creditAccount, address token, address depositToken, uint256 amount)
        external
        view
        returns (RequestableDeposit memory deposit)
    {
        return _getDepositRequestResult(creditAccount, token, depositToken, amount, new bytes(0));
    }

    function getDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes calldata extraData
    ) external view returns (RequestableDeposit memory deposit) {
        return _getDepositRequestResult(creditAccount, token, depositToken, amount, extraData);
    }

    /// @notice Resolves the deposit phantom for `token` (mToken) and quotes a deposit of `amount` payment tokens.
    function getDepositRequestResult(address creditAccount, address token, uint256 amount)
        external
        view
        returns (RequestableDeposit memory deposit)
    {
        address creditManager = ICreditAccountV3(creditAccount).creditManager();
        (address depositToken, address paymentToken) = _getDepositTokenForToken(creditManager, token);
        return _getDepositRequestResult(creditAccount, paymentToken, depositToken, amount, new bytes(0));
    }

    function _getDepositRequestResult(
        address creditAccount,
        address token,
        address depositToken,
        uint256 amount,
        bytes memory extraData
    ) internal view returns (RequestableDeposit memory deposit) {
        uint256 balance = IERC20(token).balanceOf(creditAccount);

        if (balance < amount) {
            amount = balance;
        }

        address compressor = _getCompressorForToken(depositToken);

        if (compressor != address(0)) {
            deposit = IDepositSubcompressor(compressor)
                .getDepositRequestResult(creditAccount, token, depositToken, amount, extraData);
        }

        return deposit;
    }

    function setSubcompressor(address subcompressor) external onlyOwner {
        bytes32 cType = IVersion(subcompressor).contractType();
        uint256 ver = IVersion(subcompressor).version();

        compressorTypeToCompressor[IVersion(subcompressor).contractType()][IVersion(subcompressor).version()] =
            subcompressor;

        VersionInfo storage info = compressorVersionInfo[cType];
        if (ver > info.latest) info.latest = ver;
        uint256 majorVersion = _getMajorVersion(ver);
        if (ver > info.latestByMajor[majorVersion]) info.latestByMajor[majorVersion] = ver;
        uint256 minorVersion = _getMinorVersion(ver);
        if (ver > info.latestByMinor[minorVersion]) info.latestByMinor[minorVersion] = ver;
        info.versionsSet.add(ver);
        compressorTypesSet.add(cType);
    }

    function getDepositStatus(address[] memory depositors) external view returns (DepositStatus[] memory) {
        DepositStatus[] memory statuses = new DepositStatus[](depositors.length);
        for (uint256 i = 0; i < depositors.length; i++) {
            statuses[i] = getDepositStatus(depositors[i]);
        }
        return statuses;
    }

    function getDepositStatus(address depositor) public view returns (DepositStatus) {
        (bool success, bytes memory result) =
            OptionalCall.staticCallOptionalSafe(depositor, abi.encodeWithSignature("gateway()"), 100_000);
        if (!success || result.length != 32) return DepositStatus.NULL;
        address gateway = abi.decode(result, (address));

        (success, result) =
            OptionalCall.staticCallOptionalSafe(gateway, abi.encodeWithSignature("phantomToken()"), 100_000);
        if (!success || result.length != 32) return DepositStatus.NULL;
        address phantomToken = abi.decode(result, (address));

        address compressor = _getCompressorForToken(phantomToken);
        if (compressor == address(0)) return DepositStatus.NULL;

        return IDepositSubcompressor(compressor).getDepositStatus(depositor);
    }

    function setDepositableTypeToCompressorType(bytes32 depositableType, bytes32 compressorType) external onlyOwner {
        depositableTypeToCompressorType[depositableType] = compressorType;
    }

    function setDepositableVersionToSpecificCompressorVersion(
        bytes32 depositableType,
        uint256 depositableVersion,
        uint256 compressorVersion
    ) external onlyOwner {
        depositableTypeToSpecificCompressorVersion[depositableType][depositableVersion] = compressorVersion;
    }

    function _getDepositTokenForToken(address creditManager, address token)
        internal
        view
        returns (address depositToken, address paymentToken)
    {
        DepositableAsset[] memory depositableAssets = getDepositableAssets(creditManager);

        for (uint256 i = 0; i < depositableAssets.length; i++) {
            if (depositableAssets[i].token == token) {
                return (depositableAssets[i].depositPhantomToken, depositableAssets[i].underlying);
            }
        }

        return (address(0), address(0));
    }

    function _getCompressorForToken(address token) internal view returns (address) {
        (bytes32 cType, uint256 cVersion) = _getContractTypeAndVersion(token);
        bytes32 compressorType = depositableTypeToCompressorType[cType];
        uint256 specificVersion = depositableTypeToSpecificCompressorVersion[cType][cVersion];
        if (specificVersion != 0) {
            return compressorTypeToCompressor[compressorType][specificVersion];
        } else {
            uint256 minorVersion = _getMinorVersion(cVersion);
            return compressorTypeToCompressor[compressorType][_getLatestPatchVersion(compressorType, minorVersion)];
        }
    }

    function _getLatestPatchVersion(bytes32 cType, uint256 minorVersion) internal view returns (uint256 ver) {
        ver = compressorVersionInfo[cType].latestByMinor[_getMinorVersion(minorVersion)];
    }

    function _getMajorVersion(uint256 ver) internal pure returns (uint256) {
        return ver - ver % 100;
    }

    function _getMinorVersion(uint256 ver) internal pure returns (uint256) {
        return ver - ver % 10;
    }

    function _getContractTypeAndVersion(address phantomToken) internal view returns (bytes32 cType, uint256 cVersion) {
        (bool success, bytes memory result) =
            OptionalCall.staticCallOptionalSafe(phantomToken, abi.encodeCall(IVersion.contractType, ()), 100_000);

        if (success) {
            cType = abi.decode(result, (bytes32));
        } else {
            cType = bytes32(0);
        }

        (success, result) =
            OptionalCall.staticCallOptionalSafe(phantomToken, abi.encodeCall(IVersion.version, ()), 100_000);
        if (success) {
            cVersion = abi.decode(result, (uint256));
        } else {
            cVersion = 0;
        }

        return (cType, cVersion);
    }
}
