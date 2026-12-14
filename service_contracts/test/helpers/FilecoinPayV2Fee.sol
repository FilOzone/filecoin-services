// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.37;

// Mirrors FilecoinPayV2's _creditWithFee: 1/50 of each payout to the auction for FIL, WFIL and USDFC, 1/25 otherwise.

/// @param lowFeeToken whether the token pays 1/50 (native FIL, WFIL, USDFC) rather than 1/25
function payV2Fee(uint256 amount, bool lowFeeToken) pure returns (uint256) {
    return amount / (lowFeeToken ? 50 : 25);
}

/// @dev The fee on a payout in USDFC or native FIL
function payV2Fee(uint256 amount) pure returns (uint256) {
    return payV2Fee(amount, true);
}

/// @param lowFeeToken whether the token pays 1/50 (native FIL, WFIL, USDFC) rather than 1/25
function afterPayV2Fee(uint256 amount, bool lowFeeToken) pure returns (uint256) {
    return amount - payV2Fee(amount, lowFeeToken);
}

/// @dev What the payee keeps of a payout in USDFC or native FIL
function afterPayV2Fee(uint256 amount) pure returns (uint256) {
    return afterPayV2Fee(amount, true);
}
