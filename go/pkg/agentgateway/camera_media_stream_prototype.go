//go:build uplink_prototype

/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package agentgateway

import (
	"context"
	"fmt"

	"google.golang.org/grpc"

	camerapb "github.com/carverauto/serviceradar/proto/camera/prototype/v1"
)

// StreamMedia opens the phase 0 prototype stream that carries one camera. It is
// compiled only into the uplink bench.
func (g *GatewayClient) StreamMedia(
	ctx context.Context,
) (grpc.BidiStreamingClient[camerapb.MediaClientMessage, camerapb.MediaServerMessage], error) {
	g.mu.RLock()
	conn := g.conn
	connected := g.connected
	g.mu.RUnlock()

	if !connected || conn == nil {
		return nil, ErrGatewayNotConnected
	}

	stream, err := camerapb.NewCameraMediaPrototypeServiceClient(conn).StreamMedia(ctx)
	if err != nil {
		g.markDisconnectedOnTransportFailure(err)
		return nil, fmt.Errorf("failed to create media stream: %w", err)
	}

	return stream, nil
}
