// Command prove runs the PLONK setup for VeilVault's Brevis app circuit with Brevis's KZG SRS (the Aztec
// Ignition SRS the SDK uses), prints the app verifying-key hash, generates a real proof for the demo
// backtest and verifies it. The verifying key, proof and a summary are written to circuit/artifacts/,
// where TestProofArtifacts re-verifies them in a few seconds without the SRS.
//
//	go run ./cmd/prove -srs <dir holding kzg_srs_100800000_bn254_MAIN_IGNITION (3.2 GB)>
//
// With -brevis-digest it also fetches Brevis's aggregation-circuit digests from the SDK's default gateway
// (over TLS) and prints the full vk hash that BrevisRequest passes to VeilVaultBacktest.brevisCallback.
package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"flag"
	"io"
	"log"
	"os"
	"path/filepath"
	"time"

	"github.com/brevis-network/brevis-sdk/sdk"
	"github.com/brevis-network/brevis-sdk/sdk/srs"
	"github.com/consensys/gnark/backend/plonk"
	"github.com/ethereum/go-ethereum/crypto"

	"veilvault/circuit"
)

func main() {
	srsDir := flag.String("srs", "", "directory holding Brevis's KZG SRS file (downloaded there if missing)")
	outDir := flag.String("out", "artifacts", "where to write the verifying key, proof and summary")
	digest := flag.Bool("brevis-digest", false, "fetch Brevis's circuit digests from its gateway to compute the full vk hash")
	flag.Parse()
	if *srsDir == "" {
		log.Fatal("-srs is required")
	}

	// 1. Compile the full host circuit (Brevis's input commitments + our app circuit).
	ccs, err := sdk.CompileOnly(circuit.DefaultBacktestCircuit())
	check(err)

	// 2. PLONK setup with Brevis's SRS.
	canonical, lagrange, err := srs.NewSRS(ccs, *srsDir)
	check(err)
	t := time.Now()
	pk, vk, err := plonk.Setup(ccs, canonical, lagrange)
	check(err)
	log.Printf("setup done in %s", time.Since(t))
	appVkHash, err := sdk.ComputeVkHash(vk)
	check(err)
	log.Printf("app vk hash: %s", appVkHash.Hex())

	// 3. Build the demo input with the SDK's own builder (offline), then prove and verify.
	p, ticks := circuit.DemoParams(), circuit.DemoTicks()
	assign := circuit.Assignment(p)
	in, err := circuit.BuildInputOffline(assign, circuit.DemoStorage(p, ticks))
	check(err)
	output := circuit.PackOutput(p, circuit.NumSamples, circuit.Model(ticks, p.Width))
	if !bytes.Equal(in.GetAbiPackedOutput(), output) || in.OutputCommitment.Hash() != crypto.Keccak256Hash(output) {
		log.Fatal("SDK output does not match the model")
	}
	w, wpub, err := sdk.NewFullWitness(assign, in)
	check(err)
	t = time.Now()
	proof, err := sdk.Prove(ccs, pk, w)
	check(err)
	log.Printf("proof generated in %s", time.Since(t))
	check(sdk.Verify(vk, wpub, proof))
	log.Printf("proof verified")

	// 4. Optional: the full vk hash Brevis delivers on-chain (needs Brevis's circuit digests).
	var brevisVkHash any
	if *digest {
		// "" = the SDK's default gateway over TLS (an explicit URL makes v0.3.33 use plaintext gRPC).
		if info, err := sdk.NewBrevisHashInfo(""); err != nil {
			log.Printf("could not fetch Brevis's circuit digests (full vk hash not computed): %v", err)
		} else {
			maxR, maxS, maxT := circuit.DefaultBacktestCircuit().Allocate()
			dp := sdk.DataPointsNextPowerOf2(maxR + maxS + maxT)
			h, err := sdk.CalcBrevisCircuitDigest(maxR, maxS, dp-maxR-maxS, vk, info)
			check(err)
			brevisVkHash = "0x" + hex.EncodeToString(padTo32(h.Bytes()))
			log.Printf("Brevis vk hash (for VeilVaultBacktest's vkHash): %s", brevisVkHash)
		}
	}

	check(os.MkdirAll(*outDir, 0o755))
	write(filepath.Join(*outDir, "backtest.vk"), vk)
	write(filepath.Join(*outDir, "backtest_demo.proof"), proof)
	summary := map[string]any{
		"circuit":          "veilvault/circuit BacktestCircuit",
		"brevisSdk":        "v0.3.33",
		"proofSystem":      "PLONK on BN254 (gnark, Brevis fork)",
		"srs":              "kzg_srs_100800000_bn254_MAIN_IGNITION",
		"constraints":      ccs.GetNbConstraints(),
		"appVkHash":        appVkHash.Hex(),
		"brevisVkHash":     brevisVkHash,
		"demoOutput":       "0x" + hex.EncodeToString(output),
		"outputCommitment": in.OutputCommitment.Hash().Hex(),
		"dummyCommitment":  circuit.OfflineDummyCommitment,
		"note": "Demo proof over mock storage samples, made with the offline input builder. Verified locally; " +
			"not submitted to Brevis.",
	}
	b, _ := json.MarshalIndent(summary, "", "  ")
	check(os.WriteFile(filepath.Join(*outDir, "backtest_circuit.json"), append(b, '\n'), 0o644))
	log.Printf("wrote %s", *outDir)
}

func write(path string, v io.WriterTo) {
	var buf bytes.Buffer
	_, err := v.WriteTo(&buf)
	check(err)
	check(os.WriteFile(path, buf.Bytes(), 0o644))
}

func padTo32(b []byte) []byte {
	out := make([]byte, 32)
	copy(out[32-len(b):], b)
	return out
}

func check(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
