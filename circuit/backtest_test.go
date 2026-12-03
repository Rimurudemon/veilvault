package circuit

import (
	"encoding/hex"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"testing"

	"github.com/brevis-network/brevis-sdk/sdk"
	"github.com/consensys/gnark-crypto/ecc"
	"github.com/consensys/gnark/frontend"
	"github.com/consensys/gnark/frontend/cs/scs"
	gtest "github.com/consensys/gnark/test"
	"github.com/ethereum/go-ethereum/common"
)

// These tests run the real circuit logic through the Brevis SDK's CircuitAPI inside gnark's constraint
// solver, with mock storage data (offline). They check the constraints, not Brevis's storage proofs or
// its proving network.

// harness wraps Compute so the solver can check its results against expected values.
type harness struct {
	In  sdk.DataInput
	App BacktestCircuit

	ExpInRange, ExpMaxMove, ExpSumMove, ExpFirst, ExpLast frontend.Variable
}

func (h *harness) Define(gapi frontend.API) error {
	api := sdk.NewCircuitAPI(gapi)
	r := Compute(api, h.In, &h.App)
	gapi.AssertIsEqual(r.InRange.Val, h.ExpInRange)
	gapi.AssertIsEqual(r.MaxMove.Val, h.ExpMaxMove)
	gapi.AssertIsEqual(r.SumMove.Val, h.ExpSumMove)
	gapi.AssertIsEqual(r.FirstTick.Val, h.ExpFirst)
	gapi.AssertIsEqual(r.LastTick.Val, h.ExpLast)
	return nil
}

var (
	poolManager  = DemoPoolManager
	poolId       = DemoPoolId
	poolSlot     = PoolSlot
	ethLikeTicks = DemoTicks
)

type scenario struct {
	ticks   []int32
	params  Params
	mutate  func(i int, d *sdk.StorageData) // tamper with sample i
	skip    map[int]bool                    // leave sample i out
	wantRes ModelResult
}

func newScenario(ticks []int32, width uint32) scenario {
	p := DemoParams()
	p.Width = width
	return scenario{ticks: ticks, params: p, wantRes: Model(ticks, width)}
}

func (s scenario) build(t *testing.T) (harness, harness) {
	t.Helper()
	app := sdk.NewBrevisAppWithDigestsSetOnly(nil, nil, nil, "0x0", "0x0", "0x0", "0x0", "0x0", "0x0", "0x0")
	for i, d := range DemoStorage(s.params, s.ticks) {
		if s.skip[i] {
			continue
		}
		if s.mutate != nil {
			s.mutate(i, &d)
		}
		app.AddMockStorage(d)
	}
	in, err := app.BuildCircuitInputStage1(&BacktestCircuit{})
	if err != nil {
		t.Fatal(err)
	}
	mk := func() harness {
		return harness{
			In:         in.Clone().DataInput,
			App:        *Assignment(s.params),
			ExpInRange: s.wantRes.InRange,
			ExpMaxMove: s.wantRes.MaxMove,
			ExpSumMove: s.wantRes.SumMove,
			ExpFirst:   uint32(s.wantRes.FirstTick + (1 << 23)),
			ExpLast:    uint32(s.wantRes.LastTick + (1 << 23)),
		}
	}
	return mk(), mk()
}

func solve(t *testing.T, s scenario) error {
	c, a := s.build(t)
	return gtest.IsSolved(&c, &a, ecc.BN254.ScalarField())
}

func TestBacktest_MatchesModel(t *testing.T) {
	for _, width := range []uint32{0, 60, 600, 1200, 2400, 1 << 20} {
		s := newScenario(ethLikeTicks(), width)
		if err := solve(t, s); err != nil {
			t.Fatalf("width %d: circuit disagrees with the model: %v", width, err)
		}
	}
}

func TestBacktest_PositiveAndCrossingZeroTicks(t *testing.T) {
	ticks := make([]int32, NumSamples)
	for i := range ticks {
		ticks[i] = int32(i*37-1100) * int32(1-2*(i%2)) // alternates sign, crosses zero
	}
	if err := solve(t, newScenario(ticks, 1500)); err != nil {
		t.Fatal(err)
	}
}

func TestBacktest_ExtremeTicks(t *testing.T) {
	ticks := make([]int32, NumSamples)
	for i := range ticks {
		if i%2 == 0 {
			ticks[i] = -887272 // MIN_TICK
		} else {
			ticks[i] = 887272 // MAX_TICK
		}
	}
	if err := solve(t, newScenario(ticks, 1200)); err != nil {
		t.Fatal(err)
	}
}

// A wrong claimed result must not satisfy the circuit.
func TestBacktest_RejectsWrongResult(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	s.wantRes.InRange++
	if err := solve(t, s); err == nil {
		t.Fatal("accepted an inflated in-range count")
	}
}

