// Package circuit contains VeilVault's Brevis app circuit: a backtest of a curator's mandate on a
// reference Uniswap v4 pool's real price history.
//
// What it proves
//
//	"At the N blocks Start, Start+Step, ..., Start+(N-1)*Step, the reference pool's tick was t_0..t_{N-1}
//	 (read from the PoolManager's storage). A range of Width ticks centred on t_{i-1} would still have
//	 contained t_i in InRange of the N-1 steps; the biggest single move was MaxMove ticks and the total
//	 movement SumMove ticks."
//
// Why it can't be cherry-picked
//
//   - Every one of the N storage samples must be present (toggle = 1) - no gaps.
//   - Sample i must come from block Start + i*Step exactly - no choosing convenient blocks.
//   - Every sample must be the same contract (PoolManager) and the same slot (the pool's Slot0) -
//     no mixing in another pool.
//   - No sample may have a zero price (an uninitialised pool reads as all zeros).
//   - Brevis proves each storage value really was in that slot at that block.
//   - The PoolManager address, slot, Start, Step, N and Width are all part of the output, and the
//     on-chain receiver (VeilVaultBacktest.sol) checks them against what it expected.
package circuit

import (
	"github.com/brevis-network/brevis-sdk/sdk"
)

// NumSamples is the number of evenly spaced price samples (a multiple of 32, as the SDK requires).
const NumSamples = 64

// Bit offsets of the tick inside Uniswap v4's packed Slot0:
// | 24 bits lpFee | 24 bits protocolFee | 24 bits tick | 160 bits sqrtPriceX96 |
const (
	tickLowBit  = 160
	tickBits    = 24
	tickSignBit = tickLowBit + tickBits - 1
)

// BacktestCircuit is the Brevis app circuit. Its fields are custom inputs fixed per proof.
type BacktestCircuit struct {
	VaultId     sdk.Uint248 // which VeilVault vault this backtest is for (echoed, checked on-chain)
	PoolManager sdk.Uint248 // address of the v4 PoolManager whose storage is read
	PoolSlot    sdk.Bytes32 // storage slot of the reference pool's Slot0: keccak256(poolId, 6)
	StartBlock  sdk.Uint248 // first sample block
	Step        sdk.Uint248 // blocks between samples
	Width       sdk.Uint248 // range width to test, in ticks (the vault's mandate.maxWidthTicks)
}

var _ sdk.AppCircuit = &BacktestCircuit{}

// DefaultBacktestCircuit returns a circuit with placeholder custom inputs, for compiling the circuit.
func DefaultBacktestCircuit() *BacktestCircuit {
	return &BacktestCircuit{
		VaultId:     sdk.ConstUint248(0),
		PoolManager: sdk.ConstUint248(0),
		PoolSlot:    sdk.ConstFromBigEndianBytes(make([]byte, 32)),
		StartBlock:  sdk.ConstUint248(0),
		Step:        sdk.ConstUint248(0),
		Width:       sdk.ConstUint248(0),
	}
}

func (c *BacktestCircuit) Allocate() (maxReceipts, maxStorage, maxTransactions int) {
	return 0, NumSamples, 0
}

func (c *BacktestCircuit) Define(api *sdk.CircuitAPI, in sdk.DataInput) error {
	res := Compute(api, in, c)

	// Output layout (abi.encodePacked, 88 bytes) - must match VeilVaultBacktest._decode():
	api.OutputUint(64, c.VaultId)                    // uint64  vaultId
	api.OutputAddress(c.PoolManager)                 // address poolManager
	api.OutputBytes32(c.PoolSlot)                    // bytes32 poolSlot
	api.OutputUint(32, c.StartBlock)                 // uint32  startBlock
	api.OutputUint(32, c.Step)                       // uint32  step
	api.OutputUint(16, sdk.ConstUint248(NumSamples)) // uint16  samples
	api.OutputUint(24, c.Width)                      // uint24  width
	api.OutputUint(16, res.InRange)                  // uint16  inRangeCount (out of samples-1)
	api.OutputUint(24, res.MaxMove)                  // uint24  maxMoveTicks
	api.OutputUint(32, res.SumMove)                  // uint32  sumMoveTicks
	api.OutputUint(24, res.FirstTick)                // uint24  first tick, offset by 2^23
	api.OutputUint(24, res.LastTick)                 // uint24  last tick, offset by 2^23
	return nil
}

// Result holds the computed backtest statistics.
type Result struct {
	InRange   sdk.Uint248
	MaxMove   sdk.Uint248
	SumMove   sdk.Uint248
	FirstTick sdk.Uint248 // offset-binary: tick + 2^23
	LastTick  sdk.Uint248
}

// Compute checks the samples and computes the statistics. Split from Define so tests can check the
// numbers directly.
func Compute(api *sdk.CircuitAPI, in sdk.DataInput, c *BacktestCircuit) Result {
	u248 := api.Uint248
	one := sdk.ConstUint248(1)

	ticks := make([]sdk.Uint248, NumSamples)
	for i := 0; i < NumSamples; i++ {
		s := in.StorageSlots.Raw[i]

		// All samples present, same contract & slot, exactly at Start + i*Step.
		u248.AssertIsEqual(sdk.Uint248{Val: in.StorageSlots.Toggles[i]}, one)
		u248.AssertIsEqual(s.Contract, c.PoolManager)
		api.Bytes32.AssertIsEqual(s.Slot, c.PoolSlot)
		expectedBlock := u248.Add(c.StartBlock, u248.Mul(sdk.ConstUint248(i), c.Step))
		u248.AssertIsEqual(api.ToUint248(s.BlockNum), expectedBlock)

		bits := api.Bytes32.ToBinary(s.Value) // little-endian: bits[0] is the least significant bit
		sqrtPrice := u248.FromBinary(bits[:tickLowBit]...)
		u248.AssertIsDifferent(sqrtPrice, sdk.ConstUint248(0))
		ticks[i] = tickOffset(api, bits)
	}

	inRange := sdk.ConstUint248(0)
	maxMove := sdk.ConstUint248(0)
	sumMove := sdk.ConstUint248(0)
	for i := 1; i < NumSamples; i++ {
		a, b := ticks[i-1], ticks[i]
		move := u248.Select(u248.IsLessThan(a, b), u248.Sub(b, a), u248.Sub(a, b))
		// A range of Width ticks centred on the previous price still contains the new price
		// iff 2*move <= Width.
		twice := u248.Add(move, move)
		stayed := u248.Not(u248.IsGreaterThan(twice, c.Width))
		inRange = u248.Add(inRange, stayed)
		maxMove = u248.Select(u248.IsGreaterThan(move, maxMove), move, maxMove)
		sumMove = u248.Add(sumMove, move)
	}

	return Result{InRange: inRange, MaxMove: maxMove, SumMove: sumMove, FirstTick: ticks[0], LastTick: ticks[NumSamples-1]}
}

// tickOffset extracts the signed 24-bit tick from a Slot0 word and returns it in offset-binary form
// (tick + 2^23), which is unsigned and order-preserving. Flipping the sign bit of a two's-complement
// number gives exactly its offset-binary encoding, so no arithmetic is needed.
func tickOffset(api *sdk.CircuitAPI, bits sdk.List[sdk.Uint248]) sdk.Uint248 {
	tb := make([]sdk.Uint248, tickBits)
	copy(tb, bits[tickLowBit:tickSignBit])
	tb[tickBits-1] = api.Uint248.Not(bits[tickSignBit])
	return api.Uint248.FromBinary(tb...)
}
