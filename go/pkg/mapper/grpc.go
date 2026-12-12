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

// Package mapper pkg/mapper/grpc.go
package mapper

import (
	"context"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/wrapperspb"

	"github.com/carverauto/serviceradar/go/pkg/logger"
	proto "github.com/carverauto/serviceradar/proto/discovery"
)

// GRPCDiscoveryService implements the gRPC interface for the discovery service
type GRPCDiscoveryService struct {
	proto.UnimplementedDiscoveryServiceServer
	engine Mapper
	logger logger.Logger
}

// NewGRPCDiscoveryService creates a new gRPC discovery service
func NewGRPCDiscoveryService(engine Mapper, log logger.Logger) *GRPCDiscoveryService {
	return &GRPCDiscoveryService{
		engine: engine,
		logger: log,
	}
}

// GetStatus implements the DiscoveryService interface
func (s *GRPCDiscoveryService) GetStatus(ctx context.Context, req *proto.StatusRequest) (*proto.StatusResponse, error) {
	s.logger.Debug().Interface("request", req).Msg("Received GetStatus request")

	// If a discovery ID is provided, get status for that job
	if req.DiscoveryId != "" {
		discoveryStatus, err := s.engine.GetDiscoveryStatus(ctx, req.DiscoveryId)
		if err != nil {
			return nil, err
		}

		return &proto.StatusResponse{
			Available:         true,
			Status:            statusTypeToString(discoveryStatus.Status),
			ActiveDiscoveries: []string{req.DiscoveryId},
			PendingJobs:       0,
			CompletedJobs:     0,
		}, nil
	}

	// Otherwise get overall service status
	// In a real implementation, you would track active, pending, and completed jobs
	return &proto.StatusResponse{
		Available:         true,
		Status:            "running",
		ActiveDiscoveries: []string{}, // In a real implementation, this would list active job IDs
		PendingJobs:       0,
		CompletedJobs:     0,
	}, nil
}

// StartDiscovery implements the DiscoveryService interface
func (s *GRPCDiscoveryService) StartDiscovery(ctx context.Context, req *proto.DiscoveryRequest) (*proto.DiscoveryResponse, error) {
	s.logger.Info().Interface("request", req).Msg("Received StartDiscovery request")

	// Convert proto request to internal params
	params := &DiscoveryParams{
		Seeds:       req.Seeds,
		Type:        protoToDiscoveryType(req.Type),
		Credentials: protoToSNMPCredentials(req.Credentials),
		Options:     req.Options,
		Concurrency: int(req.Concurrency),
		Timeout:     time.Duration(req.TimeoutSeconds) * time.Second,
		Retries:     int(req.Retries),
		AgentID:     req.AgentId,
		GatewayID:   req.GatewayId,
	}

	// The asynchronous job outlives the unary request. The engine still
	// owns cancellation on explicit cancel or shutdown.
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	discoveryID, err := s.engine.StartDiscovery(context.WithoutCancel(ctx), params)
	if err != nil {
		return nil, err
	}

	return &proto.DiscoveryResponse{
		DiscoveryId:       discoveryID,
		Success:           true,
		Message:           "Discovery started successfully",
		EstimatedDuration: estimateDuration(params),
	}, nil
}

// convertInterfaceToProto converts a DiscoveredInterface to proto.DiscoveredInterface
func convertInterfaceToProto(iface *DiscoveredInterface) (*proto.DiscoveredInterface, bool) {
	// Since all fields are already of the correct type (int32), no bounds checking is needed
	return &proto.DiscoveredInterface{
		DeviceIp:         iface.DeviceIP,
		DeviceId:         iface.DeviceID,
		IfIndex:          iface.IfIndex,
		IfName:           iface.IfName,
		IfDescr:          iface.IfDescr,
		IfAlias:          iface.IfAlias,
		IfSpeed:          wrapperspb.UInt64(iface.IfSpeed), // wrap the uint64 IfSpeed value
		IfPhysAddress:    iface.IfPhysAddress,
		IpAddresses:      iface.IPAddresses,
		IfAdminStatus:    iface.IfAdminStatus,
		IfOperStatus:     iface.IfOperStatus,
		IfType:           iface.IfType,
		Metadata:         iface.Metadata,
		AvailableMetrics: convertInterfaceMetricsToProto(iface.AvailableMetrics),
	}, true
}

