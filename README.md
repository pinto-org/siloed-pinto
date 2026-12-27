
<img src="./assets/sPINTO.png" alt="sPinto logo" width="120" />

# Siloed Pinto

sPinto is an ERC-4626 vault that holds Pinto Deposits in the Silo. Its `claim()` operation Mows Grown Stalk, Plants Earned Pinto and processes Flood proceeds. The automated keeper calls `claim()` at most once an hour during Rain or while Flood proceeds remain to be claimed or sold.

## Quoting deposits and withdrawals

In version 1.1.0, new depositors pay for a share of value that existing holders have earned but cannot yet redeem. Entry pricing includes unvested Pinto and the vault’s valuation of unsold Flood proceeds, including proceeds from former Wells. Exit pricing uses assets available for redemption.

Use the preview that matches the operation at the same block as the rest of the quote.

| Operation | Input | Preview result |
| --- | --- | --- |
| `previewDeposit` | Pinto | sPinto shares received |
| `previewMint` | sPinto shares | Pinto required |
| `previewRedeem` | sPinto shares | Pinto received |
| `previewWithdraw` | Pinto | sPinto shares required |

While value is pending, `convertToShares` can overstate the shares received on deposit and `convertToAssets` can understate the Pinto needed to mint shares. See the [preview functions](src/SiloedPinto.sol) and [entry asset calculation](src/AbstractSiloedPinto.sol).

## Installation
Siloed Pinto uses [Foundry](https://github.com/foundry-rs/foundry). Install it with the following command.

```bash
curl -L https://foundry.paradigm.xyz | bash
```
Next, run `foundryup`.

## Building and Testing
Install dependencies:
```bash
forge install
```

Create a .env file and add your `BASE_RPC` url as seen in `.env.example`:
```bash
touch .env
```

Run the tests:
```bash
forge clean && forge test
```
Note that every time you run the tests you would need to clean the foundry artifacts first due to the usage of the [Foundry Upgrades](https://github.com/OpenZeppelin/openzeppelin-foundry-upgrades) plugin.

## License

[MIT](https://github.com/pinto-org/siloed-pinto/blob/main/LICENSE.txt)
