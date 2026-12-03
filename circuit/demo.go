package circuit

import (
	"math/big"

	"github.com/brevis-network/brevis-sdk/sdk"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
)

// Demo data shared by the tests, the Solidity fixture and the local proof (cmd/prove).

// DemoPoolManager is the Uniswap v4 PoolManager on Ethereum mainnet.
var DemoPoolManager = common.HexToAddress("0x000000000004444c5dc75cB358380D2e3dE08A90")

// DemoPoolId is an example v4 pool id.
var DemoPoolId = common.HexToHash("0x21c67e77068de97969ba93d4aab21826d33ca12bb9f565d8496e8fda8a82ca27")

// DemoSqrtPriceX96 is the (constant) sqrt price written into every demo Slot0 sample.
var DemoSqrtPriceX96, _ = new(big.Int).SetString("3543191142285914205922034323214", 10)

// PoolSlot is keccak256(abi.encode(poolId, uint256(6))): the v4 PoolManager's `_pools` mapping is slot 6.
func PoolSlot(id common.Hash) common.Hash {
	return crypto.Keccak256Hash(id.Bytes(), common.LeftPadBytes(big.NewInt(6).Bytes(), 32))
}

// DemoParams are the custom inputs of the demo backtest (vault 7, width 1200 ticks).
func DemoParams() Params {
	return Params{
		VaultId: 7, PoolManager: DemoPoolManager, PoolSlot: PoolSlot(DemoPoolId),
		StartBlock: 21_000_000, Step: 300, Width: 1200,
	}
}

// DemoTicks returns a realistic-looking tick path around -200,000 (ETH/USDC-style) with a few jumps.
func DemoTicks() []int32 {
	ticks := make([]int32, NumSamples)
	t := int32(-200311)
	pattern := []int32{12, -40, 85, -7, 300, -260, 33, -1, 0, 950, -1200, 45}
	for i := range ticks {
		ticks[i] = t
		t += pattern[i%len(pattern)]
	}
	return ticks
}

// Assignment returns the circuit assignment (custom inputs) for the given parameters.
func Assignment(p Params) *BacktestCircuit {
	return &BacktestCircuit{
		VaultId:     sdk.ConstUint248(p.VaultId),
		PoolManager: sdk.ConstUint248(p.PoolManager),
		PoolSlot:    sdk.ConstFromBigEndianBytes(p.PoolSlot.Bytes()),
		StartBlock:  sdk.ConstUint248(p.StartBlock),
		Step:        sdk.ConstUint248(p.Step),
		Width:       sdk.ConstUint248(p.Width),
	}
}

// DemoStorage returns the 64 Slot0 samples for the given params and ticks.
func DemoStorage(p Params, ticks []int32) []sdk.StorageData {
	out := make([]sdk.StorageData, len(ticks))
	for i, tk := range ticks {
		out[i] = sdk.StorageData{
			BlockNum:     big.NewInt(int64(p.StartBlock) + int64(i)*int64(p.Step)),
			BlockBaseFee: big.NewInt(10_000_000_000), // 10 gwei; part of the input commitment, unused by the circuit
			Address:      p.PoolManager,
			Slot:         p.PoolSlot,
			Value:        Slot0Word(DemoSqrtPriceX96, tk, 0, 3000),
		}
	}
	return out
}
