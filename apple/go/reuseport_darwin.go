//go:build darwin

package main

import "syscall"

const soReusePort = syscall.SO_REUSEPORT
