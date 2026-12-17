// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.35;

import { MockERC20 } from "./MockERC20.sol";

/// @notice The genesis REP token: a MockERC20 with the one function Zoltar reads from REPv2 beyond ERC-20.
/// @dev Zoltar can't burn REPv2: it moves it to a burn address, so the total supply never falls and stands for
///      the theoretical supply. Mint the whole supply before the Zoltar mock is deployed: it reads it once.
contract MockGenesisRepToken is MockERC20 {
    constructor(string memory _name, string memory _symbol) MockERC20(_name, _symbol) { }

    function getTotalTheoreticalSupply() external view returns (uint256) {
        return totalSupply();
    }
}
