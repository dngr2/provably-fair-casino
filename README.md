# Provably-Fair Casino Primitives

A **reference implementation** of provably-fair, on-chain casino game mechanics:
a house-bankroll vault plus two games (dice + coinflip) built on a commit-reveal
+ future-blockhash randomness pattern.

> **This is an open-source reference / research primitive, MIT-licensed. It is
> NOT an operated gambling service.** There is no fiat on-ramp, no operator
> taking custody of public funds, no KYC/identity handling, and no
> geofencing/detection features. Bets use a plain ERC-20 "chip" test token
> (play-money).
>
> Reference implementation of provably-fair game mechanics for study and
> integration. Not a gambling service; **deploying this to accept real-money
> wagers from the public may require gambling licensing and KYC/AML in your
> jurisdiction — that is the deployer's responsibility, not this code's.**

---

## What's here

| Contract | Role |
| --- | --- |
| `src/HouseBankroll.sol` | ERC-4626 vault. LPs deposit the chip token to *become the house*; they earn the edge on losing bets and pay winning bets. Games are registered by the owner and `reserve`/`settle`/`refund` potential payouts against the pooled liquidity, under hard exposure caps. |
| `src/games/CommitRevealGame.sol` | Shared base: the commit → reveal → resolve (\| void) lifecycle and the provably-fair randomness. |
| `src/games/Dice.sol` | "Roll under": pick a target in `[1,99]`, win if a uniform roll in `[0,99]` is below it. |
| `src/games/CoinFlip.sol` | Heads/tails at (near) even money. |
| `src/ChipToken.sol` | Play-money ERC-20 with a permissionless faucet. Not money. |

---

## The provably-fair mechanism (and its trust boundary)

A resolved bet's outcome is a deterministic, publicly re-computable function:

```
outcome = keccak256(clientSeed, blockhash(targetBlock), betId)
```

The lifecycle is **commit → reveal → resolve**, and the *ordering* is the whole
trick:

1. **Commit (bet).** The player picks a secret `clientSeed` and submits only its
   hash `keccak256(player, clientSeed)`, together with the wager. The stake is
   pulled into the bankroll and the maximum payout is reserved. A `targetBlock`
   is fixed to a block **strictly after** the reveal deadline.
2. **Reveal.** The player reveals `clientSeed` *before* `targetBlock` is mined.
   Because the entropy block does not exist yet, **the outcome is still unknown
   to everyone at reveal time.**
3. **Resolve.** Once `targetBlock` is mined, anyone can resolve. The outcome is
   mixed from the now-public seed and `blockhash(targetBlock)`.

Why this is fair:

- **The house cannot bias or grind.** The house has *no secret input at all*.
  It never learns `clientSeed` until the public reveal, and it has no parameter
  that feeds the outcome. Every resolve reproduces the public function above.
- **The player cannot grind.** The seed is committed first (can't be changed —
  keccak binding) and revealed before the entropy block exists, so the player
  cannot pick a favourable seed after seeing the entropy, and cannot selectively
  abort a losing bet (at reveal time nobody knows the result).
- **Neither party alone controls it.** Change the seed → the outcome changes.
  Change the blockhash → the outcome changes. Both are required.

### Honest limitation — read this

The randomness ultimately draws on a **block hash**, which the proposer of
`targetBlock` can influence within the ~256-block window by choosing whether to
publish a block (a 1-bit grind per block). This is the classic blockhash-RNG
weakness.

**Therefore this construction is suitable for LOW-STAKES / REFERENCE use only.**
A production, high-value casino **must** source randomness from a VRF (e.g.
Chainlink VRF) instead of a blockhash. This repo is a study of the mechanics and
the bankroll accounting, **not** a hardened randomness oracle.

### No stuck funds

If the player never reveals, or the entropy block ages out of the 256-block
blockhash horizon before anyone resolves, the bet is **voided** and the stake
refunded, releasing the reservation. Every void decision point is either before
the outcome is known (missed reveal) or after the entropy is irrecoverable
(expiry), so voiding is never a profitable abort.

> Note: because a player may cancel (not reveal) before the entropy block with
> no penalty, a production deployment would take a rake or require a bond to
> disincentivise idle reservations. That is out of scope for this reference.

---

## Bankroll safety caps

All chips live in the vault. The core safety property is **solvency**:

```
chip.balanceOf(bankroll) >= totalReserved     (always)
```

It is enforced structurally, not just tested:

- **`maxBetBps`** — a single bet may not reserve more than this fraction of
  assets, so one bet can't drain the LPs.
- **`maxExposureBps` (≤ 100%)** — aggregate outstanding reserved payout may not
  exceed this fraction of assets *at reservation time*. With the cap ≤ 100%,
  reserved payout can never exceed the vault's own balance.
