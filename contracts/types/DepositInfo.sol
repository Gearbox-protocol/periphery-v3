// SPDX-License-Identifier: MIT
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2025.
pragma solidity ^0.8.23;

import {MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";

struct DepositOutput {
    address token;
    bool isDelayed;
    uint256 amount;
}

/// @dev `token` is the mToken being acquired; `underlying` is the payment token spent.
struct DepositableAsset {
    address token;
    address depositPhantomToken;
    address underlying;
    uint256 depositLength;
    uint256 maxDeposits;
}

struct RequestableDeposit {
    address token;
    uint256 amountIn;
    DepositOutput[] outputs;
    MultiCall[] requestCalls;
    uint256 claimableAt;
}

struct ClaimableDeposit {
    address token;
    address depositPhantomToken;
    uint256 depositTokenSpent;
    DepositOutput[] outputs;
    MultiCall[] claimCalls;
    address depositor;
    bytes extraData;
}

struct PendingDeposit {
    address token;
    address depositPhantomToken;
    DepositOutput[] expectedOutputs;
    uint256 claimableAt;
    address depositor;
    bytes extraData;
}

enum DepositStatus {
    NULL,
    PENDING,
    CLAIMABLE,
    CLAIMED
}

library DepositLib {
    function push(DepositableAsset[] memory w, DepositableAsset memory asset)
        internal
        pure
        returns (DepositableAsset[] memory)
    {
        DepositableAsset[] memory newDepositableAssets = new DepositableAsset[](w.length + 1);
        for (uint256 i = 0; i < w.length; i++) {
            newDepositableAssets[i] = w[i];
        }
        newDepositableAssets[w.length] = asset;
        return newDepositableAssets;
    }

    function concat(DepositableAsset[] memory w0, DepositableAsset[] memory w1)
        internal
        pure
        returns (DepositableAsset[] memory)
    {
        DepositableAsset[] memory newDepositableAssets = new DepositableAsset[](w0.length + w1.length);
        for (uint256 i = 0; i < w0.length; i++) {
            newDepositableAssets[i] = w0[i];
        }
        for (uint256 i = 0; i < w1.length; i++) {
            newDepositableAssets[w0.length + i] = w1[i];
        }
        return newDepositableAssets;
    }

    function concat(RequestableDeposit[] memory w0, RequestableDeposit[] memory w1)
        internal
        pure
        returns (RequestableDeposit[] memory)
    {
        RequestableDeposit[] memory deposits = new RequestableDeposit[](w0.length + w1.length);
        for (uint256 i = 0; i < w0.length; i++) {
            deposits[i] = w0[i];
        }
        for (uint256 i = 0; i < w1.length; i++) {
            deposits[w0.length + i] = w1[i];
        }
        return deposits;
    }

    function push(ClaimableDeposit[] memory w, ClaimableDeposit memory deposit)
        internal
        pure
        returns (ClaimableDeposit[] memory)
    {
        ClaimableDeposit[] memory newClaimableDeposits = new ClaimableDeposit[](w.length + 1);
        for (uint256 i = 0; i < w.length; i++) {
            newClaimableDeposits[i] = w[i];
        }
        newClaimableDeposits[w.length] = deposit;
        return newClaimableDeposits;
    }

    function concat(ClaimableDeposit[] memory w0, ClaimableDeposit[] memory w1)
        internal
        pure
        returns (ClaimableDeposit[] memory)
    {
        ClaimableDeposit[] memory deposits = new ClaimableDeposit[](w0.length + w1.length);
        for (uint256 i = 0; i < w0.length; i++) {
            deposits[i] = w0[i];
        }
        for (uint256 i = 0; i < w1.length; i++) {
            deposits[w0.length + i] = w1[i];
        }
        return deposits;
    }

    function push(PendingDeposit[] memory w, PendingDeposit memory deposit)
        internal
        pure
        returns (PendingDeposit[] memory)
    {
        PendingDeposit[] memory newPendingDeposits = new PendingDeposit[](w.length + 1);
        for (uint256 i = 0; i < w.length; i++) {
            newPendingDeposits[i] = w[i];
        }
        newPendingDeposits[w.length] = deposit;
        return newPendingDeposits;
    }

    function concat(PendingDeposit[] memory w0, PendingDeposit[] memory w1)
        internal
        pure
        returns (PendingDeposit[] memory)
    {
        PendingDeposit[] memory deposits = new PendingDeposit[](w0.length + w1.length);
        for (uint256 i = 0; i < w0.length; i++) {
            deposits[i] = w0[i];
        }
        for (uint256 i = 0; i < w1.length; i++) {
            deposits[w0.length + i] = w1[i];
        }
        return deposits;
    }

    function filterEmpty(PendingDeposit[] memory pendingDeposits)
        internal
        pure
        returns (PendingDeposit[] memory)
    {
        PendingDeposit[] memory filteredPendingDeposits = new PendingDeposit[](0);
        for (uint256 i = 0; i < pendingDeposits.length; i++) {
            if (pendingDeposits[i].expectedOutputs.length > 0) {
                for (uint256 j = 0; j < pendingDeposits[i].expectedOutputs.length; j++) {
                    if (pendingDeposits[i].expectedOutputs[j].amount > 0) {
                        filteredPendingDeposits = push(filteredPendingDeposits, pendingDeposits[i]);
                        break;
                    }
                }
            }
        }

        return filteredPendingDeposits;
    }

    function filterEmpty(ClaimableDeposit[] memory claimableDeposits)
        internal
        pure
        returns (ClaimableDeposit[] memory)
    {
        ClaimableDeposit[] memory filteredClaimableDeposits = new ClaimableDeposit[](0);
        for (uint256 i = 0; i < claimableDeposits.length; i++) {
            if (claimableDeposits[i].outputs.length > 0) {
                for (uint256 j = 0; j < claimableDeposits[i].outputs.length; j++) {
                    if (claimableDeposits[i].outputs[j].amount > 0) {
                        filteredClaimableDeposits = push(filteredClaimableDeposits, claimableDeposits[i]);
                        break;
                    }
                }
            }
        }

        return filteredClaimableDeposits;
    }
}
