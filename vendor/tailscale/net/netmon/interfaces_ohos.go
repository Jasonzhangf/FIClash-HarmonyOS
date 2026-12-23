// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

//go:build ohos

package netmon

import (
	"log"

	"github.com/metacubex/tailscale/syncs"
)

var lastKnownDefaultRouteIfName syncs.AtomicValue[string]

// UpdateLastKnownDefaultRouteInterface records the default route's interface, which the HarmonyOS interface getter reads from the NDK.
func UpdateLastKnownDefaultRouteInterface(ifName string) {
	if old := lastKnownDefaultRouteIfName.Swap(ifName); old != ifName {
		log.Printf("defaultroute: update from HarmonyOS, ifName = %s (was %s)", ifName, old)
	}
}

func defaultRoute() (d DefaultRouteDetails, err error) {
	if ifName := lastKnownDefaultRouteIfName.Load(); ifName != "" {
		d.InterfaceName = ifName
	}
	return d, nil
}
