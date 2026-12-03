package circuit

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"

	"github.com/brevis-network/brevis-sdk/sdk"
	"github.com/brevis-network/brevis-sdk/sdk/proto/gwproto"
	"google.golang.org/grpc"
)

// BuildInputOffline runs the Brevis SDK's own input builder (BuildCircuitInput: toggles, Poseidon input
// commitments, Merkle root, toggles commitment, dry run and keccak output commitment) on mock storage
// samples, without contacting Brevis.
//
// BuildCircuitInput asks Brevis's gateway for two things, which a loopback stand-in supplies here:
//   - GetCircuitDigest: Brevis's aggregation-circuit digests. They are only stored on the app object and
//     are not used to build the input; the stand-in returns zeros.
//   - GetCircuitDummyInput: commitments used to pad *unused* data slots. This circuit fills all 64 storage
//     slots and uses no receipts or transactions (64 data points in total), so no padded slot exists and
//     these values never enter the Merkle tree. They do appear as three public inputs, so a proof made
//     with them is valid locally but would need Brevis's real values to be accepted by Brevis.
//
// It also needs an Ethereum JSON-RPC endpoint to check the chain id; a loopback stand-in answers
// eth_chainId = 1. No chain data is fetched (mock storage only).
func BuildInputOffline(assign *BacktestCircuit, samples []sdk.StorageData) (sdk.CircuitInput, error) {
	gw, stopGW, err := startOfflineGateway()
	if err != nil {
		return sdk.CircuitInput{}, err
	}
	defer stopGW()
	rpc, stopRPC, err := startChainIdRPC()
	if err != nil {
		return sdk.CircuitInput{}, err
	}
	defer stopRPC()

	dir, err := os.MkdirTemp("", "veilvault-brevis-input")
	if err != nil {
		return sdk.CircuitInput{}, err
	}
	defer os.RemoveAll(dir)

	app, err := sdk.NewBrevisApp(1, rpc, dir, gw)
	if err != nil {
		return sdk.CircuitInput{}, err
	}
	for _, s := range samples {
		app.AddMockStorage(s)
	}
	return app.BuildCircuitInput(assign)
}

// OfflineDummyCommitment is the padding commitment the stand-in gateway returns (see BuildInputOffline).
const OfflineDummyCommitment = "0x01"

type offlineGateway struct {
	gwproto.UnimplementedGatewayServer
}

func (offlineGateway) GetCircuitDigest(context.Context, *gwproto.CircuitDigestRequest) (*gwproto.CircuitDigestResponse, error) {
	vks := make([]string, 7)
	for i := range vks {
		vks[i] = "0x0"
	}
	return &gwproto.CircuitDigestResponse{HashesLimbs: make([]uint64, 12), GnarkVks: vks}, nil
}

func (offlineGateway) GetCircuitDummyInputRequest(context.Context, *gwproto.CircuitDummyInputRequest) (*gwproto.CircuitDummyInputResponse, error) {
	d := OfflineDummyCommitment
	return &gwproto.CircuitDummyInputResponse{Receipt: d, Storage: d, Tx: d}, nil
}

func startOfflineGateway() (addr string, stop func(), err error) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	s := grpc.NewServer()
	gwproto.RegisterGatewayServer(s, offlineGateway{})
	go s.Serve(l)
	return l.Addr().String(), s.Stop, nil
}

func startChainIdRPC() (url string, stop func(), err error) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		w.Header().Set("Content-Type", "application/json")
		if req.Method != "eth_chainId" {
			fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"offline stand-in"}}`, req.ID)
			return
		}
		fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":"0x1"}`, req.ID)
	})}
	go srv.Serve(l)
	return "http://" + l.Addr().String(), func() { srv.Close() }, nil
}
