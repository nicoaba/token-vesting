// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TokenVesting} from "../src/TokenVesting.sol";

/// @title DeployTokenVesting
/// @notice Deploys TokenVesting for an existing ERC-20.
/// @dev Required environment variables:
///      - TOKEN_ADDRESS: the ERC-20 to vest (immutable after deployment).
///      - VESTING_OWNER: the company address (EOA or multisig) that will own the contract. Ownership is set directly
///        in the constructor (not two-step), so double-check this address.
///      Example:
///      TOKEN_ADDRESS=0x... VESTING_OWNER=0x... forge script script/DeployTokenVesting.s.sol:DeployTokenVesting \
///          --rpc-url $RPC_URL --account <keystore-name> --broadcast
contract DeployTokenVesting is Script {
    /// @notice Entry point for `forge script`: reads the parameters from the environment and deploys.
    /// @return vesting The deployed TokenVesting.
    function run() external returns (TokenVesting vesting) {
        address token = vm.envAddress("TOKEN_ADDRESS");
        address initialOwner = vm.envAddress("VESTING_OWNER");
        vesting = deploy(token, initialOwner);
    }

    /// @notice Deploys TokenVesting with explicit parameters (also usable from tests).
    /// @param token The ERC-20 to vest.
    /// @param initialOwner The company address that will own the contract.
    /// @return vesting The deployed TokenVesting.
    function deploy(address token, address initialOwner) public returns (TokenVesting vesting) {
        vm.startBroadcast();
        vesting = new TokenVesting(IERC20(token), initialOwner);
        vm.stopBroadcast();
    }
}
