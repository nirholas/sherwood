# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

Sherwood is halt-aware lending against tokenized equities on Robinhood Chain (`eip155:4663`): Foundry contracts, a TypeScript SDK, and a reporter, keeper, read API and web app. Read [README.md](README.md) first, then the doc that matches your change in `docs/` (`oracle.md`, `halts.md`, `markets.md`, `baskets.md`, `deployment.md`, `architecture.md`).

## Layout

| Path | What it is |
|---|---|
| `contracts/` | Foundry project (Solidity): `SherwoodOracle`, `SherwoodMarket`, `SherwoodFactory`, `KinkedIrm`, `SherwoodBasket`, `SherwoodBasketOracle`. Tests in `contracts/test`, deploy scripts in `contracts/script`, vendored `forge-std` and `solady` in `contracts/lib` |
| `packages/sdk/` | `@sherwood/sdk`: typed client, generated asset registry (`src/assets.ts`), risk math. Tests in `packages/sdk/test` |
| `apps/reporter/` | Fetches equity quotes, signs them, posts a quorum to the oracle |
| `apps/keeper/` | Liquidation bot that respects the halt shield |
| `apps/api/` | Read-only API that also serves `apps/web` |
| `apps/web/` | Landing page and app, plain HTML and JS, no bundler |
| `scripts/` | `discover-pools.mjs`, `emit-abis.mjs`, `e2e.mjs`, `demo.mjs` |
| `plugins/sherwood/`, `.claude-plugin/` | Claude Code plugin with a skill for reading Sherwood markets |

## Setup and commands

pnpm workspace (`pnpm@10`) plus Foundry. The root package is private; nothing is published to npm.

| Task | Command |
|---|---|
| install | `pnpm install` |
| build TypeScript | `pnpm build` |
| TypeScript tests (vitest) | `pnpm test` |
| build contracts | `pnpm forge:build` |
| contract tests | `pnpm forge:test` (fork tests in `Fork.t.sol` need `RHC_RPC_URL`) |
| end to end on a fork | `pnpm e2e` |
| whole stack locally | `pnpm demo` (needs `anvil`; `-- --check` asserts every surface and exits) |
| regenerate asset registry | `pnpm discover` (reads the live chain, rewrites `packages/sdk/src/assets.ts`) |
| regenerate ABIs | `pnpm abis` |

## Rules specific to this repo

- `packages/sdk/src/assets.ts` is generated. Never hand-edit it; run `pnpm discover`.
- The SDK risk math mirrors the contracts. If you change a formula in `contracts/src`, change the SDK math and its tests in the same commit.
- `SherwoodMarket` has no owner, upgrade path or pause by design. Do not add one.
- The oracle's attested quote only bounds the TWAP and never sets the price. Keep that property.
- Never commit private keys. `DEPLOYER_KEY`, `KEEPER_PRIVATE_KEY` and `REPORTER_PRIVATE_KEYS` come from the environment. Deploy scripts broadcast real transactions only with `--broadcast`, so never add that flag on someone else's behalf. The keeper and reporter have a `DRY_RUN` mode; use it when testing against a live RPC.
- Prefer a fork (`pnpm demo`, `pnpm e2e`) over mainnet for anything that sends transactions.
- Contract changes need a Foundry test; SDK and app changes need a vitest test beside the existing ones.

## Conventions

- Commit messages follow Conventional Commits (`type(scope): summary`), matching the history.
- Keep `README.md` and `docs/` accurate when behaviour, commands or configuration change.
- No TODO comments, stubs, placeholder data or commented-out code.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/sherwood/issues
- Security issues: report privately at https://github.com/nirholas/sherwood/security/advisories/new, never in a public issue.
