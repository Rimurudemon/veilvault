package circuit

import (
	"bytes"
	"encoding/hex"
	"os"
	"testing"

	"github.com/brevis-network/brevis-sdk/sdk"
)

// TestLiveGatewayDryRun runs the Brevis SDK's real input builder and dry run (BuildCircuitInput) on mock
// storage data and checks that the circuit output bytes it produces - the bytes Brevis would deliver to
// VeilVaultBacktest.brevisCallback - equal our packing model (and so the Solidity decoder fixture).
//
// Opt-in, because it contacts Brevis's public gateway (it sends the source chain id) and needs an RPC
// whose chain id is 1, e.g. `anvil --chain-id 1`:
//
//	VEILVAULT_BREVIS_LIVE=1 VEILVAULT_RPC=http://127.0.0.1:8547 go test -run Live -v
//
// Status (2026-12-01): the SDK's gateway (appsdkv3.brevis.network, SDK v0.3.33 = latest) answers
// 502 Bad Gateway, so this test fails at GetCircuitDigest. TestOfflineInput_MatchesModel runs the same
// SDK input builder against a loopback stand-in instead.
func TestLiveGatewayDryRun(t *testing.T) {
	if os.Getenv("VEILVAULT_BREVIS_LIVE") == "" {
		t.Skip("set VEILVAULT_BREVIS_LIVE=1 and VEILVAULT_RPC to run against Brevis's gateway")
	}
	// v0.3.33's NewBrevisApp indexes the optional gateway URL without checking, so one must be passed.
	// "" selects the SDK's default gateway over TLS; any explicit URL makes the SDK use plaintext gRPC,
	// which fails against Brevis's TLS endpoint ("use of closed network connection").
	app, err := sdk.NewBrevisApp(1, os.Getenv("VEILVAULT_RPC"), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	s := newScenario(ethLikeTicks(), 1200)
	for _, d := range DemoStorage(s.params, s.ticks) {
		app.AddMockStorage(d)
	}
	c := Assignment(s.params)
	in, err := app.BuildCircuitInput(c)
	if err != nil {
		t.Fatal(err)
	}
	got := in.GetAbiPackedOutput()
	want := PackOutput(s.params, NumSamples, s.wantRes)
	if !bytes.Equal(got, want) {
		t.Fatalf("SDK output differs from model\n got  %s\n want %s", hex.EncodeToString(got), hex.EncodeToString(want))
	}
	t.Logf("SDK dry-run output matches model (%d bytes)", len(got))
}