// convertInterfaceMetricsToProto carries the SNMP metric capability metadata probed during
// discovery (notably Supports64Bit / OID64Bit) onto the wire. Dropping it here used to strand
// 64-bit (HC) counter support so a high-traffic interface kept polling the 32-bit Counter32
// OIDs that wrap inside the poll interval; the core sync selector needs supports_64bit to
// switch the interface to ifHC* OIDs.
func convertInterfaceMetricsToProto(metrics []InterfaceMetric) []*proto.InterfaceMetric {
	if len(metrics) == 0 {
		return nil
	}

	protoMetrics := make([]*proto.InterfaceMetric, 0, len(metrics))
	for i := range metrics {
		m := metrics[i]
		protoMetrics = append(protoMetrics, &proto.InterfaceMetric{
			Name:           m.Name,
			Oid:            m.OID,
			DataType:       m.DataType,
			Supports_64Bit: m.Supports64Bit,
			Oid_64Bit:      m.OID64Bit,
			Category:       m.Category,
			Unit:           m.Unit,
		})
	}

	return protoMetrics
}

// convertDeviceToProto converts a DiscoveredDevice to proto.DiscoveredDevice
func convertDeviceToProto(device *DiscoveredDevice) *proto.DiscoveredDevice {
	return &proto.DiscoveredDevice{
		Ip:              device.IP,
		Mac:             device.MAC,
		Hostname:        device.Hostname,
		SysDescr:        device.SysDescr,
		SysObjectId:     device.SysObjectID,
		SysContact:      device.SysContact,
		SysLocation:     device.SysLocation,
		Uptime:          device.Uptime,
		Metadata:        device.Metadata,
		SnmpFingerprint: convertSNMPFingerprintToProto(device.SNMPFingerprint),
	}
}

func convertSNMPFingerprintToProto(fp *SNMPFingerprint) *proto.SNMPFingerprint {
	if fp == nil {
		return nil
	}

	protoFP := &proto.SNMPFingerprint{
		ExtractionErrors: fp.ExtractionErrors,
	}

	if fp.System != nil {
		protoFP.System = &proto.SNMPSystemFingerprint{
			SysName:      fp.System.SysName,
			SysDescr:     fp.System.SysDescr,
			SysObjectId:  fp.System.SysObjectID,
			SysContact:   fp.System.SysContact,
			SysLocation:  fp.System.SysLocation,
			IpForwarding: fp.System.IPForwarding,
		}
	}

	if fp.Bridge != nil {
		protoFP.Bridge = &proto.SNMPBridgeFingerprint{
			BridgeBaseMac:          fp.Bridge.BridgeBaseMAC,
			BridgePortCount:        fp.Bridge.BridgePortCount,
			StpForwardingPortCount: fp.Bridge.STPForwardingPortCount,
		}
	}

	if fp.VLAN != nil {
		protoVLAN := &proto.SNMPVLANFingerprint{
			VlanIdsSeen: fp.VLAN.VLANIDsSeen,
		}

		protoVLAN.PvidDistribution = make([]*proto.SNMPPVIDCount, 0, len(fp.VLAN.PVIDDistribution))
		for _, c := range fp.VLAN.PVIDDistribution {
			protoVLAN.PvidDistribution = append(protoVLAN.PvidDistribution, &proto.SNMPPVIDCount{
				Pvid:  c.PVID,
				Count: c.Count,
			})
		}

		protoVLAN.PortEvidence = make([]*proto.SNMPVLANPortEvidence, 0, len(fp.VLAN.PortEvidence))
		for _, p := range fp.VLAN.PortEvidence {
			protoVLAN.PortEvidence = append(protoVLAN.PortEvidence, &proto.SNMPVLANPortEvidence{
				VlanId:           p.VLANID,
				EgressPortsHex:   p.EgressPortsHex,
				UntaggedPortsHex: p.UntaggedPortsHex,
			})
		}

		protoFP.Vlan = protoVLAN
	}

	if fp.InterfaceSummary != nil {
		protoSummary := &proto.SNMPInterfaceSummaryFingerprint{
			InterfaceCount:        fp.InterfaceSummary.InterfaceCount,
			BridgeLikeNameCount:   fp.InterfaceSummary.BridgeLikeNameCount,
			WirelessLikeNameCount: fp.InterfaceSummary.WirelessLikeNameCount,
		}

		protoSummary.IfTypeCounts = make([]*proto.SNMPInterfaceTypeCount, 0, len(fp.InterfaceSummary.IfTypeCounts))
		for _, c := range fp.InterfaceSummary.IfTypeCounts {
			protoSummary.IfTypeCounts = append(protoSummary.IfTypeCounts, &proto.SNMPInterfaceTypeCount{
				IfType: c.IfType,
				Count:  c.Count,
			})
		}

		protoFP.InterfaceSummary = protoSummary
	}

	return protoFP
}

