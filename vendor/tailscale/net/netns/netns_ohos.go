// Copyright (c) Tailscale Inc & contributors
// SPDX-License-Identifier: BSD-3-Clause

//go:build ohos

package netns

import (
	"fmt"
	"sync"
	"syscall"

	"github.com/metacubex/tailscale/net/netmon"
	"github.com/metacubex/tailscale/types/logger"
)

var (
	androidProtectFuncMu sync.Mutex
	androidProtectFunc   func(fd int) error

	androidBindToNetworkFuncMu sync.Mutex
	androidBindToNetworkFunc   func(fd int) error
)

// UseSocketMark reports whether SO_MARK is in use. HarmonyOS does not use SO_MARK.
func UseSocketMark() bool {
	return false
}

// SetAndroidProtectFunc registers the hook that keeps a socket out of the VPN; nil disables it.
func SetAndroidProtectFunc(f func(fd int) error) {
	androidProtectFuncMu.Lock()
	defer androidProtectFuncMu.Unlock()
	androidProtectFunc = f
}

// SetAndroidBindToNetworkFunc registers the hook that binds a socket to the active network.
func SetAndroidBindToNetworkFunc(f func(fd int) error) {
	androidBindToNetworkFuncMu.Lock()
	defer androidBindToNetworkFuncMu.Unlock()
	androidBindToNetworkFunc = f
}

func control(logger.Logf, *netmon.Monitor) func(network, address string, c syscall.RawConn) error {
	return controlC
}

func controlC(network, address string, c syscall.RawConn) error {
	var sockErr error

	err := c.Control(func(fd uintptr) {
		fdInt := int(fd)

		androidProtectFuncMu.Lock()
		pf := androidProtectFunc
		androidProtectFuncMu.Unlock()
		if pf != nil {
			if err := pf(fdInt); err != nil {
				sockErr = err
				return
			}
		}

		if disableAndroidBindToActiveNetwork.Load() {
			return
		}

		androidBindToNetworkFuncMu.Lock()
		bf := androidBindToNetworkFunc
		androidBindToNetworkFuncMu.Unlock()
		if bf != nil {
			if err := bf(fdInt); err != nil {
				sockErr = err
				return
			}
		}
	})

	if err != nil {
		return fmt.Errorf("RawConn.Control on %T: %w", c, err)
	}
	return sockErr
}
