/*
 * Copyright 2025 Carver Automation Corporation.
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

package agent

import (
	"context"
	"encoding/json"

	"github.com/carverauto/serviceradar/proto"
	addonpb "github.com/carverauto/serviceradar/proto/agent/addon/v1"
)

func (p *PushLoop) handleRecordReturn(ctx context.Context, cmd *proto.CommandRequest, sender *controlStreamSender) {
	p.server.mu.RLock()
	manager, ok := p.server.addonManager.(interface {
		DeliverReturn(context.Context, *addonpb.RecordReturnFrame) error
	})
	p.server.mu.RUnlock()
	var frame addonpb.RecordReturnFrame
	if !ok || len(cmd.PayloadJson) > 96*1024 || json.Unmarshal(cmd.PayloadJson, &frame) != nil || manager.DeliverReturn(ctx, &frame) != nil {
		_ = sender.Send(commandResult(cmd, false, "return unavailable", nil))
		return
	}
	_ = sender.Send(commandResult(cmd, true, "return acknowledged", nil))
}
