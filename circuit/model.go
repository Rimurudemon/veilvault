package circuit

import (
	"encoding/binary"
	"math/big"

	"github.com/ethereum/go-ethereum/common"
)

// Plain-Go reference model of the circuit, used by tests (and to build the Solidity test fixture).

// Params mirrors BacktestCircuit's custom inputs.
type Params struct {
	VaultId     uint64
	PoolManager common.Address
	PoolSlot    common.Hash
	StartBlock  uint32
	Step        uint32
	Width       uint32
}

// ModelResult mirrors Result with plain integers (ticks are signed here).
type ModelResult struct {
	InRange   uint16
	MaxMove   uint32
	SumMove   uint32
	FirstTick int32
	LastTick  int32
}

// Model computes the expected statistics from a list of ticks.
func Model(ticks []int32, width uint32) ModelResult {
	var r ModelResult
	for i := 1; i < len(ticks); i++ {
		d := ticks[i] - ticks[i-1]
		if d < 0 {
			d = -d
		}
		move := uint32(d)
		if 2*move <= width {
			r.InRange++
		}
		if move > r.MaxMove {
			r.MaxMove = move
		}
		r.SumMove += move
	}
	r.FirstTick = ticks[0]
	r.LastTick = ticks[len(ticks)-1]
	return r
}

// PackOutput reproduces the circuit's abi.encodePacked output for given params and result.
func PackOutput(p Params, n uint16, r ModelResult) []byte {
	out := make([]byte, 0, 88)
	out = binary.BigEndian.AppendUint64(out, p.VaultId)
	out = append(out, p.PoolManager.Bytes()...)
	out = append(out, p.PoolSlot.Bytes()...)
	out = binary.BigEndian.AppendUint32(out, p.StartBlock)
	out = binary.BigEndian.AppendUint32(out, p.Step)
	out = binary.BigEndian.AppendUint16(out, n)
	out = append24(out, p.Width)
	out = binary.BigEndian.AppendUint16(out, r.InRange)
	out = append24(out, r.MaxMove)
	out = binary.BigEndian.AppendUint32(out, r.SumMove)
	out = append24(out, uint32(r.FirstTick+(1<<23)))
	out = append24(out, uint32(r.LastTick+(1<<23)))
	return out
}

func append24(b []byte, v uint32) []byte {
	return append(b, byte(v>>16), byte(v>>8), byte(v))
}

// Slot0Word builds a Uniswap v4 Slot0 storage word: lpFee | protocolFee | tick | sqrtPriceX96.
func Slot0Word(sqrtPriceX96 *big.Int, tick int32, protocolFee, lpFee uint32) common.Hash {
	w := new(big.Int).Set(sqrtPriceX96)
	t := uint64(uint32(tick) & 0xFFFFFF) // two's complement, 24 bits
	w.Or(w, new(big.Int).Lsh(new(big.Int).SetUint64(t), 160))
	w.Or(w, new(big.Int).Lsh(big.NewInt(int64(protocolFee&0xFFFFFF)), 184))
	w.Or(w, new(big.Int).Lsh(big.NewInt(int64(lpFee&0xFFFFFF)), 208))
	return common.BigToHash(w)
}
