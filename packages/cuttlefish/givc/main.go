// SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"

	pb "givc/modules/api/systemd"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/status"
)

const agent = "givc-android-vm.service"

type service struct {
	pb.UnimplementedUnitControlServiceServer
}

var activities = map[string]string{
	"settings": "com.android.settings/.Settings",
	"gallery":  "com.android.gallery3d/.app.GalleryActivity",
}

var instance = regexp.MustCompile(`^([a-z]+)@[0-9]+\.service$`)

func activity(unit string) (string, error) {
	parts := instance.FindStringSubmatch(unit)
	if parts == nil || activities[parts[1]] == "" {
		return "", status.Error(codes.PermissionDenied, "application not allowed")
	}
	return activities[parts[1]], nil
}

func state(unit string, running bool) *pb.UnitResponse {
	s := &pb.UnitStatus{Name: unit, Description: "Android " + unit, LoadState: "loaded", ActiveState: "active", SubState: "running", FreezerState: "running"}
	if !running {
		s.ActiveState = "inactive"
		s.SubState = "dead"
	}
	return &pb.UnitResponse{UnitStatus: s}
}

func (service) GetUnitStatus(ctx context.Context, req *pb.UnitRequest) (*pb.UnitResponse, error) {
	// Query ActivityManager even for the agent so a hung Android framework
	// cannot satisfy the VM readiness check.
	enforcing, err := os.ReadFile("/sys/fs/selinux/enforce")
	if err != nil || strings.TrimSpace(string(enforcing)) != "1" {
		return nil, status.Error(codes.FailedPrecondition, "SELinux enforcement required")
	}
	pkg := "android"
	if req.UnitName != agent {
		component, err := activity(req.UnitName)
		if err != nil {
			return nil, err
		}
		pkg, _, _ = strings.Cut(component, "/")
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, "/system/bin/cmd", "activity", "package-importance", pkg).Output()
	if err != nil {
		return nil, status.Error(codes.Unavailable, "cannot query Android activity")
	}
	importance, err := strconv.Atoi(strings.TrimSpace(string(output)))
	if err != nil {
		return nil, status.Error(codes.Internal, "invalid Android activity state")
	}
	return state(req.UnitName, importance < 1000), nil
}

func (service) StartApplication(ctx context.Context, req *pb.AppUnitRequest) (*pb.UnitResponse, error) {
	component, err := activity(req.UnitName)
	if err != nil {
		return nil, err
	}
	if len(req.Args) != 0 {
		return nil, status.Error(codes.InvalidArgument, "application arguments are disabled")
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, "/system/bin/cmd", "activity", "start-activity", "-W", "--user", "0", "-n", component).CombinedOutput()
	if err != nil || !strings.Contains(string(output), "Status: ok") {
		log.Printf("activity start: %v: %s", err, output)
		return nil, status.Error(codes.Unavailable, "Android did not start the activity")
	}
	return state(req.UnitName, true), nil
}

func (service) StopUnit(ctx context.Context, req *pb.UnitRequest) (*pb.UnitResponse, error) {
	if req.UnitName != agent {
		return nil, status.Error(codes.PermissionDenied, "only guest shutdown is supported")
	}
	if err := exec.CommandContext(ctx, "/system/bin/reboot", "-p").Run(); err != nil {
		return nil, status.Error(codes.Internal, "power off failed")
	}
	return state(agent, false), nil
}

func serverTLS() (*tls.Config, error) {
	// The read-only fourth virtio disk contains the guest CA, certificate and key.
	f, err := os.Open("/dev/block/vdd")
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, 16384))
	if err != nil {
		return nil, err
	}
	ca, rest := pem.Decode(data)
	if ca == nil {
		return nil, fmt.Errorf("missing GIVC CA")
	}
	root, err := x509.ParseCertificate(ca.Bytes)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	roots.AddCert(root)
	pair, err := tls.X509KeyPair(rest, rest)
	if err != nil {
		return nil, err
	}
	return &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{pair}, ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: roots,
		VerifyConnection: func(cs tls.ConnectionState) error {
			leaf := cs.PeerCertificates[0]
			if leaf.VerifyHostname("admin-vm") != nil && leaf.VerifyHostname("ghaf-host") != nil {
				return fmt.Errorf("unauthorized management peer")
			}
			return nil
		}}, nil
}

func main() {
	conf, err := serverTLS()
	if err != nil {
		log.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:9000")
	if err != nil {
		log.Fatal(err)
	}
	srv := grpc.NewServer(grpc.Creds(credentials.NewTLS(conf)), grpc.MaxRecvMsgSize(4096))
	pb.RegisterUnitControlServiceServer(srv, service{})
	log.Fatal(srv.Serve(listener))
}