- **Withdrawals respect reservations.** `maxWithdraw` / `maxRedeem` are capped at
  the unreserved (`freeAssets`) balance, and `_withdraw` hard-reverts any
  withdrawal that would dip the balance below `totalReserved`. LPs can never pull
  funds committed to open bets.
- **Games can never overpay.** `settle`/`refund` can pay at most the reserved
  gross for that bet, and only the game that opened a reservation can close it.

Inflation defense: the vault uses OpenZeppelin ERC-4626 virtual shares/assets
plus a `_decimalsOffset()` of 6, neutralising the first-depositor share-inflation
grief. `SafeERC20` + `ReentrancyGuard` throughout.

### Trust boundary of the bankroll

Registered games are **trusted, owner-vetted contracts**; they report each bet's
stake and payout and the vault does not re-derive game outcomes. The safety caps
bound the worst case regardless: even a buggy game cannot make the vault
insolvent or let a player extract more than a bet's reserved payout.

---

## House edge

Both games apply the edge by shaving the payout multiplier and **rounding in the
house's favour** (floor):

- Dice: `grossPayout = stake * (10000 - edgeBps) / (100 * target)`
- CoinFlip: `grossPayout = stake * (10000 - edgeBps) / 5000`

For both, the expected per-bet return is `-stake * edgeBps / 10000`: the house
keeps `edgeBps` of every wagered chip in expectation.

---

## Testing

```bash
forge fmt --check
forge build --sizes          # all contracts < EIP-170 (24,576 B)
forge test
```

61 tests cover: vault accounting and access control; the exposure/max-bet caps;
withdrawals respecting reservations; reentrancy on settle via a malicious chip;
full dice/coinflip lifecycles including win/loss/void/refund; the exact house
edge; a statistical win-frequency check over many resolved bets; the
provably-fair guarantees (house can't grind, neither party alone controls the
outcome, commitment binding, reveal-precedes-entropy); and a **stateful solvency
invariant**.

The solvency invariant is proven **non-hollow**: it runs under
`fail-on-revert = true` (pinned inline) with **12,800 calls and 0 reverts**, and
a mutation that fails to release a reservation on settle makes it fail
(`balance < totalReserved`).

```bash
# prove the invariant is not hollow
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --match-contract BankrollSolvencyTest
```

---

## Deploy (reference / testnet)

```bash
PRIVATE_KEY=0x... forge script script/Deploy.s.sol --rpc-url <RPC> --broadcast
```

Deploys the chip, the bankroll, and both games, and registers the games. This
wires up **play-money** contracts. See the compliance framing at the top.

---

## Deep dive (v2)

A second, adversarial pass focused on the two places LP funds can leak: the
bankroll accounting and the reservation lifecycle.

**One genuine bug, fixed.** `settle` and `refund` were gated by `onlyGame`,
which checks *current* registration. But `deregisterGame` is documented to leave
a game's open bets settleable "so no funds get stuck." The two contradicted each
other: deregistering a game while it held an open bet made `resolve`/`voidBet`
revert with `NotGame`, so that reservation could **never** be released —
`totalReserved` stayed inflated and the backing LP funds were locked forever.
Fix: `settle`/`refund` no longer require current registration. They are already
restricted to the reservation's originating game (`r.game == msg.sender`), and
reservations can only be *created* by a registered game (`reserve` keeps
`onlyGame`), so a deregistered game can wind its open bets down but cannot open
new ones. Regression tests `test_deregisteredGame_canStillResolveOpenBet` /
`_canStillVoidOpenBet` fail before the fix (`NotGame`) and pass after;
`_cannotOpenNewReservation` pins the retained restriction.

**Everything else audited sound.** The solvency invariant
(`balance >= totalReserved`) is structural: every reserve re-checks against live
`totalAssets`, `maxExposureBps <= 10000` keeps `totalReserved <= balance`, and
both settle and refund shrink the balance by no more than they shrink
`totalReserved`. Double-release is blocked (`r.open`), settle-above-reserve is
blocked (`PayoutExceedsReserved`), resolve/void are mutually exclusive by
`Status`, and both blockhash edges (current block, aged-out) are guarded. Payout
math floors in the house's favour for all Dice targets and CoinFlip, so realised
EV is always `-edgeBps` for the player. Reentrancy is covered on every mutating
path. Coverage was expanded (deregistration lifecycle) and a mutation check
(`settle` decrementing by `payout` instead of `r.gross`) is caught by
`invariant_reservedMatchesGhost` and the loss-accounting unit test.

Suite: 61 -> 64 tests, all green; four solvency invariants at 12,800 calls each,
0 reverts under `fail_on_revert = true`.

---

## License

MIT. See `LICENSE`.
