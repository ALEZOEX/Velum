//go:build !linux

package main

import (
	"context"
	"net/netip"
)

func verifyTUNGuard(context.Context) (string, string) { return "unconfirmed", "unavailable" }

func checkTUNResources(_ map[string]any) error                       { return nil }
func tunGuardJournalState() string                                   { return "unconfirmed" }
func checkTUNGuardBeforeTeardown(ConnectRequest, string, bool) error { return nil }
func checkTUNReplacement(_, _ netip.Addr, _ string, _ bool) error    { return nil }
func validateEndpointPhysicalRoute(_ netip.Addr, _ string) error     { return nil }
