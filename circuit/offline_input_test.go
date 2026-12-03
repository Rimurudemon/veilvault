package circuit

import (
	"bytes"
	"testing"

	"github.com/ethereum/go-ethereum/crypto"
)

// The SDK's full input builder, run offline, produces exactly the output bytes of our packing model
// (and so of the Solidity fixture), and its keccak output commitment - a public input of the proof -
// is keccak256 of those bytes.
func TestOfflineInput_MatchesModel(t *testing.T) {
	p, ticks := DemoParams(), DemoTicks()
	in, err := BuildInputOffline(Assignment(p), DemoStorage(p, ticks))
	if err != nil {
		t.Fatal(err)
	}
	want := PackOutput(p, NumSamples, Model(ticks, p.Width))
	if got := in.GetAbiPackedOutput(); !bytes.Equal(got, want) {
		t.Fatalf("output %x, want %x", got, want)
	}
	if in.OutputCommitment.Hash() != crypto.Keccak256Hash(want) {
		t.Fatal("output commitment is not keccak256(output)")
	}
}