// convertTopologyLinkToProto converts a TopologyLink to proto.TopologyLink
func convertTopologyLinkToProto(link *TopologyLink) *proto.TopologyLink {
	return &proto.TopologyLink{
		Protocol:           link.Protocol,
		LocalDeviceIp:      link.LocalDeviceIP,
		LocalDeviceId:      link.LocalDeviceID,
		LocalIfIndex:       link.LocalIfIndex,
		LocalIfName:        link.LocalIfName,
		NeighborChassisId:  link.NeighborChassisID,
		NeighborPortId:     link.NeighborPortID,
		NeighborPortDescr:  link.NeighborPortDescr,
		NeighborSystemName: link.NeighborSystemName,
		NeighborMgmtAddr:   link.NeighborMgmtAddr,
		Metadata:           link.Metadata,
	}
}

// GetDiscoveryResults implements the DiscoveryService interface
func (s *GRPCDiscoveryService) GetDiscoveryResults(ctx context.Context, req *proto.ResultsRequest) (*proto.ResultsResponse, error) {
	s.logger.Debug().Interface("request", req).Msg("Received GetDiscoveryResults request")

	// Get results from engine
	results, err := s.engine.GetDiscoveryResults(ctx, req.DiscoveryId, req.IncludeRawData)
	if err != nil {
		return nil, err
	}

	// Convert to proto response
	return convertResultsToProto(results, req.DiscoveryId, req.IncludeRawData)
}

// GetLatestCachedResults implements the DiscoveryService interface
func (s *GRPCDiscoveryService) GetLatestCachedResults(
	_ context.Context, req *proto.GetLatestCachedResultsRequest) (*proto.ResultsResponse, error) {
	s.logger.Debug().Interface("request", req).Msg("Received GetLatestCachedResults request")

	// Cast engine to DiscoveryEngine to access completedJobs
	engine, ok := s.engine.(*DiscoveryEngine)
	if !ok {
		return nil, status.Error(codes.Internal, "internal engine type mismatch")
	}

	engine.mu.RLock()
	defer engine.mu.RUnlock()

	var latestResults *DiscoveryResults

	var latestDiscoveryID string

	var latestEndTime time.Time

	// Iterate through completed jobs to find the most recent one
	for discoveryID, results := range engine.completedJobs {
		// Skip jobs with zero end time (invalid or not completed)
		if results.Status.EndTime.IsZero() {
			continue
		}

		// Update latest if this job is newer
		if latestResults == nil || results.Status.EndTime.After(latestEndTime) {
			latestResults = results
			latestDiscoveryID = discoveryID
			latestEndTime = results.Status.EndTime
		}
	}

	if latestResults == nil {
		return nil, status.Error(codes.NotFound, "no completed discovery results found")
	}

	// Convert results to proto response
	return convertResultsToProto(latestResults, latestDiscoveryID, req.IncludeRawData)
}

// convertResultsToProto converts DiscoveryResults to proto.ResultsResponse
func convertResultsToProto(results *DiscoveryResults, discoveryID string, includeRawData bool) (*proto.ResultsResponse, error) {
	protoStatus := statusTypeToProtoStatus(results.Status.Status)

	// Convert devices
	protoDevices := make([]*proto.DiscoveredDevice, len(results.Devices))

	for i, device := range results.Devices {
		protoDevices[i] = convertDeviceToProto(device)
	}

	// Convert interfaces with bounds checking
	protoInterfaces := make([]*proto.DiscoveredInterface, 0, len(results.Interfaces))

	for _, iface := range results.Interfaces {
		protoIface, valid := convertInterfaceToProto(iface)

		if valid {
			protoInterfaces = append(protoInterfaces, protoIface)
		}
	}

	// Candidate-only topology links are kept in-memory for recursive discovery
	// seeding, but they must not be exported to downstream ingestion.
	exportableLinks := exportableTopologyLinks(results.TopologyLinks)
	protoLinks := make([]*proto.TopologyLink, len(exportableLinks))

	for i, link := range exportableLinks {
		protoLinks[i] = convertTopologyLinkToProto(link)
	}

	metadata := discoveryContractToMetadata(results.Contract, includeRawData)

	return &proto.ResultsResponse{
		DiscoveryId: discoveryID,
		Status:      protoStatus,
		Devices:     protoDevices,
		Interfaces:  protoInterfaces,
		Topology:    protoLinks,
		Error:       results.Status.Error,
		Progress:    float32(results.Status.Progress),
		Metadata:    metadata,
	}, nil
}

