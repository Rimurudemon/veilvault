#!/usr/bin/env bash
# Collects the proofs VeilVaultBacktest.recordSamples needs: for each sample block, the RLP block header
# and eth_getProof(PoolManager, [slot]) at that block.
#
#   script/fetch_samples.sh <rpc> <poolManager> <slot> <startBlock> <step> <count> <out.json>
#
# Any full node that keeps recent state works (Unichain's public RPC serves proofs >8000 blocks back).
set -euo pipefail
rpc=$1 manager=$2 slot=$3 start=$4 step=$5 count=$6 out=$7

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for ((i = 0; i < count; i++)); do
  b=$((start + i * step))
  hex=$(printf '0x%x' "$b")
  header=$(cast block "$b" --raw --rpc-url "$rpc")
  hash=$(cast block "$b" --field hash --rpc-url "$rpc")
  if [[ "$(cast keccak "$header")" != "$hash" ]]; then
    echo "header of block $b does not hash to its block hash" >&2
    exit 1
  fi
  cast rpc eth_getProof "$manager" "[\"$slot\"]" "$hex" --rpc-url "$rpc" > "$tmp/proof.json"
  jq --argjson n "$b" --arg header "$header" --arg hash "$hash" \
    '{blockNumber: $n, hash: $hash, header: $header, accountProof: .accountProof, storageProof: .storageProof[0].proof,
      value: .storageProof[0].value}' "$tmp/proof.json" > "$tmp/$i.json"
  printf '.' >&2
done
echo >&2

files=()
for ((i = 0; i < count; i++)); do files+=("$tmp/$i.json"); done
jq -s --arg slot "$slot" --argjson start "$start" --argjson step "$step" \
  '{slot: $slot, startBlock: $start, step: $step, count: length, samples: .}' "${files[@]}" > "$out"
echo "wrote $count samples to $out" >&2
