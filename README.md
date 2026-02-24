# n0ir contracts

Solidity smart contracts powering the n0ir protocol.

## Contracts

### FeeVaultV2

Upgradeable (UUPS) wrapper around ERC4626 yield vaults that enforces a transparent 10% performance fee **on profits only**. Users never pay fees on their principal.

**Key properties:**
- Users can always withdraw directly — no lock-ups, no admin override
- Fee is calculated on-chain via FIFO cost basis tracking, fully auditable
- Owner cannot recover underlying assets or vault shares (`recoverToken` explicitly blocks both)
- Supports multiple vault types: standard ERC4626, Euler (via EVC), Compound v3, and Moonwell
- Reentrancy-protected deposits and withdrawals

### FeeVaultFactoryV2

Upgradeable factory that deploys and manages FeeVault proxies. One FeeVault per underlying yield vault, created via `createFeeVault()` or batch deployed.

### N0IRStaking

Staking contract for $N0IR using the [Synthetix reward distribution model](https://github.com/Synthetixio/synthetix/blob/develop/contracts/StakingRewards.sol). Stake tokens, earn rewards proportionally, unstake with a configurable cooldown period.

**Key properties:**
- Proportional reward distribution based on staked balance
- 14-day default cooldown on unstaking (configurable by owner, minimum 1 day)
- Reward periods funded by the owner via `notifyRewardAmount()`
- Cancel pending unstake to re-stake without losing reward accrual

## Architecture

```
User deposits USDC
       |
   FeeVault (proxy)
       |
   Underlying Yield Vault (Morpho, Euler, Compound, Moonwell, etc.)
       |
   On withdrawal: profit calculated via FIFO cost basis
       |
   10% of profit -> fee recipient
   90% of profit + principal -> user
```

## Security

- All core functions are protected with reentrancy guards
- UUPS upgrade authority is restricted to the contract owner
- Fee rate is a constant (1000 bps = 10%) — cannot be changed without a contract upgrade
- Emergency token recovery explicitly blocks underlying asset and vault share extraction

## License

MIT
