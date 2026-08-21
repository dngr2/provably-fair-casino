# Provably-Fair Casino Primitives

A **reference implementation** of provably-fair, on-chain casino game mechanics:
a house-bankroll vault plus four games (dice + coinflip + European roulette +
3-reel slots) built on a commit-reveal + future-blockhash randomness pattern.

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
| `src/games/Roulette.sol` | European single-zero roulette (37 pockets `0..36`): straight-up, red/black, even/odd, low/high, dozen and column bets at standard payouts. |
| `src/games/Slots.sol` | 3-reel slot machine: a weighted 6-symbol reel strip, per-symbol three-of-a-kind paytable up to a `1000×` jackpot, structural `8.06%` house edge. |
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

## Roulette (European, single-zero)

`src/games/Roulette.sol` reuses the **same** `HouseBankroll` vault and the
**same** `CommitRevealGame` commit → reveal → resolve (| void) lifecycle as Dice
and CoinFlip — it is just another registered game. A spin resolves to a uniform
pocket in `[0, 36]` via `keccak256(clientSeed, blockhash(targetBlock), betId) %
37`; the bet's max payout is reserved from the bankroll at bet time, so LP
exposure is bounded exactly, and settle/refund/void-on-expiry work identically to
the other games.

Unlike Dice/CoinFlip, roulette does **not** shave a configurable `edgeBps` off
the multiplier. Its house edge is **structural**: the wheel has 37 pockets but
every bet pays as if there were 36. The multipliers are the standard European
ones (total return = `stake × multiplier`):

| Bet type | Selection | Odds | Win pockets | Multiplier |
| --- | --- | --- | --- | --- |
| Straight-up | a number `0..36` | 35:1 | 1 / 37 | `stake × 36` |
| Red / Black | — | 1:1 | 18 / 37 | `stake × 2` |
| Even / Odd | — | 1:1 | 18 / 37 | `stake × 2` |
| Low (1–18) / High (19–36) | — | 1:1 | 18 / 37 | `stake × 2` |
| Dozen (1–12, 13–24, 25–36) | `0/1/2` | 2:1 | 12 / 37 | `stake × 3` |
| Column (`p%3==1 / ==2 / ==0`) | `0/1/2` | 2:1 | 12 / 37 | `stake × 3` |

The single **`0`** pocket loses every even-money, dozen and column bet, and wins
only a straight-up bet placed on `0`. For **every** bet type the expected return
is identical:

```
E[return] = P(win) × multiplier × stake = (k/37) × (36/k) × stake = (36/37) × stake
```

so the house keeps `1/37 = 2.7027…%` of every wagered chip regardless of bet
type. This is verified by a statistical test over many resolved spins with varied
seeds (house-favorable for each bet family) plus an all-pockets check of the win
predicate. (`edgeBps` is fixed at a nominal `270` bps for reference only and is
not used in the payout math — the edge lives in the 37th pocket. Split / street /
corner bets are intentionally omitted to keep the reference focused.)

> The compliance framing is unchanged: roulette is an open-source **reference /
> research primitive**, play-money chips, no operator custody / fiat / KYC.
> Deploying it to accept real-money wagers from the public may require gambling
> licensing and KYC/AML in your jurisdiction — **the deployer's responsibility,
> not this code's.**

---

## Slots (3-reel)

`src/games/Slots.sol` reuses the **same** `HouseBankroll` vault and the **same**
`CommitRevealGame` commit → reveal → resolve (| void) lifecycle — just another
registered game. A spin resolves the shared RNG into one 256-bit word, splits it
into **three independent 64-bit slices** (one per reel), and maps each slice
through a **weighted reel strip** (`STRIP = 100` stops) to one of six symbols.
Every symbol's per-reel probability is therefore explicit and publicly known:

| Symbol | id | weight | per-reel probability | stop range |
| --- | --- | --- | --- | --- |
| Cherry | 0 | 30 | 0.30 | `[0, 30)` |
| Lemon | 1 | 25 | 0.25 | `[30, 55)` |
| Bell | 2 | 20 | 0.20 | `[55, 75)` |
| Bar | 3 | 15 | 0.15 | `[75, 90)` |
| Seven | 4 | 8 | 0.08 | `[90, 98)` |
| Diamond | 5 | 2 | 0.02 | `[98, 100)` |

**Paytable** (total return = `stake × multiplier`; only the single best line
pays):

| Combo | multiplier | per-spin probability |
| --- | --- | --- |
| 3× Diamond (**jackpot**) | `1000` | `0.02³ = 8.0e-6` |
| 3× Seven | `200` | `0.08³ = 5.12e-4` |
| 3× Bar | `50` | `0.15³ = 3.375e-3` |
| 3× Bell | `20` | `0.20³ = 8.0e-3` |
| 3× Lemon | `10` | `0.25³ = 1.5625e-2` |
| 3× Cherry | `5` | `0.30³ = 2.70e-2` |
| exactly two Cherries | `1` (money-back push) | `3·0.30²·0.70 = 0.189` |

Three cherries score as the 5× line, so a triple always strictly beats a pair.

**RTP / house edge (computed, house-favorable).** Expected return per staked chip
is `Σ probability × multiplier`:

```
RTP = 8e-6·1000 + 5.12e-4·200 + 3.375e-3·50 + 8e-3·20
    + 1.5625e-2·10 + 2.70e-2·5 + 0.189·1
    = 4597 / 5000 = 0.9194   (91.94%)

house edge = 1 − RTP = 403 / 5000 = 0.0806   (8.06%, i.e. 806 bps)
```