func exportableTopologyLinks(links []*TopologyLink) []*TopologyLink {
	if len(links) == 0 {
		return nil
	}

	filtered := make([]*TopologyLink, 0, len(links))

	for _, link := range links {
		if topologyLinkIsCandidateOnly(link) {
			continue
		}

		filtered = append(filtered, link)
	}

	return filtered
}

func topologyLinkIsCandidateOnly(link *TopologyLink) bool {
	if link == nil || link.Metadata == nil {
		return false
	}

	return strings.EqualFold(strings.TrimSpace(link.Metadata["candidate_only"]), "true")
}

func discoveryContractToMetadata(contract DiscoveryContract, includeRawData bool) map[string]string {
	metadata := make(map[string]string)
	if contract.AgentID != "" {
		metadata["agent_id"] = contract.AgentID
	}
	if contract.GatewayID != "" {
		metadata["gateway_id"] = contract.GatewayID
	}
	if contract.TopologyContract != "" {
		metadata["topology_contract_version"] = contract.TopologyContract
	}

	if !includeRawData {
		return metadata
	}

	if contract.ScheduledJobName != "" {
		metadata["scheduled_job_name"] = contract.ScheduledJobName
	}

	metadata["probe_attempts"] = strconv.Itoa(contract.ProbeSummary.Attempts)
	metadata["probe_failures"] = strconv.Itoa(contract.ProbeSummary.Failures)
	metadata["stage_transition_count"] = strconv.Itoa(len(contract.StageTransitions))
	metadata["parse_failure_count"] = strconv.Itoa(sumIntMap(contract.ParseDiagnostics.ParseFailures))
	metadata["unknown_top_level_count"] = strconv.Itoa(sumIntMap(contract.ParseDiagnostics.UnknownTopLevel))
	metadata["parser_mismatch_count"] = strconv.Itoa(sumIntMap(contract.ParseDiagnostics.ParserMismatches))
	if contract.DebugBundle.ExportPath != "" {
		metadata["debug_bundle_path"] = contract.DebugBundle.ExportPath
	}
	if contract.DebugBundle.ExportedAtUnix > 0 {
		metadata["debug_bundle_exported_at_unix"] = strconv.FormatInt(contract.DebugBundle.ExportedAtUnix, 10)
	}
	if contract.DebugBundle.Error != "" {
		metadata["debug_bundle_error"] = contract.DebugBundle.Error
	}

	for i, transition := range contract.StageTransitions {
		key := fmt.Sprintf("stage_transition.%03d", i)
		metadata[key] = fmt.Sprintf(
			"%s|%s|%s|%s",
			transition.Stage,
			transition.Status,
			transition.Timestamp.UTC().Format(time.RFC3339Nano),
			transition.Message,
		)
	}

	return metadata
}

func sumIntMap(values map[string]int) int {
	total := 0
	for _, value := range values {
		total += value
	}
	return total
}

// Helper functions to convert between types

// protoToDiscoveryType converts a proto discovery type to an internal discovery type
func protoToDiscoveryType(typ proto.DiscoveryRequest_DiscoveryType) DiscoveryType {
	switch typ {
	case proto.DiscoveryRequest_FULL:
		return DiscoveryTypeFull
	case proto.DiscoveryRequest_BASIC:
		return DiscoveryTypeBasic
	case proto.DiscoveryRequest_INTERFACES:
		return DiscoveryTypeInterfaces
	case proto.DiscoveryRequest_TOPOLOGY:
		return DiscoveryTypeTopology
	default:
		return DiscoveryTypeFull
	}
}

