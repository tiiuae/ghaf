// SPDX-FileCopyrightText: 2026 TII (SSRC) and the Ghaf contributors
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"testing"

	pb "givc/modules/api/systemd"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestAllowedActivities(t *testing.T) {
	for unit, component := range map[string]string{
		"settings@0.service": "com.android.settings/.Settings",
		"gallery@11.service": "com.android.gallery3d/.app.GalleryActivity",
	} {
		if result, err := activity(unit); err != nil || result != component {
			t.Errorf("%s resolved to %q, %v", unit, result, err)
		}
	}
}

func TestRejectCommands(t *testing.T) {
	s := service{}
	ctx := context.Background()
	for _, name := range []string{"shell@0.service", "settings", "settings@-1.service", "gallery@0.service --user 1", "com.android.settings/.Settings"} {
		_, err := s.StartApplication(ctx, &pb.AppUnitRequest{UnitName: name})
		if status.Code(err) != codes.PermissionDenied {
			t.Errorf("unexpected result for %q: %v", name, err)
		}
	}
	if _, err := s.StartApplication(ctx, &pb.AppUnitRequest{UnitName: "settings@0.service", Args: []string{"--user", "1"}}); status.Code(err) != codes.InvalidArgument {
		t.Errorf("unexpected result for arguments: %v", err)
	}
	if _, err := s.StopUnit(ctx, &pb.UnitRequest{UnitName: "settings@0.service"}); status.Code(err) != codes.PermissionDenied {
		t.Errorf("unexpected shutdown result: %v", err)
	}
}
