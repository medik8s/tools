package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type store struct {
	dir     string
	fixture string
}

type volume struct {
	Writer string `json:"writer"`
	Size   int64  `json:"size"`
}

type loopDevice struct {
	Name     string          `json:"name"`
	Identity string          `json:"maj:min"`
	Direct   json.RawMessage `json:"dio"`
}

var (
	loopName     = regexp.MustCompile(`^/dev/loop[0-9]+$`)
	deviceNumber = regexp.MustCompile(`^[0-9]+:[0-9]+$`)
)

func (l loopDevice) direct() bool {
	return string(l.Direct) == "true" || string(l.Direct) == "1"
}

func (s store) lock() (func(), error) {
	file, err := os.OpenFile(filepath.Join(s.dir, "devices.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(10 * time.Second)
	for {
		err = unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB)
		if err == nil {
			return func() { _ = file.Close() }, nil
		}
		if !errors.Is(err, unix.EWOULDBLOCK) || time.Now().After(deadline) {
			_ = file.Close()
			return nil, fmt.Errorf("lock fixture devices: %w", err)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func (s store) image(id string) string   { return filepath.Join(s.dir, id+".img") }
func (s store) record(id string) string  { return filepath.Join(s.dir, id+".json") }
func (s store) mapName(id string) string { return "medik8s-" + s.fixture + "-" + id }

func (s store) readVolume(id string) (volume, error) {
	data, err := os.ReadFile(s.record(id))
	if errors.Is(err, os.ErrNotExist) {
		return volume{}, status.Error(codes.NotFound, "volume has no fixture record")
	}
	if err != nil {
		return volume{}, err
	}
	var v volume
	if err := json.Unmarshal(data, &v); err != nil {
		return volume{}, err
	}
	if v.Writer == "" || v.Size <= 0 || v.Size%4096 != 0 {
		return volume{}, fmt.Errorf("invalid volume record for %s", id)
	}
	return v, nil
}

func run(ctx context.Context, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	data, err := exec.CommandContext(ctx, name, args...).CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, strings.TrimSpace(string(data)))
	}
	return data, nil
}

func (s store) loop(ctx context.Context, id string) (loopDevice, error) {
	info, err := os.Lstat(s.image(id))
	if errors.Is(err, os.ErrNotExist) {
		return loopDevice{}, nil
	}
	if err != nil {
		return loopDevice{}, err
	}
	if !info.Mode().IsRegular() {
		return loopDevice{}, fmt.Errorf("%s is not a regular fixture file", s.image(id))
	}
	data, err := run(ctx, "losetup", "--associated", s.image(id), "--json", "--output", "NAME,MAJ:MIN,DIO")
	if err != nil {
		return loopDevice{}, err
	}
	var devices struct {
		Loops []loopDevice `json:"loopdevices"`
	}
	if err := json.Unmarshal(data, &devices); err != nil {
		return loopDevice{}, err
	}
	switch len(devices.Loops) {
	case 0:
		return loopDevice{}, nil
	case 1:
		loop := devices.Loops[0]
		loop.Identity = strings.TrimSpace(loop.Identity)
		if loopName.MatchString(loop.Name) && deviceNumber.MatchString(loop.Identity) {
			return loop, nil
		}
	}
	return loopDevice{}, fmt.Errorf("unexpected loop associations for %s", id)
}

func (s store) mapping(id string) (uint64, error) {
	name := s.mapName(id)
	paths, err := filepath.Glob("/sys/class/block/dm-*/dm/name")
	if err != nil {
		return 0, err
	}
	for _, path := range paths {
		data, err := os.ReadFile(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return 0, err
		}
		if strings.TrimSpace(string(data)) != name {
			continue
		}
		dir := filepath.Dir(path)
		uuid, err := os.ReadFile(filepath.Join(dir, "uuid"))
		if err != nil {
			return 0, err
		}
		if strings.TrimSpace(string(uuid)) != name {
			return 0, fmt.Errorf("device-mapper identity changed for %s", id)
		}
		dev, err := os.ReadFile(filepath.Join(dir, "..", "dev"))
		if err != nil {
			return 0, err
		}
		parts := strings.Split(strings.TrimSpace(string(dev)), ":")
		if len(parts) != 2 {
			return 0, fmt.Errorf("invalid device number: %s", dev)
		}
		major, a := strconv.ParseUint(parts[0], 10, 32)
		minor, b := strconv.ParseUint(parts[1], 10, 32)
		if err := errors.Join(a, b); err != nil {
			return 0, err
		}
		return unix.Mkdev(uint32(major), uint32(minor)), nil
	}
	return 0, nil
}

func (s store) create(ctx context.Context, id, writer string, size int64) (volume, error) {
	unlock, err := s.lock()
	if err != nil {
		return volume{}, err
	}
	defer unlock()
	v, err := s.readVolume(id)
	if status.Code(err) == codes.NotFound {
		v = volume{Writer: writer, Size: size}
		data, err := json.Marshal(v)
		if err != nil {
			return volume{}, err
		}
		tmp := s.record(id) + ".tmp"
		if err := os.WriteFile(tmp, data, 0600); err != nil {
			return volume{}, err
		}
		if err := os.Rename(tmp, s.record(id)); err != nil {
			return volume{}, err
		}
	} else if err != nil {
		return volume{}, err
	} else if v.Size < size || v.Writer != writer {
		return volume{}, status.Error(codes.AlreadyExists, "the claim has different allocation parameters")
	}
	device, err := s.mapping(id)
	if err != nil {
		return volume{}, err
	}
	if device != 0 {
		return v, nil
	}
	file, err := os.OpenFile(s.image(id), os.O_CREATE|os.O_WRONLY|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return volume{}, err
	}
	if err := errors.Join(file.Truncate(v.Size), file.Close()); err != nil {
		return volume{}, err
	}
	loop, err := s.loop(ctx, id)
	if err != nil {
		return volume{}, err
	}
	if loop.Name == "" {
		if _, err := run(ctx, "losetup", "--find", "--nooverlap", "--direct-io=on", "--show", s.image(id)); err != nil {
			return volume{}, err
		}
		loop, err = s.loop(ctx, id)
		if err != nil {
			return volume{}, err
		}
	}
	if !loop.direct() {
		return volume{}, fmt.Errorf("direct I/O is not active for %s", id)
	}
	name := s.mapName(id)
	if _, err := run(ctx, "dmsetup", "create", name, "--uuid", name, "--table", linearTable(v, loop)); err != nil {
		return volume{}, err
	}
	return v, nil
}

func linearTable(v volume, loop loopDevice) string {
	return fmt.Sprintf("0 %d linear %s 0", v.Size/512, loop.Identity)
}

func (s store) change(ctx context.Context, id string, v volume, action string) error {
	device, err := s.mapping(id)
	if err != nil || device == 0 {
		return err
	}
	loop, err := s.loop(ctx, id)
	if err != nil {
		return err
	}
	if !loop.direct() {
		return fmt.Errorf("direct I/O is not active for %s", id)
	}
	name := s.mapName(id)
	activeTable, err := run(ctx, "dmsetup", "table", name)
	if err != nil {
		return err
	}
	linear := linearTable(v, loop)
	errorTable := fmt.Sprintf("0 %d error", v.Size/512)
	current := strings.Join(strings.Fields(string(activeTable)), " ")
	if current != linear && current != errorTable {
		return fmt.Errorf("unexpected mapping table for %s", id)
	}
	state, err := run(ctx, "dmsetup", "info", "--columns", "--noheadings", "-o", "suspended", name)
	if err != nil {
		return err
	}
	suspended := strings.EqualFold(strings.TrimSpace(string(state)), "Suspended")
	if action == "restore" && current == linear && !suspended {
		return nil
	}
	if !suspended {
		if _, err := run(ctx, "dmsetup", "suspend", "--noflush", "--nolockfs", name); err != nil {
			return err
		}
	}
	if action == "hang" {
		return nil
	}
	replacement := linear
	if action == "error" {
		replacement = errorTable
	}
	if _, err := run(ctx, "dmsetup", "reload", name, "--table", replacement); err != nil {
		return err
	}
	_, err = run(ctx, "dmsetup", "resume", "--noflush", "--nolockfs", name)
	return err
}

func (s store) delete(ctx context.Context, id string) error {
	unlock, err := s.lock()
	if err != nil {
		return err
	}
	defer unlock()
	return s.remove(ctx, id, "")
}

func (s store) remove(ctx context.Context, id, referenceHelper string) error {
	v, err := s.readVolume(id)
	if status.Code(err) == codes.NotFound {
		return nil
	}
	if err != nil {
		return err
	}
	device, err := s.mapping(id)
	if err != nil {
		return err
	}
	if device != 0 {
		if err := s.change(ctx, id, v, "restore"); err != nil {
			return err
		}
		if referenceHelper != "" {
			if err := s.releaseReferences(ctx, device, referenceHelper); err != nil {
				return err
			}
		}
		if _, err := run(ctx, "dmsetup", "remove", s.mapName(id)); err != nil {
			return err
		}
		if device, err := s.mapping(id); err != nil || device != 0 {
			return fmt.Errorf("device-mapper removal incomplete for %s: %v", id, err)
		}
	}
	loop, err := s.loop(ctx, id)
	if err != nil {
		return err
	}
	if loop.Name != "" {
		if _, err := run(ctx, "losetup", "--detach", loop.Name); err != nil {
			return err
		}
		if loop, err := s.loop(ctx, id); err != nil || loop.Name != "" {
			return fmt.Errorf("loop detach incomplete for %s: %v", id, err)
		}
	}
	if err := os.Remove(s.image(id)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return os.Remove(s.record(id))
}

func (s store) releaseReferences(ctx context.Context, device uint64, helper string) error {
	dir, err := os.MkdirTemp(s.dir, "reference-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "device")
	if err := unix.Mknod(path, unix.S_IFBLK|0600, int(device)); err != nil {
		return err
	}
	_, err = run(ctx, "python3", helper, path)
	return err
}

func (s store) hostOperation(ctx context.Context, action, writer, referenceHelper string) error {
	if action != "restore" && action != "cleanup" && action != "error" && action != "hang" {
		return fmt.Errorf("unknown device operation %q", action)
	}
	if writer == "" && action != "restore" && action != "cleanup" {
		return fmt.Errorf("a writer node is required")
	}
	unlock, err := s.lock()
	if err != nil {
		return err
	}
	defer unlock()
	records, err := filepath.Glob(filepath.Join(s.dir, "pvc-*.json"))
	if err != nil {
		return err
	}
	var result error
	var candidates []string
	for _, record := range records {
		id := strings.TrimSuffix(filepath.Base(record), ".json")
		if !claimName.MatchString(id) {
			return fmt.Errorf("unexpected volume record %s", record)
		}
		v, err := s.readVolume(id)
		if err != nil {
			return err
		}
		if writer != "" && v.Writer != writer {
			continue
		}
		candidates = append(candidates, id)
	}
	if writer != "" && len(candidates) != 1 {
		return fmt.Errorf("expected one volume for %s, found %d", writer, len(candidates))
	}
	for _, id := range candidates {
		if action == "cleanup" {
			result = errors.Join(result, s.remove(ctx, id, referenceHelper))
		} else {
			v, err := s.readVolume(id)
			if err == nil {
				err = s.change(ctx, id, v, action)
			}
			result = errors.Join(result, err)
		}
	}
	return result
}