// protoToSNMPCredentials converts proto SNMP credentials to internal SNMP credentials
func protoToSNMPCredentials(creds *proto.SNMPCredentials) *SNMPCredentials {
	if creds == nil {
		return &SNMPCredentials{
			Version: SNMPVersion2c,
		}
	}

	result := SNMPCredentials{
		Community:       creds.Community,
		Username:        creds.Username,
		SecurityLevel:   creds.GetSecurityLevel(),
		AuthProtocol:    creds.AuthProtocol,
		AuthPassword:    creds.AuthPassword,
		PrivacyProtocol: creds.PrivacyProtocol,
		PrivacyPassword: creds.PrivacyPassword,
	}

	// Set version
	switch creds.Version {
	case proto.SNMPCredentials_V1:
		result.Version = SNMPVersion1
	case proto.SNMPCredentials_V2C:
		result.Version = SNMPVersion2c
	case proto.SNMPCredentials_V3:
		result.Version = SNMPVersion3
	}

	// Convert target-specific credentials
	if len(creds.TargetSpecific) > 0 {
		result.TargetSpecific = make(map[string]*SNMPCredentials)
		for target, targetCreds := range creds.TargetSpecific {
			result.TargetSpecific[target] = protoToSNMPCredentials(targetCreds)
		}
	}

	return &result
}

// statusTypeToString converts an internal status type to a string
func statusTypeToString(statusType DiscoveryStatusType) string {
	return string(statusType)
}

// statusTypeToProtoStatus converts an internal status type to a proto status enum
func statusTypeToProtoStatus(status DiscoveryStatusType) proto.DiscoveryStatus {
	switch status {
	case DiscoveryStatusPending:
		return proto.DiscoveryStatus_PENDING
	case DiscoveryStatusRunning:
		return proto.DiscoveryStatus_RUNNING
	case DiscoveryStatusCompleted:
		return proto.DiscoveryStatus_COMPLETED
	case DiscoveryStatusFailed:
		return proto.DiscoveryStatus_FAILED
	case DiscoverStatusCanceled:
		return proto.DiscoveryStatus_CANCELED
	case DiscoveryStatusUnknown:
		return proto.DiscoveryStatus_UNKNOWN
	default:
		return proto.DiscoveryStatus_UNKNOWN
	}
}

// estimateDuration estimates the duration of a discovery job based on parameters
func estimateDuration(params *DiscoveryParams) int32 {
	// This is a rough estimate - in a real implementation, you would use more factors
	seeds := len(params.Seeds)

	// Estimate number of devices
	estimatedDevices := seeds * 10 // Assume each seed leads to about 10 devices

	// Base time per device based on discovery type
	var timePerDevice int

	switch params.Type {
	case DiscoveryTypeFull:
		timePerDevice = defaultTimePerDeviceFull
	case DiscoveryTypeBasic:
		timePerDevice = defaultTimePerDeviceBasic
	case DiscoveryTypeInterfaces:
		timePerDevice = defaultTimePerDeviceInterfaces
	case DiscoveryTypeTopology:
		timePerDevice = defaultTimePerDeviceTopology
	default:
		timePerDevice = defaultTimePerDevice
	}

	// Adjust for concurrency
	concurrency := params.Concurrency
	if concurrency <= 0 {
		concurrency = defaultConcurrency // Default
	}

	// Total time = (estimated devices * time per device) / concurrency
	totalTime := (estimatedDevices * timePerDevice) / concurrency

	// Add some overhead
	totalTime = int(float64(totalTime) * defaultOverheadMultiplier)

	// Check if totalTime is within int32 range
	if totalTime > math.MaxInt32 {
		// Use a standalone logger function since this is a package-level function
		// TODO: Pass logger to this function or make it a method
		return math.MaxInt32
	} else if totalTime < math.MinInt32 {
		// Use a standalone logger function since this is a package-level function
		// TODO: Pass logger to this function or make it a method
		return math.MinInt32
	}

	return int32(totalTime)
}

const (
	defaultOverheadMultiplier      = 1.2
	defaultTimePerDeviceFull       = 10 // seconds
	defaultTimePerDeviceBasic      = 2
	defaultTimePerDeviceInterfaces = 5
	defaultTimePerDeviceTopology   = 5
	defaultTimePerDevice           = 10
	defaultConcurrency             = 10
)
