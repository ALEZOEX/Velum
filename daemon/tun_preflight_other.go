//go:build !linux

package main

import (
	"context"
	"net/http"
	"net/netip"
)

func verifyTUNGuard(context.Context) (string, string) { return "unconfirmed", "unavailable" }

func checkTUNResources(_ map[string]any) error { return nil }
func guardJournalResponse() map[string]any     { return map[string]any{"state": "unconfirmed"} }
func (s *service) killSwitchVersion() int      { return 0 }
func (s *service) handleGuardPlan(w http.ResponseWriter, r *http.Request) {
	w.WriteHeader(http.StatusNotFound)
}
func approvedGuardEndpoint(ConnectRequest, string, string) (*endpointPin, error) { return nil, nil }
func prepareTUNGuard(context.Context, ConnectRequest, string, bool) (guardHandover, error) {
	return nil, nil
}
func checkTUNReplacement(_, _ netip.Addr, _ string, _ bool) error { return nil }
func validateEndpointPhysicalRoute(_ netip.Addr, _ string) error  { return nil }
