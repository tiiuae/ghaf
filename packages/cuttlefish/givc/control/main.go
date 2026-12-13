// SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"github.com/linuxkit/virtsock/pkg/vsock"
	admin "givc/modules/api/admin"
	pb "givc/modules/api/systemd"
	givctypes "givc/modules/pkgs/types"
	"google.golang.org/grpc"
	"google.golang.org/grpc/backoff"
	"google.golang.org/grpc/credentials"
)

const unit = "givc-android-vm.service"

func manage(ctx context.Context, dir, op string, args []string) error {
	pair, err := tls.LoadX509KeyPair(filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem"))
	if err != nil {
		return err
	}
	data, err := os.ReadFile(filepath.Join(dir, "ca-cert.pem"))
	if err != nil {
		return err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(data) {
		return fmt.Errorf("invalid CA")
	}
	auth := func(name string) grpc.DialOption {
		return grpc.WithTransportCredentials(credentials.NewTLS(&tls.Config{ServerName: name, MinVersion: tls.VersionTLS13, RootCAs: roots, Certificates: []tls.Certificate{pair}}))
	}
	// Android only opens the management port at boot completion. Bound the
	// retry interval so a cold boot cannot exhaust the readiness deadline.
	retry := backoff.DefaultConfig
	retry.MaxDelay = 5 * time.Second
	conn, err := grpc.NewClient("passthrough:///android-vm", auth("android-vm"),
		grpc.WithConnectParams(grpc.ConnectParams{Backoff: retry, MinConnectTimeout: 5 * time.Second}),
		grpc.WithContextDialer(func(context.Context, string) (net.Conn, error) { return vsock.Dial(2, 56521) }),
	)
	if err != nil {
		return err
	}
	defer conn.Close()
	client := pb.NewUnitControlServiceClient(conn)
	req := &pb.UnitRequest{UnitName: unit}
	switch op {
	case "status", "register":
		if op == "status" && len(args) > 0 {
			req.UnitName = args[0]
		}
		resp, err := client.GetUnitStatus(ctx, req, grpc.WaitForReady(op == "register"))
		if err != nil {
			return err
		}
		fmt.Println(resp.UnitStatus)
		if resp.UnitStatus.GetActiveState() != "active" {
			return fmt.Errorf("inactive Android unit")
		}
		if op == "status" {
			return nil
		}
		if len(args) != 1 {
			return fmt.Errorf("expected admin address")
		}
		api, err := grpc.NewClient("passthrough:///"+args[0], auth("admin-vm"))
		if err != nil {
			return err
		}
		defer api.Close()
		reply, err := admin.NewAdminServiceClient(api).RegisterService(ctx, &admin.RegistryRequest{
			Name: unit, Parent: "microvm@android-vm.service", Type: givctypes.UNIT_TYPE_APPVM_MGR, State: resp.UnitStatus,
			Transport: &admin.TransportConfig{Name: "android-vm", Protocol: "vsock", Address: "2", Port: "56521"},
		}, grpc.WaitForReady(true))
		if err != nil {
			return err
		}
		if reply.GetError() != "" {
			return fmt.Errorf("register: %s", reply.GetError())
		}
	case "shutdown":
		if _, err := client.StopUnit(ctx, req); err != nil {
			return err
		}
		// Keep systemd from killing crosvm while Android unmounts userdata.
		if pid, err := strconv.Atoi(os.Getenv("MAINPID")); err == nil && pid > 0 {
			for syscall.Kill(pid, 0) == nil {
				time.Sleep(200 * time.Millisecond)
			}
		}
	case "launch":
		if len(args) != 1 {
			return fmt.Errorf("expected app name")
		}
		resp, err := client.StartApplication(ctx, &pb.AppUnitRequest{UnitName: args[0] + "@0.service"})
		if err != nil {
			return err
		}
		fmt.Println(resp.UnitStatus)
	default:
		return fmt.Errorf("invalid command")
	}
	return nil
}

func main() {
	if len(os.Args) < 3 {
		log.Fatal("usage: ghaf-android-ctl TLS-DIR status|register|shutdown|launch [argument]")
	}
	timeout := 20 * time.Second
	if os.Args[2] == "register" {
		timeout = 5 * time.Minute
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	if err := manage(ctx, os.Args[1], os.Args[2], os.Args[3:]); err != nil {
		log.Fatal(err)
	}
}
