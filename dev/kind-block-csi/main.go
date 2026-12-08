package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/container-storage-interface/spec/lib/go/csi"
	"golang.org/x/sys/unix"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	driverName    = "kind-block.medik8s.io"
	hostnameLabel = "kubernetes.io/hostname"
)

var claimName = regexp.MustCompile(`^pvc-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)

type driver struct {
	csi.UnimplementedIdentityServer
	csi.UnimplementedControllerServer
	csi.UnimplementedNodeServer
	store store
	node  string
}

func (d *driver) GetPluginInfo(context.Context, *csi.GetPluginInfoRequest) (*csi.GetPluginInfoResponse, error) {
	return &csi.GetPluginInfoResponse{Name: driverName, VendorVersion: "1.0.0"}, nil
}

func (d *driver) GetPluginCapabilities(context.Context, *csi.GetPluginCapabilitiesRequest) (*csi.GetPluginCapabilitiesResponse, error) {
	capabilities := []csi.PluginCapability_Service_Type{
		csi.PluginCapability_Service_CONTROLLER_SERVICE,
		csi.PluginCapability_Service_VOLUME_ACCESSIBILITY_CONSTRAINTS,
	}
	response := &csi.GetPluginCapabilitiesResponse{}
	for _, capability := range capabilities {
		response.Capabilities = append(response.Capabilities, &csi.PluginCapability{
			Type: &csi.PluginCapability_Service_{Service: &csi.PluginCapability_Service{Type: capability}},
		})
	}
	return response, nil
}

func (d *driver) Probe(context.Context, *csi.ProbeRequest) (*csi.ProbeResponse, error) {
	return &csi.ProbeResponse{}, nil
}

func (d *driver) ControllerGetCapabilities(context.Context, *csi.ControllerGetCapabilitiesRequest) (*csi.ControllerGetCapabilitiesResponse, error) {
	return &csi.ControllerGetCapabilitiesResponse{Capabilities: []*csi.ControllerServiceCapability{{
		Type: &csi.ControllerServiceCapability_Rpc{Rpc: &csi.ControllerServiceCapability_RPC{
			Type: csi.ControllerServiceCapability_RPC_CREATE_DELETE_VOLUME,
		}},
	}}}, nil
}

func blockRWX(capability *csi.VolumeCapability) bool {
	return capability.GetBlock() != nil && capability.GetAccessMode().GetMode() == csi.VolumeCapability_AccessMode_MULTI_NODE_MULTI_WRITER
}

func (d *driver) CreateVolume(ctx context.Context, req *csi.CreateVolumeRequest) (*csi.CreateVolumeResponse, error) {
	if !claimName.MatchString(req.GetName()) || len(req.GetVolumeCapabilities()) == 0 ||
		slices.ContainsFunc(req.GetVolumeCapabilities(), func(capability *csi.VolumeCapability) bool { return !blockRWX(capability) }) {
		return nil, status.Error(codes.InvalidArgument, "expected a dynamically provisioned RWX block claim")
	}
	topology := req.GetAccessibilityRequirements()
	preferred := topology.GetPreferred()
	if len(preferred) == 0 || preferred[0].GetSegments()[hostnameLabel] == "" {
		return nil, status.Error(codes.InvalidArgument, "expected a selected Kind worker")
	}
	const alignment = 4096
	requested := req.GetCapacityRange().GetRequiredBytes()
	limit := req.GetCapacityRange().GetLimitBytes()
	if requested < 0 || requested > (1<<63)-alignment {
		return nil, status.Error(codes.OutOfRange, "invalid volume capacity")
	}
	size := max(alignment, (requested+alignment-1)/alignment*alignment)
	if limit != 0 && size > limit {
		return nil, status.Error(codes.OutOfRange, "aligned volume capacity exceeds the limit")
	}
	writer := preferred[0].GetSegments()[hostnameLabel]
	volume, err := d.store.create(ctx, req.GetName(), writer, size)
	if err != nil {
		return nil, err
	}
	return &csi.CreateVolumeResponse{Volume: &csi.Volume{
		VolumeId: req.GetName(), CapacityBytes: volume.Size, AccessibleTopology: topology.GetRequisite(),
	}}, nil
}

func (d *driver) DeleteVolume(ctx context.Context, req *csi.DeleteVolumeRequest) (*csi.DeleteVolumeResponse, error) {
	if !claimName.MatchString(req.GetVolumeId()) {
		return nil, status.Error(codes.InvalidArgument, "invalid volume ID")
	}
	if err := d.store.delete(ctx, req.GetVolumeId()); err != nil {
		return nil, err
	}
	return &csi.DeleteVolumeResponse{}, nil
}

func (d *driver) ValidateVolumeCapabilities(_ context.Context, req *csi.ValidateVolumeCapabilitiesRequest) (*csi.ValidateVolumeCapabilitiesResponse, error) {
	if !claimName.MatchString(req.GetVolumeId()) {
		return nil, status.Error(codes.InvalidArgument, "invalid volume ID")
	}
	if _, err := d.store.readVolume(req.GetVolumeId()); err != nil {
		return nil, err
	}
	if len(req.GetVolumeCapabilities()) == 0 ||
		slices.ContainsFunc(req.GetVolumeCapabilities(), func(capability *csi.VolumeCapability) bool { return !blockRWX(capability) }) {
		return &csi.ValidateVolumeCapabilitiesResponse{Message: "only RWX block volumes are supported"}, nil
	}
	return &csi.ValidateVolumeCapabilitiesResponse{Confirmed: &csi.ValidateVolumeCapabilitiesResponse_Confirmed{
		VolumeCapabilities: req.GetVolumeCapabilities(),
	}}, nil
}

func (d *driver) NodeGetInfo(context.Context, *csi.NodeGetInfoRequest) (*csi.NodeGetInfoResponse, error) {
	return &csi.NodeGetInfoResponse{NodeId: d.node, AccessibleTopology: &csi.Topology{
		Segments: map[string]string{hostnameLabel: d.node},
	}}, nil
}

func (d *driver) NodeGetCapabilities(context.Context, *csi.NodeGetCapabilitiesRequest) (*csi.NodeGetCapabilitiesResponse, error) {
	return &csi.NodeGetCapabilitiesResponse{}, nil
}

func validTarget(id, path string) bool {
	const prefix = "/var/lib/kubelet/plugins/kubernetes.io/csi/volumeDevices/publish/"
	return claimName.MatchString(id) && path == filepath.Clean(path) &&
		filepath.Dir(path) == prefix+id && claimName.MatchString("pvc-"+filepath.Base(path))
}

func (d *driver) NodePublishVolume(_ context.Context, req *csi.NodePublishVolumeRequest) (*csi.NodePublishVolumeResponse, error) {
	path, id := req.GetTargetPath(), req.GetVolumeId()
	if !validTarget(id, path) || !blockRWX(req.GetVolumeCapability()) {
		return nil, status.Error(codes.InvalidArgument, "invalid block volume or target path")
	}
	release, err := d.store.lock()
	if err != nil {
		return nil, err
	}
	defer release()
	volume, err := d.store.readVolume(id)
	if err != nil {
		return nil, err
	}
	if !req.GetReadonly() && volume.Writer != d.node {
		return nil, status.Error(codes.PermissionDenied, "only the selected worker can publish this volume for writing")
	}
	device, err := d.store.mapping(id)
	if err != nil {
		return nil, err
	}
	if device == 0 {
		return nil, status.Error(codes.FailedPrecondition, "volume has no block device")
	}
	var existing unix.Stat_t
	err = unix.Lstat(path, &existing)
	if err == nil {
		if existing.Mode&unix.S_IFMT != unix.S_IFBLK || existing.Rdev != device {
			return nil, status.Error(codes.FailedPrecondition, "target path has a different device")
		}
	} else if errors.Is(err, os.ErrNotExist) {
		if err := unix.Mknod(path, unix.S_IFBLK|0600, int(device)); err != nil {
			return nil, err
		}
	} else {
		return nil, err
	}
	return &csi.NodePublishVolumeResponse{}, nil
}

func (d *driver) NodeUnpublishVolume(_ context.Context, req *csi.NodeUnpublishVolumeRequest) (*csi.NodeUnpublishVolumeResponse, error) {
	path, id := req.GetTargetPath(), req.GetVolumeId()
	if !validTarget(id, path) {
		return nil, status.Error(codes.InvalidArgument, "invalid block target path")
	}
	release, err := d.store.lock()
	if err != nil {
		return nil, err
	}
	defer release()
	var info unix.Stat_t
	if err := unix.Lstat(path, &info); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return &csi.NodeUnpublishVolumeResponse{}, nil
		}
		return nil, err
	}
	device, err := d.store.mapping(id)
	if err != nil {
		return nil, err
	}
	if info.Mode&unix.S_IFMT != unix.S_IFBLK || (device != 0 && info.Rdev != device) {
		return nil, status.Error(codes.FailedPrecondition, "target path has a different device")
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	return &csi.NodeUnpublishVolumeResponse{}, nil
}

func main() {
	dir := flag.String("dir", "", "fixture device directory")
	id := flag.String("id", "", "fixture ID")
	endpoint := flag.String("endpoint", "", "Unix socket path")
	node := flag.String("node", "", "worker name for the node service")
	action := flag.String("action", "", "host operation: error, hang, restore, or cleanup")
	writer := flag.String("writer", "", "writer node for a fault operation")
	referenceHelper := flag.String("reference-helper", "", "host helper for stale kubelet references during cleanup")
	flag.Parse()
	if !filepath.IsAbs(*dir) || !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(*id) {
		log.Fatal("an absolute device directory and the fixture ID are required")
	}
	d := &driver{store: store{dir: *dir, fixture: *id}, node: *node}
	if *action != "" {
		if err := d.store.hostOperation(context.Background(), *action, *writer, *referenceHelper); err != nil {
			log.Fatal(err)
		}
		return
	}
	if !filepath.IsAbs(*endpoint) {
		log.Fatal("an absolute Unix socket path is required")
	}
	if err := os.Remove(*endpoint); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Fatal(err)
	}
	socket, err := net.Listen("unix", *endpoint)
	if err != nil {
		log.Fatal(err)
	}
	server := grpc.NewServer(grpc.UnaryInterceptor(func(ctx context.Context, req any, info *grpc.UnaryServerInfo, handler grpc.UnaryHandler) (any, error) {
		result, err := handler(ctx, req)
		if err != nil && !strings.HasSuffix(info.FullMethod, "/Probe") {
			log.Printf("%s: %v", info.FullMethod, err)
		}
		return result, err
	}))
	csi.RegisterIdentityServer(server, d)
	if d.node == "" {
		csi.RegisterControllerServer(server, d)
	} else {
		csi.RegisterNodeServer(server, d)
	}
	if err := server.Serve(socket); err != nil {
		log.Fatal(fmt.Errorf("serve CSI: %w", err))
	}
}
