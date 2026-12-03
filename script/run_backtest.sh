#!/usr/bin/env bash
# End-to-end history-proof backtest for one vault, using deployments/<chainId>.json:
#   1. requestBacktest(vaultId): the contract pins the window (64 grid blocks before now);
#   2. fetch each sample block's header + eth_getProof for the reference pool's Slot0;
#   3. record the proofs on-chain in batches and finalize (script/SubmitBacktest.s.sol).
# Must finish within ~8191 blocks of the window's first block (EIP-2935's history length).
#
#   source .env && script/run_backtest.sh <rpc> [vaultId]
set -euo pipefail
rpc=$1
vault=${2:-0}
: "${PRIVATE_KEY:?set PRIVATE_KEY (e.g. source .env)}"

chain=$(cast chain-id --rpc-url "$rpc")
dep="deployments/$chain.json"
backtest=$(jq -r .backtest "$dep")
manager=$(jq -r .poolManager "$dep")
step=$(cast call "$backtest" "step()(uint32)" --rpc-url "$rpc")

receipt=$(cast send "$backtest" "requestBacktest(uint256)" "$vault" --private-key "$PRIVATE_KEY" --rpc-url "$rpc" --json)
topic=$(cast keccak "BacktestRequested(uint256,bytes32,uint32,uint32)")
log=$(echo "$receipt" | jq -c --arg t "$topic" '.logs[] | select(.topics[0] == $t)')
refId=$(echo "$log" | jq -r '.topics[2]')
data=$(echo "$log" | jq -r '.data')
start=$(cast to-dec "0x${data:2:64}")
slot=$(cast call "$backtest" "poolSlot(bytes32)(bytes32)" "$refId" --rpc-url "$rpc")
echo "requested: vault $vault, window $start + 63*$step, reference pool $refId" >&2

out="deployments/samples-$chain-vault$vault-$start.json"
script/fetch_samples.sh "$rpc" "$manager" "$slot" "$start" "$step" 64 "$out"

SAMPLES_FILE="$out" VAULT_ID="$vault" forge script script/SubmitBacktest.s.sol \
  --rpc-url "$rpc" --private-key "$PRIVATE_KEY" --broadcast --slow
