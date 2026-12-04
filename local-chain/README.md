# Local test chain

A local Ethereum chain (Ganache) for trying CheeseKeeper without real money.

```powershell
cd local-chain
npm install          # once
npm run chain        # Ganache on 0.0.0.0:8545, chain id 1337
```

`--wallet.deterministic` gives the same 10 accounts with 1000 test ETH each
on every start. The first one (`0x90F8bf6A479f320ead074411a4B0e7944Ea8c9C1`)
is the faucet used by the app's *Get 10 test ETH* button and by the fund
script. These keys are public: never use them on a real network.

Note: Ganache keeps its state in memory; restarting it resets all balances.
On Node.js newer than 20 it prints a µWS warning and falls back to a slower
built-in server; that is harmless.

## Connect the app

| App runs on | RPC URL (Settings → Blockchain node) |
|---|---|
| Android emulator | `http://10.0.2.2:8545` (default) |
| Physical phone, same Wi-Fi | `http://<PC IPv4 from ipconfig>:8545` |
| Browser build on this PC | `http://127.0.0.1:8545` (default) |

For a physical phone allow the port once (admin PowerShell):

```powershell
New-NetFirewallRule -DisplayName "Ganache 8545" -Direction Inbound -Protocol TCP -LocalPort 8545 -Action Allow
```

Check from the phone's browser: `http://<PC IP>:8545` should load (an empty
or error page means it is reachable).

## Fund an address

```powershell
npm run fund -- 0xYourCheeseKeeperAddress        # 10 ETH
npm run fund -- 0xYourCheeseKeeperAddress 2.5    # custom amount
```

Set `RPC_URL` to use another node. The script refuses to run on anything but
chain id 1337/31337.

## Other dev nodes

Hardhat (`npx hardhat node`, chain id 31337) and Anvil (`anvil`, 31337) also
work: the app treats both ids as local dev chains and uses the node's first
unlocked account as the faucet.
