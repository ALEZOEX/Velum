//go:build android || velum_overlay

package main

import "crypto/x509"

// Fixed at build time. No request, profile or JNI parameter selects a
// destination or supplies trust anchors. nil uses the system trust store.
const proxyCheckHost = "example.com"

func proxyCheckRoots() *x509.CertPool { return nil }
