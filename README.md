# Token Vesting

[![CI](https://github.com/nicoaba/token-vesting/actions/workflows/test.yml/badge.svg)](https://github.com/nicoaba/token-vesting/actions)

An ERC-20 vesting contract that rewards employees for staying with a company. The company locks tokens for an employee, and they unlock in **4 yearly tranches of 25%**. Each tranche must be claimed within a **120-day window**; otherwise it expires and returns to the company.

Built with Foundry and OpenZeppelin. Specified by me, generated with AI, then audited and tested by me (see [AI-assisted development](#ai-assisted-development)).

## How it works

```
start ──► +365d: tranche 1 ──► +730d: tranche 2 ──► +1095d: tranche 3 ──► +1460d: tranche 4
              └─ 120-day claim window per tranche ─┘
```

Each tranche moves through these states:

| State | Meaning |
|---|---|
| `Locked` | Not unlocked yet. The company can revoke it. |
| `Claimable` | Unlocked and inside its 120-day window. The employee can register it. |
| `Claimed` | Registered by the employee. Belongs to them forever. |
| `Expired` | Window closed without a claim. The company can reclaim it. |

### Functions

| Function | Caller | Description |
|---|---|---|
| `createVesting(beneficiary, totalAmount, start)` | Owner | Creates a vesting and pulls `totalAmount` tokens from the owner. `totalAmount` must be a non-zero multiple of 4 and `start` cannot be in the past. |
| `claim()` | Beneficiary | Registers every tranche that is unlocked and inside its window. **Moves no tokens.** |
| `withdraw()` | Beneficiary | Transfers the caller's whole registered, unwithdrawn balance. No deadline. |
| `revoke(beneficiary)` | Owner | Returns the tranches that are still `Locked`. Unlocked tranches are never touched. |
| `reclaimExpired(beneficiary)` | Owner | Returns the tranches that expired without being claimed. |
| `renounceOwnership()` | — | Disabled: without an owner, revoked and expired tokens could never be recovered. |

View functions (callable by anyone): `getVestingSchedule`, `getTranche`, `claimableAmount`, `claimedAmount`, `withdrawableAmount`, `withdrawnAmount`.

## Design decisions

- **Claim and withdraw are separate steps.** `claim` only records the employee's right to a tranche; `withdraw` transfers the tokens later, with no deadline. If the token is paused or blocklists the employee during the window, the employee still keeps what they earned. (This fixes finding #1 below.)
- **`totalAmount` must be a multiple of 4.** Every tranche is exactly 25%: no rounding remainder, no zero-value tranches.
- **Ownable2Step, `renounceOwnership` disabled.** Ownership transfers require the new owner to accept, so a typo cannot lose control of the contract.
- **A year is 365 days.** No calendar months and no leap-year adjustment; simple and predictable.
- **One vesting per beneficiary**, immutable once created.
- **Checks-Effects-Interactions** in every state-changing function, `SafeERC20` for all transfers, custom errors (`TokenVesting__X`) and an event for every state change.

### Accepted risks

- The company can revoke right before a tranche unlocks.
- An employee who does not claim within 120 days loses that tranche.
- If the token pauses or blocklists the beneficiary, `withdraw` fails until that is lifted. Registered tokens are not lost.
- Fee-on-transfer and rebasing tokens are out of scope.

## Security review

The review was done in three passes, in this order:

| Pass | Scope | Result |
|---|---|---|
| Manual review | Entry points and access control, CEI, the tranche bitmask, invariants | No findings |
| Slither 0.11.6 | Static analysis | 12 results, 0 real issues (all library code, accepted timestamp use or false positives) |
| `solidity-auditor` (AI multi-agent) | Logic, external token behavior, edge cases, invariant fuzzing (25,600 calls) | 1 finding + 6 leads |

**Finding #1 — Token pause or blocklist makes employees lose earned tranches (fixed).**
In v2, `claim` transferred tokens directly. If the token (e.g. USDC) paused transfers or blocklisted the employee during the 120-day window, `claim` reverted, the window closed and the company could reclaim tokens the employee had already earned. **Fix:** split `claim` (register) from `withdraw` (pay, no deadline).

**Leads closed by one change.** Four leads came from rounding (`totalAmount` not divisible by 4: remainder in the last tranche, zero-value tranches). Requiring a multiple of 4 removes all of them.

**Lesson learned:** my manual review covered the contract's internal logic but not the behavior of the external token. When a contract integrates a token, the token is a dependency with its own rules (pause, blocklist, fees, rebasing).

## Testing

16 tests (unit + fuzz), all passing.

```bash
forge test
forge test -vvv   # with traces
```

Coverage includes: creation and token pull, claim before unlock, claim and withdraw, withdraw after the window, tranche expiration and reclaim, double claim, revoke limited to locked tranches, access control, input validation, ownership (two-step transfer, renounce disabled), exact claim-window boundaries, and a fuzz test checking that a full schedule always pays exactly `totalAmount`.

## Deployment (Sepolia)

| | Address |
|---|---|
| TokenVesting | [`0xC3B5dA18141DE1d15ee5ee6FddEB2cFe5136dca1`](https://sepolia.etherscan.io/address/0xC3B5dA18141DE1d15ee5ee6FddEB2cFe5136dca1) |
| Vested token (test ERC-20) | [`0x90896C28adaD6AD86dCc5a358529A2069DBE68b0`](https://sepolia.etherscan.io/address/0x90896C28adaD6AD86dCc5a358529A2069DBE68b0) |

A real vesting was created on-chain: [`createVesting` transaction](https://sepolia.etherscan.io/tx/0x77c5dec635d2f1989ce0b538a0f5a41c260e5bbfe5b81ec8736df8eba5738bca).

Deploy it yourself:

```bash
export TOKEN_ADDRESS=0x...   # ERC-20 to vest
export VESTING_OWNER=0x...   # company address (double-check it: initial ownership is single-step)
forge script script/DeployTokenVesting.s.sol:DeployTokenVesting --rpc-url $RPC_URL --account <keystore> --broadcast
```

## AI-assisted development

This project follows a deliberate workflow to use AI without outsourcing understanding:

1. **Spec by me.** I wrote the specification ([SPEC.md](SPEC.md)): actors, rules, invariants, out-of-scope items and accepted risks. It went through three versions.
2. **Code generated by AI.** [Claude Code](https://claude.com/claude-code) generated the contract from the spec.
3. **Manual audit by me first**, before running any tool.
4. **Tool-assisted review** (Slither, `solidity-auditor`), then compared what each tool found that I missed, and why.
5. **Spec updated and code regenerated** to fix the finding (v3).
6. **Tests written by me.**

## Built with

- Solidity 0.8.38, [Foundry](https://book.getfoundry.sh/)
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts): `SafeERC20`, `Ownable2Step`

## Author

Nicolás Ariel Bartoli — [GitHub @nicoaba](https://github.com/nicoaba)