Like roulette, the edge is **structural** — it lives in the gap between the
paytable multipliers and the symbol probabilities, not in a shaved `edgeBps`
(fixed at a nominal `806` bps for reference only). Because a spin can land
anything from `0` up to the `1000×` jackpot, **every spin reserves exactly
`1000 × stake`** (the top jackpot) from the bankroll at bet time, bounding LP
exposure to the worst case; resolve then settles the actual combo payout (always
`≤` the reserved gross), and void-on-expiry refunds the stake and releases the
reservation exactly once. Both the RTP-is-house-favorable property and the
symbol distribution matching the weight table are verified by statistical tests
over many resolved spins with varied seeds.

> The compliance framing is unchanged: slots is an open-source **reference /
> research primitive**, play-money chips, no operator custody / fiat / KYC.
> Deploying it to accept real-money wagers from the public may require gambling
> licensing and KYC/AML in your jurisdiction — **the deployer's responsibility,
> not this code's.**

---

## Testing

```bash
forge fmt --check
forge build --sizes          # all contracts < EIP-170 (24,576 B)
forge test
```

132 tests cover: vault accounting and access control; the exposure/max-bet caps;
withdrawals respecting reservations; reentrancy on settle/resolve via a malicious
chip; full dice/coinflip/roulette/slots lifecycles including win/loss/void/refund;
the exact house edge (Dice/CoinFlip) and the structural edge (Roulette per bet
type; Slots per paytable); each roulette bet type and each slots combo paying
its exact multiplier on a win and losing on a loss, and reservation == exact max
payout (Slots reserves the `1000×` jackpot, settles the variable combo payout);
statistical win-frequency / house-edge checks and, for slots, a symbol-distribution
check matching the weight table; the provably-fair guarantees (house can't grind,
neither party alone controls the outcome, commitment binding,
reveal-precedes-entropy); and **three stateful solvency invariants** — the generic
bankroll handler, a roulette handler, and a slots handler driving real
commit-reveal bets through the shared vault.

All three solvency invariants are proven **non-hollow**: they run under
`fail-on-revert = true` (pinned inline) with **12,800 calls and 0 reverts** each,
the game handlers making thousands of real `openBet` / `resolveAll` / `voidAll`
calls with live reservations open at check time. Mutations — failing to release a
reservation on settle, breaking a payout multiplier, breaking the `0`-loses logic,
or breaking a slots symbol mapping — each make a test fail.

```bash
# prove the invariants are not hollow (generic bankroll + roulette + slots handlers)
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --match-contract BankrollSolvencyTest
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --match-contract RouletteSolvencyTest
FOUNDRY_INVARIANT_FAIL_ON_REVERT=true forge test --match-contract SlotsSolvencyTest
```

---

## Deploy (reference / testnet)

```bash
PRIVATE_KEY=0x... forge script script/Deploy.s.sol --rpc-url <RPC> --broadcast
```

Deploys the chip, the bankroll, and all four games (dice, coinflip, roulette,
slots), and registers the games. This wires up **play-money** contracts. See the
compliance framing at the top.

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

## European roulette (v3)

Added `src/games/Roulette.sol` as a third game on the **same** bankroll and the
**same** `CommitRevealGame` base — no new randomness, custody or accounting path.
Straight-up (35:1), red/black, even/odd, low/high (1:1), and dozen/column (2:1)
bets; the max payout is reserved at bet time so LP exposure stays bounded, and
the single-zero edge is structural (paying 36 on a 37-pocket wheel → `1/37`
house edge, identical across all bet types — verified statistically per type).
A dedicated roulette solvency invariant (`RouletteSolvencyTest`) drives real
commit-reveal roulette bets through the shared vault under
`fail_on_revert = true` (12,800 calls, 0 reverts, live reservations at check
time). Suite: 64 -> 102 tests, all green; eight solvency invariants total.

---

## 3-reel slots (v4)

Added `src/games/Slots.sol` as a fourth game on the **same** bankroll and the
**same** `CommitRevealGame` base. A spin splits one RNG word into three
independent reel slices, maps each through a weighted 6-symbol strip
(Cherry/Lemon/Bell/Bar/Seven/Diamond), and scores a per-symbol three-of-a-kind
paytable (`5×…1000×`) plus a two-cherry money-back push. The edge is
**structural** — the gap between multipliers and symbol probabilities — giving a
computed **RTP of 91.94% (8.06% house edge)**; see the Slots section above for
the full weight/paytable tables and the RTP derivation.

Because a spin's payout ranges from `0` to the `1000×` jackpot, this is the first
game with **variable** payouts, so the shared base grew one hook: `resolve` now
calls an overridable `_resolveOutcome` (default = the existing binary
win-gross/lose-0, unchanged for Dice/CoinFlip/Roulette) which Slots overrides to
settle the exact combo payout — always `≤` the reserved jackpot gross, so
solvency is untouched. A dedicated `SlotsSolvencyTest` drives real commit-reveal
spins (jackpot-sized reservations, variable settlements) through the shared vault
under `fail_on_revert = true` (12,800 calls, 0 reverts). Statistical tests confirm
the house edge is favorable and the symbol distribution matches the weight table.
Suite: 102 -> 132 tests, all green; twelve solvency invariants total.

---

## License

MIT. See `LICENSE`.
