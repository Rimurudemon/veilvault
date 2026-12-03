package circuit

import (
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/brevis-network/brevis-sdk/sdk"
	"github.com/consensys/gnark-crypto/ecc"
	"github.com/consensys/gnark/backend/plonk"
	"github.com/ethereum/go-ethereum/crypto"
)

// TestProofArtifacts re-verifies the committed PLONK proof (made by `go run ./cmd/prove` with Brevis's
// SRS) against the committed verifying key. The public inputs are rebuilt here from the demo data, so the
// test also shows the proof is for exactly those 64 samples and those 88 output bytes - the same bytes
// the Solidity test decodes from test/fixtures/backtest_output.json.
func TestProofArtifacts(t *testing.T) {
	dir := "artifacts"
	vk := plonk.NewVerifyingKey(ecc.BN254)
	readInto(t, filepath.Join(dir, "backtest.vk"), vk)
	proof := plonk.NewProof(ecc.BN254)
	readInto(t, filepath.Join(dir, "backtest_demo.proof"), proof)

	var summary struct {
		AppVkHash  string `json:"appVkHash"`
		DemoOutput string `json:"demoOutput"`
	}
	b, err := os.ReadFile(filepath.Join(dir, "backtest_circuit.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b, &summary); err != nil {
		t.Fatal(err)
	}
	h, err := sdk.ComputeVkHash(vk)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.EqualFold(h.Hex(), summary.AppVkHash) {
		t.Fatalf("vk hash %s, summary says %s", h.Hex(), summary.AppVkHash)
	}

	// The committed fixture the Solidity test decodes is the proven output.
	var fixture struct {
		Output string `json:"output"`
	}
	fb, err := os.ReadFile(filepath.Join("..", "test", "fixtures", "backtest_output.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(fb, &fixture); err != nil {
		t.Fatal(err)
	}
	if fixture.Output != summary.DemoOutput {
		t.Fatalf("fixture output %s differs from the proven output %s", fixture.Output, summary.DemoOutput)
	}
	outBytes, _ := hex.DecodeString(strings.TrimPrefix(fixture.Output, "0x"))

	verify := func(p Params, ticks []int32, honest bool) error {
		in, err := BuildInputOffline(Assignment(p), DemoStorage(p, ticks))
		if err != nil {
			t.Fatal(err)
		}
		_, wpub, err := sdk.NewFullWitness(Assignment(p), in)
		if err != nil {
			t.Fatal(err)
		}
		if honest && in.OutputCommitment.Hash() != crypto.Keccak256Hash(outBytes) {
			t.Fatal("output commitment is not keccak256(fixture output)")
		}
		return sdk.Verify(vk, wpub, proof)
	}

	if err := verify(DemoParams(), DemoTicks(), true); err != nil {
		t.Fatalf("committed proof does not verify: %v", err)
	}

	// The same proof must not verify for a different claim or different data.
	wide := DemoParams()
	wide.Width = 2400
	if verify(wide, DemoTicks(), false) == nil {
		t.Fatal("proof verified for a different width")
	}
	calmer := DemoTicks()
	calmer[10] = calmer[9] // the demo path jumps 950 ticks here
	if verify(DemoParams(), calmer, false) == nil {
		t.Fatal("proof verified for different price samples")
	}

	// Same ticks and same 88-byte output, but one sample's stored word differs (sqrt price low bits):
	// the proof is bound to the exact storage data (via the input commitments), not just to the output.
	p := DemoParams()
	samples := DemoStorage(p, DemoTicks())
	samples[33].Value[31] ^= 1
	in, err := BuildInputOffline(Assignment(p), samples)
	if err != nil {
		t.Fatal(err)
	}
	if in.OutputCommitment.Hash() != crypto.Keccak256Hash(outBytes) {
		t.Fatal("expected the same output for this check")
	}
	_, wpub, err := sdk.NewFullWitness(Assignment(p), in)
	if err != nil {
		t.Fatal(err)
	}
	if sdk.Verify(vk, wpub, proof) == nil {
		t.Fatal("proof verified for different storage data with the same output")
	}
}

func readInto(t *testing.T, path string, v io.ReaderFrom) {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatalf("%v (run `go run ./cmd/prove -srs <dir>` to create the artifacts)", err)
	}
	defer f.Close()
	if _, err := v.ReadFrom(f); err != nil {
		t.Fatal(err)
	}
}
