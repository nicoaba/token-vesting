// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title TokenVesting
/// @author nicoaba
/// @notice Step vesting of a single ERC-20 for employees. Each vesting is split into 4 tranches of exactly 25% that
///         unlock 1, 2, 3 and 4 years (of 365 days) after `start`. The beneficiary registers each tranche with
///         `claim` during the 120-day window that opens at its unlock time, and later sends the registered tokens to
///         themselves with `withdraw`, which has no deadline. A tranche not registered inside its window expires and
///         belongs to the company.
/// @dev Implements SPEC.md (v3, 2026-11-28). Interpretations of points the spec leaves open:
///      - One vesting per beneficiary, ever: an address that already had a vesting can never get a second one, even
///        after the first one is fully settled (keeps every schedule immutable once created).
///      - `claim` reverts when no tranche is claimable, and `withdraw` reverts when the withdrawable balance is 0.
///        Both revert with `TokenVesting__NoVesting` for an address that has no vesting.
///      - The withdrawable balance is not stored: it is the amount of the registered tranches minus
///        `withdrawnAmount`, so it can never exceed what was registered.
///      Accepted risks (SPEC): the owner can revoke right before a tranche unlocks; a tranche not registered within
///      its window is lost to the employee; if the token pauses or blocklists the beneficiary, `withdraw` fails until
///      that is lifted, but registered tokens are not lost. Fee-on-transfer and rebasing tokens are out of scope;
///      `createVesting` reverts if the contract does not receive exactly `totalAmount`.
contract TokenVesting is Ownable2Step {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    /// @notice Stored vesting schedule of a beneficiary.
    /// @dev Bit `i` of each mask refers to tranche `i` (0-indexed; tranche 0 unlocks first). A tranche has at most
    ///      one bit set across the three masks, so each tranche is either registered for the beneficiary or returned
    ///      to the company, and never both.
    ///      `totalAmount == 0` means the address has no vesting. The vesting is revoked iff `revokedTranches != 0`.
    /// @param totalAmount Total tokens deposited for the beneficiary. Always a multiple of `TRANCHE_COUNT`.
    /// @param start Timestamp the schedule counts from. Tranche `i` unlocks at `start + (i + 1) * 365 days`.
    /// @param claimedTranches Bitmask of tranches registered by `claim`. Their tokens belong to the beneficiary
    ///        forever.
    /// @param revokedTranches Bitmask of tranches returned to the company by `revoke`.
    /// @param reclaimedTranches Bitmask of expired tranches returned to the company by `reclaimExpired`.
    /// @param withdrawnAmount Tokens already sent to the beneficiary by `withdraw`. Never more than the amount of
    ///        the registered tranches.
    struct VestingSchedule {
        uint256 totalAmount;
        uint64 start;
        uint8 claimedTranches;
        uint8 revokedTranches;
        uint8 reclaimedTranches;
        uint256 withdrawnAmount;
    }

    /// @notice Status of a tranche at the current block timestamp.
    /// @dev Locked, Claimable and Expired depend on time; Claimed, Revoked and Reclaimed are final, stored states.
    enum TrancheStatus {
        Locked, // block.timestamp < unlockTime
        Claimable, // unlockTime <= block.timestamp < unlockTime + CLAIM_WINDOW, not registered yet
        Expired, // block.timestamp >= unlockTime + CLAIM_WINDOW, not registered and not reclaimed yet
        Claimed, // registered by `claim`; its tokens are withdrawable or already withdrawn
        Revoked, // returned to the company by `revoke` before unlocking
        Reclaimed // returned to the company by `reclaimExpired` after expiring
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Number of tranches per vesting.
    uint256 public constant TRANCHE_COUNT = 4;

    /// @notice Time between `start` and the first unlock, and between consecutive unlocks (one 365-day year).
    uint256 public constant TRANCHE_INTERVAL = 365 days;

    /// @notice Length of the claim window that opens at each tranche's unlock time.
    uint256 public constant CLAIM_WINDOW = 120 days;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    /// @notice The ERC-20 vested by this contract, set once at deployment.
    IERC20 public immutable TOKEN;

    /// @dev Vesting schedule of each beneficiary.
    mapping(address beneficiary => VestingSchedule schedule) private _vestings;

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Emitted when the owner creates a vesting and deposits its tokens.
    /// @param beneficiary The employee who will be able to register and withdraw the tranches.
    /// @param totalAmount Total tokens deposited.
    /// @param start Timestamp the schedule counts from.
    event VestingCreated(address indexed beneficiary, uint256 totalAmount, uint64 start);

    /// @notice Emitted when a beneficiary registers one or more tranches. No tokens move.
    /// @param beneficiary The employee who registered the tranches.
    /// @param amount Tokens added to the beneficiary's withdrawable balance.
    /// @param tranches Bitmask of the tranches registered in this call.
    event TranchesClaimed(address indexed beneficiary, uint256 amount, uint8 tranches);

    /// @notice Emitted when a beneficiary withdraws their registered tokens.
    /// @param beneficiary The employee who received the tokens.
    /// @param amount Tokens transferred.
    event TokensWithdrawn(address indexed beneficiary, uint256 amount);

    /// @notice Emitted when the owner revokes a vesting and recovers the tranches not unlocked yet.
    /// @param beneficiary The employee whose vesting was revoked.
    /// @param amount Tokens returned to the owner.
    /// @param tranches Bitmask of the tranches revoked.
    event VestingRevoked(address indexed beneficiary, uint256 amount, uint8 tranches);

    /// @notice Emitted when the owner recovers expired, unregistered tranches.
    /// @param beneficiary The employee whose tranches expired.
    /// @param amount Tokens returned to the owner.
    /// @param tranches Bitmask of the tranches reclaimed in this call.
    event ExpiredTranchesReclaimed(address indexed beneficiary, uint256 amount, uint8 tranches);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @notice The token address is zero or has no code.
    error TokenVesting__InvalidToken(address token);

    /// @notice The beneficiary is the zero address or this contract.
    error TokenVesting__InvalidBeneficiary(address beneficiary);

    /// @notice `totalAmount` is zero.
    error TokenVesting__InvalidAmount();

    /// @notice `totalAmount` is not a multiple of `TRANCHE_COUNT`, so the tranches cannot be exactly 25% each.
    error TokenVesting__AmountNotMultipleOfTrancheCount(uint256 totalAmount);

    /// @notice `start` is earlier than the current block timestamp.
    error TokenVesting__StartInPast(uint64 start, uint256 currentTime);

    /// @notice The beneficiary already has (or had) a vesting.
    error TokenVesting__VestingAlreadyExists(address beneficiary);

    /// @notice The address has no vesting.
    error TokenVesting__NoVesting(address beneficiary);

    /// @notice The contract did not receive exactly `totalAmount` tokens (e.g. fee-on-transfer token).
    error TokenVesting__TransferAmountMismatch(uint256 expected, uint256 received);

    /// @notice No tranche is claimable (can be registered) right now.
    error TokenVesting__NothingToClaim(address beneficiary);

    /// @notice The beneficiary has no registered tokens left to withdraw.
    error TokenVesting__NothingToWithdraw(address beneficiary);

    /// @notice The vesting was already revoked.
    error TokenVesting__AlreadyRevoked(address beneficiary);

    /// @notice Every tranche is already unlocked, so there is nothing left to revoke.
    error TokenVesting__NothingToRevoke(address beneficiary);

    /// @notice No tranche is expired and unregistered right now.
    error TokenVesting__NothingToReclaim(address beneficiary);

    /// @notice The tranche index is not in [0, TRANCHE_COUNT).
    error TokenVesting__InvalidTrancheIndex(uint256 index);

    /// @notice Renouncing ownership is disabled.
    error TokenVesting__RenounceOwnershipDisabled();

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @param token The ERC-20 to vest. Cannot be changed later.
    /// @param initialOwner The company address that will own the contract.
    constructor(IERC20 token, address initialOwner) Ownable(initialOwner) {
        if (address(token).code.length == 0) revert TokenVesting__InvalidToken(address(token));
        TOKEN = token;
    }

    /*//////////////////////////////////////////////////////////////
                            OWNER FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Creates the vesting of `beneficiary` and pulls `totalAmount` tokens from the owner.
    /// @dev The owner must have approved this contract for at least `totalAmount` tokens.
    /// @param beneficiary The employee who will be able to register and withdraw the tranches.
    /// @param totalAmount Total tokens to vest, in the token's smallest unit. Must be more than zero and a multiple
    ///        of `TRANCHE_COUNT`; each tranche gets exactly `totalAmount / TRANCHE_COUNT`.
    /// @param start Timestamp the schedule counts from. Must be >= `block.timestamp`.
    function createVesting(address beneficiary, uint256 totalAmount, uint64 start) external onlyOwner {
        if (beneficiary == address(0) || beneficiary == address(this)) {
            revert TokenVesting__InvalidBeneficiary(beneficiary);
        }
        if (totalAmount == 0) revert TokenVesting__InvalidAmount();
        if (totalAmount % TRANCHE_COUNT != 0) revert TokenVesting__AmountNotMultipleOfTrancheCount(totalAmount);
        // Validator timestamp drift (seconds) is negligible against 365-day/120-day periods.
        // forge-lint: disable-next-line(block-timestamp)
        if (start < block.timestamp) revert TokenVesting__StartInPast(start, block.timestamp);
        if (_vestings[beneficiary].totalAmount != 0) revert TokenVesting__VestingAlreadyExists(beneficiary);

        _vestings[beneficiary] = VestingSchedule({
            totalAmount: totalAmount,
            start: start,
            claimedTranches: 0,
            revokedTranches: 0,
            reclaimedTranches: 0,
            withdrawnAmount: 0
        });
        emit VestingCreated(beneficiary, totalAmount, start);

        uint256 balanceBefore = TOKEN.balanceOf(address(this));
        TOKEN.safeTransferFrom(msg.sender, address(this), totalAmount);
        uint256 received = TOKEN.balanceOf(address(this)) - balanceBefore;
        if (received != totalAmount) revert TokenVesting__TransferAmountMismatch(totalAmount, received);
    }

    /// @notice Revokes the vesting of `beneficiary` and sends every tranche not unlocked yet to the owner.
    /// @dev Tranches already unlocked are untouched: registered ones stay with the beneficiary forever, the ones
    ///      inside their window stay claimable and, once expired, can be recovered with `reclaimExpired`. Can only be
    ///      called once per vesting.
    /// @param beneficiary The employee whose vesting is revoked.
    function revoke(address beneficiary) external onlyOwner {
        VestingSchedule storage vesting = _getExistingVesting(beneficiary);
        if (vesting.revokedTranches != 0) revert TokenVesting__AlreadyRevoked(beneficiary);

        (uint256 amount, uint8 tranches) = _sumTranches(vesting, TrancheStatus.Locked);
        if (amount == 0) revert TokenVesting__NothingToRevoke(beneficiary);

        vesting.revokedTranches = tranches;
        emit VestingRevoked(beneficiary, amount, tranches);

        TOKEN.safeTransfer(msg.sender, amount);
    }

    /// @notice Sends every expired, unregistered tranche of `beneficiary` to the owner.
    /// @dev Registered tranches are never touched, even after their window has closed.
    /// @param beneficiary The employee whose expired tranches are recovered.
    function reclaimExpired(address beneficiary) external onlyOwner {
        VestingSchedule storage vesting = _getExistingVesting(beneficiary);

        (uint256 amount, uint8 tranches) = _sumTranches(vesting, TrancheStatus.Expired);
        if (amount == 0) revert TokenVesting__NothingToReclaim(beneficiary);

        vesting.reclaimedTranches |= tranches;
        emit ExpiredTranchesReclaimed(beneficiary, amount, tranches);

        TOKEN.safeTransfer(msg.sender, amount);
    }

    /// @notice Disabled. Without an owner, revoked and expired tranches could never be recovered.
    function renounceOwnership() public pure override {
        revert TokenVesting__RenounceOwnershipDisabled();
    }

    /*//////////////////////////////////////////////////////////////
                         BENEFICIARY FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Registers every tranche of the caller that is unlocked, not registered yet and inside its claim
    ///         window, and adds its tokens to the caller's withdrawable balance. Moves no tokens.
    /// @dev Once registered, a tranche belongs to the caller forever: neither `revoke` nor `reclaimExpired` can take
    ///      it. Call `withdraw` to receive the tokens.
    function claim() external {
        VestingSchedule storage vesting = _getExistingVesting(msg.sender);

        (uint256 amount, uint8 tranches) = _sumTranches(vesting, TrancheStatus.Claimable);
        if (amount == 0) revert TokenVesting__NothingToClaim(msg.sender);

        vesting.claimedTranches |= tranches;
        emit TranchesClaimed(msg.sender, amount, tranches);
    }

    /// @notice Sends the caller their whole withdrawable balance (registered tokens not withdrawn yet).
    /// @dev Has no deadline. If the token pauses or blocklists the caller, this reverts until that is lifted, and the
    ///      balance stays withdrawable.
    function withdraw() external {
        VestingSchedule storage vesting = _getExistingVesting(msg.sender);

        uint256 amount = _withdrawableAmount(vesting);
        if (amount == 0) revert TokenVesting__NothingToWithdraw(msg.sender);

        vesting.withdrawnAmount += amount;
        emit TokensWithdrawn(msg.sender, amount);

        TOKEN.safeTransfer(msg.sender, amount);
    }

    /*//////////////////////////////////////////////////////////////
                             VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the stored schedule of `beneficiary`.
    /// @dev Returns an all-zero struct if the address has no vesting.
    /// @param beneficiary The employee to query.
    /// @return schedule The stored vesting schedule.
    function getVestingSchedule(address beneficiary) external view returns (VestingSchedule memory schedule) {
        return _vestings[beneficiary];
    }

    /// @notice Returns the amount `beneficiary` could register by calling `claim` right now.
    /// @param beneficiary The employee to query.
    /// @return amount Tokens currently claimable (0 if the address has no vesting).
    function claimableAmount(address beneficiary) external view returns (uint256 amount) {
        (amount,) = _sumTranches(_vestings[beneficiary], TrancheStatus.Claimable);
    }

    /// @notice Returns the amount `beneficiary` has already registered with `claim`, withdrawn or not.
    /// @param beneficiary The employee to query.
    /// @return amount Tokens already registered (0 if the address has no vesting).
    function claimedAmount(address beneficiary) external view returns (uint256 amount) {
        (amount,) = _sumTranches(_vestings[beneficiary], TrancheStatus.Claimed);
    }

    /// @notice Returns the amount `beneficiary` would receive by calling `withdraw` right now.
    /// @dev Does not check whether the token would accept the transfer (e.g. while it is paused).
    /// @param beneficiary The employee to query.
    /// @return amount Registered tokens not withdrawn yet (0 if the address has no vesting).
    function withdrawableAmount(address beneficiary) external view returns (uint256 amount) {
        return _withdrawableAmount(_vestings[beneficiary]);
    }

    /// @notice Returns the amount `beneficiary` has already received through `withdraw`.
    /// @param beneficiary The employee to query.
    /// @return amount Tokens already withdrawn (0 if the address has no vesting).
    function withdrawnAmount(address beneficiary) external view returns (uint256 amount) {
        return _vestings[beneficiary].withdrawnAmount;
    }

    /// @notice Returns the details of one tranche of `beneficiary`.
    /// @param beneficiary The employee to query.
    /// @param index Tranche index in [0, TRANCHE_COUNT); tranche 0 unlocks first.
    /// @return amount Tokens in the tranche.
    /// @return unlockTime First timestamp at which the tranche can be registered.
    /// @return expiryTime First timestamp at which the tranche is expired (`unlockTime + CLAIM_WINDOW`).
    /// @return status Status of the tranche at the current block timestamp.
    function getTranche(address beneficiary, uint256 index)
        external
        view
        returns (uint256 amount, uint256 unlockTime, uint256 expiryTime, TrancheStatus status)
    {
        if (index >= TRANCHE_COUNT) revert TokenVesting__InvalidTrancheIndex(index);
        VestingSchedule memory vesting = _getExistingVesting(beneficiary);

        amount = _trancheAmount(vesting.totalAmount);
        unlockTime = _unlockTime(vesting.start, index);
        expiryTime = unlockTime + CLAIM_WINDOW;
        status = _trancheStatus(vesting, index);
    }

    /*//////////////////////////////////////////////////////////////
                           PRIVATE FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @dev Returns the stored vesting of `beneficiary`, reverting if it does not exist.
    function _getExistingVesting(address beneficiary) private view returns (VestingSchedule storage vesting) {
        vesting = _vestings[beneficiary];
        if (vesting.totalAmount == 0) revert TokenVesting__NoVesting(beneficiary);
    }

    /// @dev Registered tokens of `vesting` not withdrawn yet. `withdraw` only ever raises `withdrawnAmount` up to the
    ///      registered amount, so the subtraction cannot underflow.
    function _withdrawableAmount(VestingSchedule memory vesting) private view returns (uint256) {
        (uint256 registered,) = _sumTranches(vesting, TrancheStatus.Claimed);
        return registered - vesting.withdrawnAmount;
    }

    /// @dev Sums the amounts of the tranches of `vesting` that are currently in `status` and returns their bitmask.
    function _sumTranches(VestingSchedule memory vesting, TrancheStatus status)
        private
        view
        returns (uint256 amount, uint8 tranches)
    {
        uint256 trancheAmount = _trancheAmount(vesting.totalAmount);
        for (uint256 i; i < TRANCHE_COUNT; ++i) {
            if (_trancheStatus(vesting, i) == status) {
                amount += trancheAmount;
                tranches |= _trancheBit(i);
            }
        }
    }

    /// @dev Status of tranche `index` of `vesting` at the current block timestamp.
    function _trancheStatus(VestingSchedule memory vesting, uint256 index) private view returns (TrancheStatus) {
        uint8 bit = _trancheBit(index);
        if ((vesting.claimedTranches & bit) != 0) return TrancheStatus.Claimed;
        if ((vesting.revokedTranches & bit) != 0) return TrancheStatus.Revoked;
        if ((vesting.reclaimedTranches & bit) != 0) return TrancheStatus.Reclaimed;

        // Validator timestamp drift (seconds) is negligible against 365-day/120-day periods.
        uint256 unlockTime = _unlockTime(vesting.start, index);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < unlockTime) return TrancheStatus.Locked;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < unlockTime + CLAIM_WINDOW) return TrancheStatus.Claimable;
        return TrancheStatus.Expired;
    }

    /// @dev Tokens in each tranche. `createVesting` only accepts multiples of `TRANCHE_COUNT`, so the division is
    ///      exact and the four tranches add up to exactly `totalAmount`.
    function _trancheAmount(uint256 totalAmount) private pure returns (uint256) {
        return totalAmount / TRANCHE_COUNT;
    }

    /// @dev Unlock timestamp of tranche `index`. Computed in uint256, so it cannot overflow for any uint64 `start`.
    function _unlockTime(uint64 start, uint256 index) private pure returns (uint256) {
        return uint256(start) + (index + 1) * TRANCHE_INTERVAL;
    }

    /// @dev Bitmask with only the bit of tranche `index` set. Callers always pass `index < TRANCHE_COUNT` (4), so
    ///      `1 << index` is at most 8 and the downcast to uint8 is lossless.
    function _trancheBit(uint256 index) private pure returns (uint8) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint8(1 << index);
    }
}
