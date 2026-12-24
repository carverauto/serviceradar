package agentgateway

import (
	"errors"
	"io"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// ControlStreamEnded handles the error that ended a control stream and reports
// whether it closed the gateway connection.
//
// The control stream shares its connection with camera relays and every other
// call, so a stream the gateway ended on its own keeps the connection: the caller
// opens the next stream on it. The connection is closed when it can't carry
// another control stream. That is a transport failure, which includes a gateway
// draining or going away, or a refusal of the client certificate, which is bound
// to the connection: only a new one presents a renewed certificate.
func (g *GatewayClient) ControlStreamEnded(err error) bool {
	if errors.Is(err, io.EOF) {
		return false
	}

	if !isGatewayTransportFailure(err) && !isCredentialRefusal(err) {
		return false
	}

	// Disconnect logs any close error, and the connection is gone either way.
	_ = g.Disconnect()

	return true
}

func isCredentialRefusal(err error) bool {
	code := status.Code(err)

	return code == codes.Unauthenticated || code == codes.PermissionDenied
}
