//go:build !linux

package main

import "errors"

func runGUIProxy(daemonConfig) error { return errors.New("GUI stdin requires Linux") }