// Cherry-picking: a sample taken at a different block than Start + i*Step.
func TestBacktest_RejectsWrongBlockSpacing(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	s.mutate = func(i int, d *sdk.StorageData) {
		if i == 10 {
			d.BlockNum = new(big.Int).Add(d.BlockNum, big.NewInt(1))
		}
	}
	if err := solve(t, s); err == nil {
		t.Fatal("accepted a sample from the wrong block")
	}
}

// Mixing in another pool's price.
func TestBacktest_RejectsOtherSlot(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	other := poolSlot(common.HexToHash("0x01"))
	s.mutate = func(i int, d *sdk.StorageData) {
		if i == 5 {
			d.Slot = other
		}
	}
	if err := solve(t, s); err == nil {
		t.Fatal("accepted a sample from a different pool slot")
	}
}

// Reading another contract.
func TestBacktest_RejectsOtherContract(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	s.mutate = func(i int, d *sdk.StorageData) {
		if i == 63 {
			d.Address = common.HexToAddress("0xdead")
		}
	}
	if err := solve(t, s); err == nil {
		t.Fatal("accepted a sample from another contract")
	}
}

// Leaving out an inconvenient sample.
func TestBacktest_RejectsMissingSample(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	s.skip = map[int]bool{NumSamples - 1: true}
	s.ticks = s.ticks[:NumSamples-1]
	s.wantRes = Model(s.ticks, 1200)
	if err := solve(t, s); err == nil {
		t.Fatal("accepted a backtest with a missing sample")
	}
}

// An uninitialised (or empty) pool reads as a zero price: rejected.
func TestBacktest_RejectsZeroPrice(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	s.mutate = func(i int, d *sdk.StorageData) {
		if i == 20 {
			d.Value = common.Hash{}
		}
	}
	s.ticks[20] = 0
	s.wantRes = Model(s.ticks, 1200)
	if err := solve(t, s); err == nil {
		t.Fatal("accepted a sample with a zero price")
	}
}

// defineHarness runs the full Define (checks, computation and every Output call) in the solver.
type defineHarness struct {
	In  sdk.DataInput
	App BacktestCircuit
}

func (h *defineHarness) Define(gapi frontend.API) error {
	return h.App.Define(sdk.NewCircuitAPI(gapi), h.In)
}

func TestBacktest_FullDefineSolves(t *testing.T) {
	c, a := newScenario(ethLikeTicks(), 1200).build(t)
	dc := defineHarness{In: c.In, App: c.App}
	da := defineHarness{In: a.In, App: a.App}
	if err := gtest.IsSolved(&dc, &da, ecc.BN254.ScalarField()); err != nil {
		t.Fatal(err)
	}
}

// Compiles the complete Brevis host circuit (Brevis's input commitments + our app circuit) to PLONK
// constraints, offline. Shows the app fits the real host circuit; it does not run a setup or a proof.
func TestBacktest_HostCircuitCompiles(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	app := sdk.NewBrevisAppWithDigestsSetOnly(nil, nil, nil, "0x0", "0x0", "0x0", "0x0", "0x0", "0x0", "0x0")
	in, err := app.BuildCircuitInputStage1(&BacktestCircuit{})
	if err != nil {
		t.Fatal(err)
	}
	host := sdk.NewHostCircuit(in.Clone(), DefaultBacktestCircuit())
	ccs, err := frontend.Compile(ecc.BN254.ScalarField(), scs.NewBuilder, host)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("host circuit compiled: %d PLONK constraints", ccs.GetNbConstraints())
}

// Writes the fixture used by the Solidity test (test/fixtures/backtest_output.json), so the contract's
// decoder is checked against the same packed layout and numbers as the circuit model.
func TestWriteSolidityFixture(t *testing.T) {
	s := newScenario(ethLikeTicks(), 1200)
	out := PackOutput(s.params, NumSamples, s.wantRes)
	if len(out) != 88 {
		t.Fatalf("packed output is %d bytes, want 88", len(out))
	}
	fixture := map[string]any{
		"output":      "0x" + hex.EncodeToString(out),
		"vaultId":     s.params.VaultId,
		"poolManager": s.params.PoolManager.Hex(),
		"poolId":      poolId.Hex(),
		"poolSlot":    s.params.PoolSlot.Hex(),
		"startBlock":  s.params.StartBlock,
		"step":        s.params.Step,
		"samples":     NumSamples,
		"width":       s.params.Width,
		"inRange":     s.wantRes.InRange,
		"maxMove":     s.wantRes.MaxMove,
		"sumMove":     s.wantRes.SumMove,
		"firstTick":   s.wantRes.FirstTick,
		"lastTick":    s.wantRes.LastTick,
	}
	b, _ := json.MarshalIndent(fixture, "", "  ")
	dir := filepath.Join("..", "test", "fixtures")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "backtest_output.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
}
